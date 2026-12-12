import Foundation

/// A game Steam started and is still running.
struct RunningGame: Sendable, Equatable {
    var pid: Int32
    var appID: String?
    var title: String?
    var since: Date
}

/// Finds a game Steam is running. Every game Steam starts, a store game or a shortcut the person
/// added, runs under Steam's `reaper` with `SteamLaunch` among its arguments for as long as the
/// game lives, so that one process says both that a game runs and which one.
enum SteamGames {
    /// The first Steam launch alive under `proc`, named from Steam's own records where it can be.
    static func running(proc: String = "/proc", roots: [String] = steamRoots) -> RunningGame? {
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: proc)) ?? [] {
            guard let pid = Int32(entry), let args = arguments(of: pid, proc: proc), isLaunch(args) else { continue }
            let appID = appID(in: args)
            return RunningGame(
                pid: pid, appID: appID, title: title(appID: appID, args: args, roots: roots),
                since: started(pid, proc: proc) ?? Date())
        }
        return nil
    }

    /// Whether the launch found earlier is still the same game, read from that one process only.
    static func stillRunning(_ game: RunningGame, proc: String = "/proc") -> Bool {
        guard let args = arguments(of: game.pid, proc: proc) else { return false }
        return isLaunch(args) && appID(in: args) == game.appID
    }

    /// When the process started: its start in clock ticks after boot (`stat` field 22) added to
    /// the boot time `/proc/stat` gives, so a game already running when the server came up keeps
    /// its own start.
    static func started(_ pid: Int32, proc: String = "/proc") -> Date? {
        guard let stat = read("\(proc)/\(pid)/stat"), let close = stat.lastIndex(of: ")"),
            let boot = read("\(proc)/stat")?
                .split(separator: "\n").first(where: { $0.hasPrefix("btime ") })
                .flatMap({ Double($0.dropFirst("btime ".count)) })
        else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19, let ticks = Double(fields[19]) else { return nil }
        let hertz = Double(sysconf(Int32(_SC_CLK_TCK)))
        guard hertz > 0 else { return nil }
        return Date(timeIntervalSince1970: boot + ticks / hertz)
    }

    /// A proc file's text; procfs reports every file as empty, so it is read to its end rather
    /// than by its size.
    private static func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    static func arguments(of pid: Int32, proc: String = "/proc") -> [String]? {
        guard let data = FileManager.default.contents(atPath: "\(proc)/\(pid)/cmdline"), !data.isEmpty else { return nil }
        return data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Steam's reaper with its launch marker as an argument of its own; a shell whose one long
    /// argument merely mentions it is not the game.
    static func isLaunch(_ args: [String]) -> Bool {
        guard let first = args.first, (first as NSString).lastPathComponent == "reaper" else { return false }
        return args.contains("SteamLaunch")
    }

    static func appID(in args: [String]) -> String? {
        args.first { $0.hasPrefix("AppId=") }.map { String($0.dropFirst("AppId=".count)) }
    }

    /// The store's name from the game's manifest in any of Steam's libraries, else the name of
    /// the program the launch runs, else nil.
    static func title(appID: String?, args: [String], roots: [String]) -> String? {
        if let appID, let name = manifestName(appID: appID, roots: roots) { return name }
        guard let marker = args.firstIndex(of: "--") else { return nil }
        let program = args[(marker + 1)...].last { $0.contains("/") && !$0.hasPrefix("-") }
        guard let program else { return nil }
        let name = ((program as NSString).lastPathComponent as NSString).deletingPathExtension
        return name.isEmpty ? nil : name
    }

    static let steamRoots: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/.local/share/Steam", "\(home)/.steam/steam",
            "\(home)/.var/app/com.valvesoftware.Steam/.local/share/Steam",
        ]
    }()

    private static func manifestName(appID: String, roots: [String]) -> String? {
        var libraries: [String] = []
        for root in roots {
            libraries.append(root)
            let folders = (try? String(contentsOfFile: "\(root)/steamapps/libraryfolders.vdf", encoding: .utf8)) ?? ""
            libraries += values(of: "path", in: folders)
        }
        var seen = Set<String>()
        for library in libraries where seen.insert(library).inserted {
            guard let manifest = try? String(contentsOfFile: "\(library)/steamapps/appmanifest_\(appID).acf", encoding: .utf8),
                let name = values(of: "name", in: manifest).first, !name.isEmpty
            else { continue }
            return name
        }
        return nil
    }

    /// Every quoted value of `key` in one of Steam's text files.
    static func values(of key: String, in text: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\"", omittingEmptySubsequences: true)
                .map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard parts.count >= 2, parts[0] == key else { return nil }
            return parts[1]
        }
    }
}
