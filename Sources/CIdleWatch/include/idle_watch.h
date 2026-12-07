#ifndef TAILSCODE_IDLE_WATCH_H
#define TAILSCODE_IDLE_WATCH_H

/// Called from the watch's own thread: 1 when the person has been idle for the timeout, 0 when
/// they are back, -1 when the compositor went away and the watch ended.
typedef void (*tsc_idle_callback)(void *context, int idle);

/// Connects to the session's Wayland compositor (WAYLAND_DISPLAY, else the first wayland-N socket
/// in XDG_RUNTIME_DIR) and asks it, through ext-idle-notify-v1, to say when the person has not
/// touched anything for timeout_ms. Idle inhibitors (a film, a game) hold that answer back unless
/// input_only is set and the compositor speaks version 2, which hears input alone. Returns 1 when
/// the compositor offers that and a thread now reports to callback, 0 otherwise. One watch at a
/// time.
int tsc_idle_watch_start(unsigned int timeout_ms, int input_only, tsc_idle_callback callback, void *context);

/// Asks the running watch for a new timeout; the person counts as back until it passes.
void tsc_idle_watch_set_timeout(unsigned int timeout_ms);

/// Switches the running watch between waiting out idle inhibitors and hearing input alone.
void tsc_idle_watch_set_input_only(int input_only);

/// 1 when the running watch's compositor can hear input alone (ext-idle-notify version 2).
int tsc_idle_watch_hears_input_only(void);

#endif
