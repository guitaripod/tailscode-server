import Foundation
import Testing

@testable import tailscode_server

@Suite("The folder Claude Code keeps its own things in")
struct ClaudeFolderTests {
    @Test(
        "It is the one in the home folder until CLAUDE_CONFIG_DIR names another by its whole path",
        arguments: [
            (nil, "/home/person/.claude"), ("", "/home/person/.claude"), ("some/folder", "/home/person/.claude"),
            ("~/.config/claude", "/home/person/.claude"), ("/srv/claude", "/srv/claude"),
            ("/srv/my claude/", "/srv/my claude"),
        ] as [(String?, String)])
    func isNamed(moved: String?, expected: String) {
        let environment = moved.map { ["CLAUDE_CONFIG_DIR": $0] } ?? [:]
        #expect(ClaudeFolder.path(home: "/home/person", environment: environment) == expected)
    }

    @Test("Work a dead process left behind is found where the chats are")
    func findsWorkThere() throws {
        let projects = FileManager.default.temporaryDirectory
            .appendingPathComponent("moved-claude-\(UUID().uuidString)/projects", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: projects.deletingLastPathComponent()) }
        let run = projects.appendingPathComponent("-srv-weather/chat-1/subagents/workflows/run-1", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data(#"{"type":"started","key":"one"}"#.utf8).write(to: run.appendingPathComponent("journal.jsonl"))
        let left = BackgroundScan.pending(
            claudeSessionID: "chat-1", directory: "/srv/weather", projects: projects.path)
        #expect(left.workflows.map(\.id) == ["run-1"])
        let elsewhere = BackgroundScan.pending(
            claudeSessionID: "chat-1", directory: "/srv/weather", projects: "/nowhere/projects")
        #expect(elsewhere.workflows.isEmpty)
    }
}
