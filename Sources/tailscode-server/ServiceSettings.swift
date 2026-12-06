import Foundation

/// The service's own unit, brought up to what the server needs of it.
///
/// Three things are asked of systemd that a unit written by an earlier installer does not say:
/// that the service's control group is its own to divide (``WorkGroups``), that the service may
/// speak to the manager (``Watchdog``), and that one process of a turn being ended for memory
/// does not stop the whole service. A unit is a person's file, so nothing in it is rewritten: the
/// lines go in a drop-in beside it. They take effect at the next start, and the server gives the
/// manager that start at once, before a single conversation is read, when ending costs nothing.
enum ServiceSettings {
    static let dropIn = "10-self-recovery.conf"
    static let marker = "service-settings.json"
    static let text = """
        # Written by tailscode-server; it writes this file again when it is missing.
        # Delegate lets the server keep itself apart from the work its agents start, NotifyAccess
        # lets it tell systemd it is alive, and a server systemd finds silent is ended at once
        # rather than every process in the service dumping its memory to disk first.
        [Service]
        Delegate=yes
        NotifyAccess=main
        WatchdogSignal=SIGKILL
        OOMPolicy=continue

        """

    /// True when the unit was changed and the process should end to be started under it.
    static func bringUpToDate(
        home: String, stateDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if os(Linux)
            guard environment["BRIDGE_SERVICE_SETTINGS"] != "0", environment["INVOCATION_ID"] != nil,
                let unit = UpdateService.systemdUnit(), UpdateService.serviceManager() == "systemd"
            else { return false }
            guard !inEffect(unit) else { return false }
            let config = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(home)/.config"
            let directory = "\(config)/systemd/user/\(unit).d"
            let path = "\(directory)/\(dropIn)"
            let markerPath = "\(stateDirectory)/\(marker)"
            guard !triedLately(markerPath) else { return false }
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            guard (try? text.write(toFile: path, atomically: true, encoding: .utf8)) != nil else {
                return false
            }
            Shell.run("systemctl", ["--user", "daemon-reload"], timeout: 20)
            try? "{\"at\":\(Date().timeIntervalSince1970)}".write(
                toFile: markerPath, atomically: true, encoding: .utf8)
            guard said(unit, "Delegate") == "yes" else { return false }
            print("\(ServerIdentity.program): wrote \(path); starting again under it")
            return true
        #else
            return false
        #endif
    }

    static func inEffect(_ unit: String) -> Bool {
        said(unit, "Delegate") == "yes" && said(unit, "NotifyAccess") != "none"
    }

    private static func said(_ unit: String, _ property: String) -> String {
        Shell.run("systemctl", ["--user", "show", unit, "-p", property, "--value"], timeout: 10)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a change was already made and a start already taken for it in the last ten
    /// minutes: a manager that will not take the lines must not be asked in a loop.
    static func triedLately(_ markerPath: String, now: Date = Date()) -> Bool {
        guard let data = FileManager.default.contents(atPath: markerPath),
            let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let at = record["at"] as? Double
        else { return false }
        return now.timeIntervalSince1970 - at < 600
    }
}
