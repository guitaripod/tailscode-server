#include "idle_watch.h"

#ifdef __linux__
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

struct wl_message {
    const char *name;
    const char *signature;
    const struct wl_interface **types;
};

struct wl_interface {
    const char *name;
    int version;
    int method_count;
    const struct wl_message *methods;
    int event_count;
    const struct wl_message *events;
};

union wl_argument {
    int32_t i;
    uint32_t u;
    int32_t f;
    const char *s;
    void *o;
    uint32_t n;
    void *a;
    int32_t h;
};

#define MARSHAL_DESTROY 1

static struct {
    void *(*connect)(const char *);
    void (*disconnect)(void *);
    int (*roundtrip)(void *);
    int (*get_fd)(void *);
    int (*prepare_read)(void *);
    int (*read_events)(void *);
    void (*cancel_read)(void *);
    int (*dispatch_pending)(void *);
    int (*flush)(void *);
    void *(*marshal)(void *, uint32_t, const struct wl_interface *, uint32_t, uint32_t, union wl_argument *);
    int (*add_listener)(void *, void (**)(void), void *);
    uint32_t (*get_version)(void *);
    const struct wl_interface *registry_interface;
    const struct wl_interface *seat_interface;
} wl;

static const struct wl_interface notification_interface;
static const struct wl_interface *nothing[3];
static const struct wl_interface *get_types[3];

static const struct wl_message notifier_requests[] = {
    {"destroy", "", nothing},
    {"get_idle_notification", "nuo", get_types},
    {"get_input_idle_notification", "2nuo", get_types},
};

static const struct wl_interface notifier_interface = {
    "ext_idle_notifier_v1", 2, 3, notifier_requests, 0, NULL,
};

static const struct wl_message notification_requests[] = {{"destroy", "", nothing}};
static const struct wl_message notification_events[] = {{"idled", "", nothing}, {"resumed", "", nothing}};

static const struct wl_interface notification_interface = {
    "ext_idle_notification_v1", 1, 1, notification_requests, 2, notification_events,
};

static struct {
    void *display;
    void *seat;
    void *notifier;
    void *notification;
    uint32_t notifier_version;
    _Atomic int input_only;
    int wake;
    _Atomic unsigned int timeout;
    tsc_idle_callback callback;
    void *context;
} watch;

