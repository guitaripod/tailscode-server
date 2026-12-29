import Foundation

/// The programs the person has on their screen, told apart from agents' work by the one thing
/// that makes them theirs: a line open to the desktop's own display.
///
/// Processors are inherited from whoever starts a program, so an app an agent opened, updated or
/// restarted for the person stays on the agents' cores for as long as it runs, beside every build.
/// Measured on a 14700K with 28 compilers on the efficient cores, a program confined with them
/// missed 99% of its frames at 120 Hz, and the same program free to use every core missed none.
enum DeskApps {
    static func onScreen() -> Set<Int32> {
        #if os(Linux)
            let displays = sockets(environment: Shell.run("systemctl", ["--user", "show-environment"], timeout: 3))
            guard !displays.isEmpty else { return [] }
            return clients(in: Shell.run("ss", ["-xpH"], timeout: 5), of: displays)
        #else
            return []
        #endif
    }

    /// The sockets of the displays the desktop session names as its own. A virtual display an
    /// agent opened for a test is never among them.
    static func sockets(environment text: String) -> Set<String> {
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        var sockets = Set<String>()
        if let wayland = values["WAYLAND_DISPLAY"], !wayland.isEmpty {
            if wayland.hasPrefix("/") {
                sockets.insert(wayland)
            } else if let runtime = values["XDG_RUNTIME_DIR"] {
                sockets.insert("\(runtime)/\(wayland)")
            }
        }
        if let display = values["DISPLAY"], display.hasPrefix(":") {
            let number = display.dropFirst().prefix { $0.isNumber }
            if !number.isEmpty { sockets.formUnion(["/tmp/.X11-unix/X\(number)", "@/tmp/.X11-unix/X\(number)"]) }
        }
        return sockets
    }

    /// The processes at the other end of `sockets`, from the table `ss -xpH` prints. The display's
    /// end of a connection carries the socket's path and the program's end only a number, so the
    /// two rows are matched by the numbers each gives for itself and for its peer.
    static func clients(in table: String, of sockets: Set<String>) -> Set<Int32> {
        var peers = Set<Substring>()
        var owners: [Substring: [Int32]] = [:]
        for line in table.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard words.count >= 8 else { continue }
            if sockets.contains(String(words[4])) {
                peers.insert(words[7])
            } else if words.count > 8 {
                owners[words[5]] = pids(in: words[8...].joined(separator: " "))
            }
        }
        return Set(peers.flatMap { owners[$0] ?? [] })
    }

    private static func pids(in users: String) -> [Int32] {
        users.components(separatedBy: "pid=").dropFirst().compactMap { Int32($0.prefix { $0.isNumber }) }
    }
}

/// Which process started which, read once so several questions are answered from one moment.
struct Lineage: Sendable {
    private var children: [Int32: [Int32]] = [:]

    init(parents: [Int32: Int32]) {
        for (pid, parent) in parents { children[parent, default: []].append(pid) }
    }

    static func read() -> Lineage {
        var parents: [Int32: Int32] = [:]
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? [] {
            guard let pid = Int32(entry), let stat = ProcessProbe.readProcText("/proc/\(pid)/stat"),
                let close = stat.lastIndex(of: ")")
            else { continue }
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            if fields.count > 1, let parent = Int32(fields[1]) { parents[pid] = parent }
        }
        return Lineage(parents: parents)
    }

    /// `roots` and everything below them, leaving out `excluded` and what only it leads to.
    func family(of roots: Set<Int32>, excluding excluded: Set<Int32> = []) -> Set<Int32> {
        var found = roots.subtracting(excluded)
        var queue = Array(found)
        while let next = queue.popLast() {
            for child in children[next] ?? [] where !excluded.contains(child) && found.insert(child).inserted {
                queue.append(child)
            }
        }
        return found
    }
}

/// Work that stepped out of the server's control group. An agent that caps a build's memory runs
/// it with `systemd-run --scope`, which puts it in a scope beside the person's apps, with a share
/// of the processor equal to each of theirs and out of the server's sight once the shell that
/// started it is gone.
enum StrayScopes {
    /// The scopes that hold agents' work now: those already known that still exist, and any made
    /// since. A new one is set to yield, and one in which something came up on the person's screen
    /// is let go.
    static func follow(known: Set<String>, apps: Set<Int32>, tree: Lineage) -> Set<String> {
        var kept = known.filter { FileManager.default.fileExists(atPath: $0) }
        for group in kept where !apps.isDisjoint(with: WorkGroups.pids(in: group)) {
            setIdle(group, false)
            kept.remove(group)
        }
        let work = tree.family(of: [getpid()])
        var groups: [Int32: String] = [:]
        for pid in work { groups[pid] = group(of: pid) }
        let found = adoptable(
            groups: groups, work: work, apps: apps, ownRoot: WorkGroups.current?.root ?? WorkGroups.ownGroup(),
            members: { WorkGroups.pids(in: $0) })
        for group in found.subtracting(kept) { setIdle(group, true) }
        return kept.union(found)
    }

    /// The scopes that hold agents' work and nothing else. One named `app-…` is an application by
    /// the desktop's own naming, and one with a process agents did not start is somebody else's.
    static func adoptable(
        groups: [Int32: String], work: Set<Int32>, apps: Set<Int32>, ownRoot: String?,
        members: (String) -> [Int32]
    ) -> Set<String> {
        var scopes = Set<String>()
        for pid in work {
            guard let group = groups[pid], group.hasSuffix(".scope"), !scopes.contains(group) else { continue }
            if let ownRoot, group == ownRoot || group.hasPrefix(ownRoot + "/") { continue }
            guard !unit(group).hasPrefix("app-") else { continue }
            let inside = Set(members(group))
            if !inside.isEmpty, inside.isSubset(of: work), inside.isDisjoint(with: apps) { scopes.insert(group) }
        }
        return scopes
    }

    static func unit(_ group: String) -> String { group.split(separator: "/").last.map(String.init) ?? group }

    static func group(of pid: Int32) -> String? {
        guard let text = ProcessProbe.readProcText("/proc/\(pid)/cgroup") else { return nil }
        return text.split(separator: "\n").first { $0.hasPrefix("0::") }.map { "/sys/fs/cgroup" + $0.dropFirst(3) }
    }

    /// Gives a scope the processor only when nothing beside it wants it, or its ordinary share
    /// back. Everything else the agent asked for, such as its memory limit, stays.
    static func setIdle(_ group: String, _ idle: Bool) {
        Shell.run(
            "systemctl", ["--user", "set-property", "--runtime", unit(group), idle ? "CPUWeight=idle" : "CPUWeight="],
            timeout: 5)
    }
}
