import Foundation
import Testing

@testable import tailscode_server

/// A home directory with Claude Code put in it by hand, in whichever places a test says.
private struct HomeWithClaude {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("where-claude-\(UUID().uuidString)", isDirectory: true)

    var note: URL { root.appendingPathComponent(".tailscode-server/claude-path") }

    /// - Parameter named: what `BRIDGE_CLAUDE` says.
    func program(named: String? = nil) -> ClaudeProgram {
        ClaudeProgram(named: named, home: root.path, note: note, folders: [at("brew/bin"), at("usr/bin")])
    }

    func at(_ place: String) -> String { root.appendingPathComponent(place).path }

    @discardableResult
    func put(_ place: String, runs: Bool = true, says script: String = "#!/bin/sh\n") throws -> String {
        let file = root.appendingPathComponent(place)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: runs ? 0o755 : 0o644], ofItemAtPath: file.path)
        return file.path
    }

    func leaveNote(_ path: String) throws {
        try FileManager.default.createDirectory(
            at: note.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("\(path)\n".utf8).write(to: note)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Where Claude Code is")
struct ClaudeProgramTests {
    @Test(
        "It is found wherever it was installed",
        arguments: [
            ".local/bin/claude", "brew/bin/claude", "usr/bin/claude", ".nvm/versions/node/v22.13.1/bin/claude",
            ".local/share/mise/installs/node/24/bin/claude", ".asdf/installs/nodejs/20.1.0/bin/claude",
            ".local/share/fnm/node-versions/v22.0.0/installation/bin/claude",
            "Library/Application Support/fnm/node-versions/v22.0.0/installation/bin/claude",
        ])
    func isFound(place: String) throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let path = try home.put(place)
        #expect(home.program().path == path)
        #expect(home.program().isInstalled)
    }

    @Test("The folders a server looks in by itself hold those of Homebrew, npm, pnpm and a distribution's packages")
    func knowsTheFolders() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let known = ClaudeProgram.knownFolders(home: "/home/somebody")
        for folder in [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/home/linuxbrew/.linuxbrew/bin",
            "/home/somebody/.npm-global/bin", "/home/somebody/.volta/bin", "/home/somebody/.bun/bin",
            "/home/somebody/Library/pnpm", "/home/somebody/.claude/local",
        ] {
            #expect(known.contains(folder), "\(folder)")
        }
    }

    @Test("Its own installer's place comes first, then the one the person's terminal runs it from")
    func inOrder() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        try home.put(".nvm/versions/node/v24.1.0/bin/claude")
        try home.put("brew/bin/claude")
        #expect(home.program().path == home.at("brew/bin/claude"))
        let theirs = try home.put("somewhere of their own/claude")
        try home.leaveNote(theirs)
        #expect(home.program().path == theirs)
        try home.put(".local/bin/claude")
        #expect(home.program().path == home.at(".local/bin/claude"))
    }

    @Test("A place noted once and gone since is passed over, and so is a file that cannot run or a folder of that name")
    func passesOver() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        try home.leaveNote(home.at("gone/claude"))
        try home.put(".local/bin/claude", runs: false)
        try home.put("brew/bin/claude/readme")
        let path = try home.put("usr/bin/claude")
        #expect(home.program().path == path)
    }

    @Test("Of the versions of Node a manager keeps, the newest that has it is taken")
    func newestNode() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        try home.put(".nvm/versions/node/v9.11.2/bin/claude")
        let newest = try home.put(".nvm/versions/node/v22.13.1/bin/claude")
        try home.put(".nvm/versions/node/v24.0.0/bin/node")
        #expect(home.program().path == newest)
    }

    @Test("What BRIDGE_CLAUDE names is the program, right or wrong, and an empty name is none")
    func named() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let own = try home.put(".local/bin/claude")
        #expect(home.program(named: "/nowhere/claude").path == "/nowhere/claude")
        #expect(!home.program(named: "/nowhere/claude").isInstalled)
        #expect(home.program(named: "").path == own)
        #expect(ClaudeProgram(at: own).isInstalled)
    }

    @Test("A copy that is a script starts with the node beside it, not with an older one the service knows")
    func findsItsNode() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let path = try home.put(".nvm/versions/node/v24.1.0/bin/claude", says: "#!/usr/bin/env node\n")
        try home.put(".nvm/versions/node/v24.1.0/bin/node", says: "#!/bin/sh\necho its own, asked for $2\n")
        try home.put("older/node", says: "#!/bin/sh\necho an older one\n")
        let service = ["PATH": "\(home.at("older")):/usr/bin:/bin"]
        let said = Shell.run(path, ["--version"], environment: ClaudeProgram.environment(running: path, in: service))
        #expect(said == "its own, asked for --version\n")
    }

    @Test("The order of the PATH is changed only for a node beside the program, and no folder is on it twice")
    func keepsTheOrder() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let path = try home.put("brew/bin/claude")
        let own = home.at("brew/bin")
        func searched(_ given: String) -> String? { ClaudeProgram.environment(running: path, in: ["PATH": given])["PATH"] }
        #expect(searched("/usr/bin:\(own):/bin") == "/usr/bin:\(own):/bin")
        #expect(searched("/usr/bin:/bin") == "/usr/bin:/bin:\(own)")
        try home.put("brew/bin/node")
        #expect(searched("/usr/bin:\(own):/bin") == "\(own):/usr/bin:/bin")
        #expect(searched("/usr/bin:/bin") == "\(own):/usr/bin:/bin")
    }

    @Test("With none anywhere it is not installed, and one that arrives while the server runs is there at the next look")
    func arrives() throws {
        let home = HomeWithClaude()
        defer { home.cleanUp() }
        let program = home.program()
        #expect(!program.isInstalled)
        #expect(program.path == home.at(".local/bin/claude"))
        let path = try home.put("brew/bin/claude")
        #expect(program.isInstalled)
        #expect(program.path == path)
    }
}
