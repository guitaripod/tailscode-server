import Foundation

/// Where Claude Code is on this machine.
///
/// Its own installer puts it in `~/.local/bin`. Homebrew, npm and a Linux distribution's packages each put
/// it somewhere else, and a terminal finds it on a PATH that a service does not have. A server that looked
/// in the first place alone said Claude Code was not installed on a computer whose terminal runs it.
struct ClaudeProgram: Sendable {
    private let named: String?
    private let home: String
    private let note: URL?
    private let folders: [String]

    /// - Parameters:
    ///   - named: what `BRIDGE_CLAUDE` says. Nothing else is looked at then.
    ///   - note: the file the installer leaves with the place the person's own terminal runs it from.
    ///   - folders: the folders a command is looked for in, the ones this service knows when nil.
    init(named: String?, home: String, note: URL?, folders: [String]? = nil) {
        self.named = named.flatMap { $0.isEmpty ? nil : $0 }
        self.home = home
        self.note = note
        self.folders = folders ?? Self.knownFolders(home: home)
    }

    /// The program at this path and nowhere else.
    init(at path: String) {
        self.init(named: path, home: "", note: nil, folders: [])
    }

    /// Looked for each time: somebody may install it, or move it, while the server runs. Where there is
    /// none, this is the place its own installer would put it.
    var path: String {
        if let named { return named }
        let own = "\(home)/.local/bin/claude"
        return [own, noted].compactMap(\.self).first(where: Self.runs)
            ?? folders.lazy.map { "\($0)/claude" }.first(where: Self.runs)
            ?? nodeFolders.lazy.map { "\($0)/claude" }.first(where: Self.runs)
            ?? own
    }

    var isInstalled: Bool { Self.runs(path) }

    /// What a chat says where there is none to answer in it.
    static var missing: String {
        "⚠️ Claude Code was not found on this computer. Install it and send this again. If it is there, name the "
            + "program with BRIDGE_CLAUDE in \(ServerIdentity.stateDirectory())/config.env."
    }

    /// What it is started with: its own folder on the PATH, and before every other where a `node` is beside
    /// it. A copy from npm may be a script that takes the first `node` there is. The one it was installed
    /// with may be in a folder no service has on its PATH, and an older one elsewhere cannot run it.
    static func environment(
        running path: String, in given: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let own = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let known = (given["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        var environment = given
        if runs("\(own)/node") {
            environment["PATH"] = ([own] + known.filter { $0 != own }).joined(separator: ":")
        } else if !known.contains(own) {
            environment["PATH"] = (known + [own]).joined(separator: ":")
        }
        return environment
    }

    private var noted: String? {
        note.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The folders every command is looked for in, and those where package managers put this one.
    static func knownFolders(home: String) -> [String] {
        CommandLocator.searchPath(home: home) + [
            "\(home)/.claude/local", "\(home)/.volta/bin", "\(home)/.npm-packages/bin", "\(home)/n/bin",
            "\(home)/Library/pnpm", "\(home)/.local/share/pnpm", "\(home)/.yarn/bin", "\(home)/.nix-profile/bin",
            "/opt/local/bin", "/home/linuxbrew/.linuxbrew/bin", "/run/current-system/sw/bin", "/snap/bin",
        ]
    }

    /// npm's commands under a manager of Node versions are kept once for each version: the newest first.
    private var nodeFolders: [String] {
        let kept = [
            (".nvm/versions/node", "bin"), (".local/share/mise/installs/node", "bin"),
            (".asdf/installs/nodejs", "bin"), (".local/share/fnm/node-versions", "installation/bin"),
            ("Library/Application Support/fnm/node-versions", "installation/bin"),
        ]
        return kept.flatMap { root, inside in
            ((try? FileManager.default.contentsOfDirectory(atPath: "\(home)/\(root)")) ?? [])
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(home)/\(root)/\($0)/\(inside)" }
        }
    }

    private static func runs(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && !isFolder.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
