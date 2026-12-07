import CIdleWatch
import Foundation

/// Whether the person at the machine has stepped away, as the desktop itself knows it.
///
/// The compositor says when nobody has touched a key, the mouse or a pad for a while, and says it
/// again the moment somebody does (ext-idle-notify, which KDE, GNOME 48 and later, Sway, Hyprland
/// and the rest of Wayland speak). It holds its answer while a game or a film keeps the screen
/// awake, so someone watching or playing never counts as away, unless the person chose to count
/// input alone, which compositors speaking ext-idle-notify version 2 offer. A locked screen
/// counts as away at once when the person wants it to. Nothing is polled while the person is
/// idle-tracked by the compositor; the lock is asked every few seconds while the switch is on.
final class AwayWatch: @unchecked Sendable {
    private let changed: @Sendable (Bool?) -> Void

    /// `changed` hears true when the person went idle, false when they are back, nil when the
    /// compositor went away.
    init(changed: @escaping @Sendable (Bool?) -> Void) {
        self.changed = changed
    }

    /// Starts listening; false when there is no Wayland session that offers idle notices.
    func start(after seconds: Int, inputOnly: Bool) -> Bool {
        let context = Unmanaged.passRetained(self).toOpaque()
        let started = tsc_idle_watch_start(Self.milliseconds(seconds), inputOnly ? 1 : 0, { raw, idle in
            guard let raw else { return }
            let watch = Unmanaged<AwayWatch>.fromOpaque(raw)
            watch.takeUnretainedValue().changed(idle < 0 ? nil : idle == 1)
            if idle < 0 { watch.release() }
        }, context)
        if started == 0 { Unmanaged<AwayWatch>.fromOpaque(context).release() }
        return started != 0
    }

    func setAfter(_ seconds: Int) {
        tsc_idle_watch_set_timeout(Self.milliseconds(seconds))
    }

    func setInputOnly(_ inputOnly: Bool) {
        tsc_idle_watch_set_input_only(inputOnly ? 1 : 0)
    }

    /// Whether this desktop can tell input apart from a film or game holding the screen awake.
    var hearsInputOnly: Bool { tsc_idle_watch_hears_input_only() != 0 }

    private static func milliseconds(_ seconds: Int) -> UInt32 {
        UInt32(clamping: seconds * 1000)
    }

    /// Whether the session's screen is locked, asked of the screensaver service KDE and others
    /// keep on the session bus (GNOME's under its own name); nil when neither answers.
    static func screenLocked() -> Bool? {
        for name in ["org.freedesktop.ScreenSaver", "org.gnome.ScreenSaver"] {
            let path = name == "org.gnome.ScreenSaver" ? "/org/gnome/ScreenSaver" : "/ScreenSaver"
            let answer = Shell.run("busctl", ["--user", "call", name, path, name, "GetActive"], timeout: 3)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if answer == "b true" { return true }
            if answer == "b false" { return false }
        }
        return nil
    }
}