/// Finds every libwayland-client entry point by name, so a server on a machine without it
/// still starts and only goes without the watch.
static int load_wayland(void) {
    if (wl.connect) return 1;
    void *library = dlopen("libwayland-client.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!library) return 0;
#define FIND(field, name) *(void **)&wl.field = dlsym(library, name)
    FIND(connect, "wl_display_connect");
    FIND(disconnect, "wl_display_disconnect");
    FIND(roundtrip, "wl_display_roundtrip");
    FIND(get_fd, "wl_display_get_fd");
    FIND(prepare_read, "wl_display_prepare_read");
    FIND(read_events, "wl_display_read_events");
    FIND(cancel_read, "wl_display_cancel_read");
    FIND(dispatch_pending, "wl_display_dispatch_pending");
    FIND(flush, "wl_display_flush");
    FIND(marshal, "wl_proxy_marshal_array_flags");
    FIND(add_listener, "wl_proxy_add_listener");
    FIND(get_version, "wl_proxy_get_version");
    wl.registry_interface = dlsym(library, "wl_registry_interface");
    wl.seat_interface = dlsym(library, "wl_seat_interface");
#undef FIND
    if (!wl.connect || !wl.disconnect || !wl.roundtrip || !wl.get_fd || !wl.prepare_read ||
        !wl.read_events || !wl.cancel_read || !wl.dispatch_pending || !wl.flush || !wl.marshal ||
        !wl.add_listener || !wl.get_version || !wl.registry_interface || !wl.seat_interface) {
        wl.connect = NULL;
        return 0;
    }
    get_types[0] = &notification_interface;
    get_types[2] = wl.seat_interface;
    return 1;
}

static void on_global(void *data, void *registry, uint32_t name, const char *interface, uint32_t version) {
    (void)data;
    const struct wl_interface *wanted = NULL;
    if (!watch.seat && strcmp(interface, "wl_seat") == 0) wanted = wl.seat_interface;
    if (!watch.notifier && strcmp(interface, "ext_idle_notifier_v1") == 0) wanted = &notifier_interface;
    if (!wanted) return;
    uint32_t bind_version = wanted == &notifier_interface && version >= 2 ? 2 : 1;
    union wl_argument args[4] = {{.u = name}, {.s = wanted->name}, {.u = bind_version}, {.o = NULL}};
    void *bound = wl.marshal(registry, 0, wanted, bind_version, 0, args);
    if (wanted == wl.seat_interface) {
        watch.seat = bound;
    } else {
        watch.notifier = bound;
        watch.notifier_version = bind_version;
    }
}

static void on_global_remove(void *data, void *registry, uint32_t name) {
    (void)data;
    (void)registry;
    (void)name;
}

static void (*registry_listener[])(void) = {(void (*)(void))on_global, (void (*)(void))on_global_remove};

static void on_idled(void *data, void *notification) {
    (void)data;
    (void)notification;
    watch.callback(watch.context, 1);
}

static void on_resumed(void *data, void *notification) {
    (void)data;
    (void)notification;
    watch.callback(watch.context, 0);
}

static void (*notification_listener[])(void) = {(void (*)(void))on_idled, (void (*)(void))on_resumed};

/// Replaces the notification with one for the current timeout, which the compositor starts
/// counting afresh: the kind that waits out idle inhibitors, or, when asked and offered, the one
/// that hears only input.
static void renew_notification(void) {
    if (watch.notification) {
        wl.marshal(watch.notification, 0, NULL, 1, MARSHAL_DESTROY, NULL);
        watch.notification = NULL;
    }
    union wl_argument args[3] = {{.o = NULL}, {.u = watch.timeout}, {.o = watch.seat}};
    uint32_t request = watch.input_only && watch.notifier_version >= 2 ? 2 : 1;
    watch.notification = wl.marshal(watch.notifier, request, &notification_interface, watch.notifier_version, 0, args);
    if (watch.notification) wl.add_listener(watch.notification, notification_listener, NULL);
    wl.flush(watch.display);
}

/// The session's display: WAYLAND_DISPLAY when the service manager passed it on, else the
/// first socket a compositor made, for a server started before anybody logged in.
static void *connect_display(void) {
    void *display = wl.connect(NULL);
    if (display) return display;
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    DIR *directory = runtime ? opendir(runtime) : NULL;
    if (!directory) return NULL;
    struct dirent *entry;
    while (!display && (entry = readdir(directory))) {
        size_t length = strlen(entry->d_name);
        if (strncmp(entry->d_name, "wayland-", 8) == 0 && length > 8 &&
            strcmp(entry->d_name + length - 5, ".lock") != 0) {
            display = wl.connect(entry->d_name);
        }
    }
    closedir(directory);
    return display;
}

static void *run(void *unused) {
    (void)unused;
    struct pollfd fds[2] = {{.fd = wl.get_fd(watch.display), .events = POLLIN}, {.fd = watch.wake, .events = POLLIN}};
    for (;;) {
        while (wl.prepare_read(watch.display) != 0) {
            if (wl.dispatch_pending(watch.display) < 0) goto lost;
        }
        wl.flush(watch.display);
        if (poll(fds, 2, -1) < 0) {
            wl.cancel_read(watch.display);
            continue;
        }
        if (fds[0].revents & (POLLERR | POLLHUP)) {
            wl.cancel_read(watch.display);
            goto lost;
        }
        if (fds[0].revents & POLLIN) {
            if (wl.read_events(watch.display) < 0) goto lost;
        } else {
            wl.cancel_read(watch.display);
        }
        if (wl.dispatch_pending(watch.display) < 0) goto lost;
        if (fds[1].revents & POLLIN) {
            uint64_t count;
            if (read(watch.wake, &count, sizeof count) > 0) {
                watch.callback(watch.context, 0);
                renew_notification();
            }
        }
    }
lost:
    wl.disconnect(watch.display);
    watch.display = NULL;
    watch.seat = NULL;
    watch.notifier = NULL;
    watch.notification = NULL;
    watch.callback(watch.context, -1);
    return NULL;
}

int tsc_idle_watch_start(unsigned int timeout_ms, int input_only, tsc_idle_callback callback, void *context) {
    if (watch.display || !load_wayland()) return 0;
    void *display = connect_display();
    if (!display) return 0;
    watch.display = display;
    watch.seat = NULL;
    watch.notifier = NULL;
    watch.notification = NULL;
    union wl_argument args[1] = {{.o = NULL}};
    void *registry = wl.marshal(display, 1, wl.registry_interface, wl.get_version(display), 0, args);
    if (registry) wl.add_listener(registry, registry_listener, NULL);
    if (!registry || wl.roundtrip(display) < 0 || !watch.seat || !watch.notifier) {
        wl.disconnect(display);
        watch.display = NULL;
        return 0;
    }
    watch.timeout = timeout_ms;
    watch.input_only = input_only;
    watch.callback = callback;
    watch.context = context;
    if (watch.wake <= 0) watch.wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    renew_notification();
    pthread_t thread;
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    int started = pthread_create(&thread, &attributes, run, NULL) == 0;
    pthread_attr_destroy(&attributes);
    if (!started) {
        wl.disconnect(display);
        watch.display = NULL;
    }
    return started;
}

static void wake_watch(void) {
    if (!watch.display) return;
    uint64_t one = 1;
    (void)write(watch.wake, &one, sizeof one);
}

void tsc_idle_watch_set_timeout(unsigned int timeout_ms) {
    watch.timeout = timeout_ms;
    wake_watch();
}

void tsc_idle_watch_set_input_only(int input_only) {
    watch.input_only = input_only;
    wake_watch();
}

int tsc_idle_watch_hears_input_only(void) { return watch.display && watch.notifier_version >= 2; }

#else

int tsc_idle_watch_start(unsigned int timeout_ms, int input_only, tsc_idle_callback callback, void *context) {
    (void)timeout_ms;
    (void)input_only;
    (void)callback;
    (void)context;
    return 0;
}

void tsc_idle_watch_set_timeout(unsigned int timeout_ms) { (void)timeout_ms; }

void tsc_idle_watch_set_input_only(int input_only) { (void)input_only; }

int tsc_idle_watch_hears_input_only(void) { return 0; }

#endif
