import Foundation
import Testing

@testable import tailscode_server

@Suite("A conversation's title follows its topic")
struct RetitleTests {
    @Test("A title is looked at again once a few messages have gone by")
    func dueAfterThreeMessages() {
        #expect(!SessionStore.retitleDue(turn: 1, titledAt: 1))
        #expect(!SessionStore.retitleDue(turn: 3, titledAt: 1))
        #expect(SessionStore.retitleDue(turn: 4, titledAt: 1))
        #expect(SessionStore.retitleDue(turn: 3, titledAt: nil))
    }

    @Test("A chat begun in a terminal keeps the name it has there, whoever gave it")
    func keepsATerminalName() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("terminal-name-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("-tmp-app", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func adopted(_ name: [String: String]?) async throws -> Session {
            let id = UUID().uuidString
            var lines: [[String: Any]] = [
                [
                    "type": "user", "uuid": "u1", "timestamp": "2026-12-23T10:00:00.000Z", "cwd": "/tmp/app",
                    "message": ["role": "user", "content": "the login page is slow"],
                ]
            ]
            if let name { lines.append(name) }
            let text = try lines.map {
                String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n"
            }.joined()
            try Data(text.utf8).write(to: project.appendingPathComponent("\(id).jsonl"))
            let index = TranscriptIndex(root: root, defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: nil, home: root.path))
            return try #require(await index.session(id))
        }
        let named = try await adopted(["type": "custom-title", "customTitle": "Login"])
        #expect(named.title == "Login" && named.customTitle == true && named.titledAtTurn == 1)
        let written = try await adopted(["type": "ai-title", "aiTitle": "Slow login page"])
        #expect(written.title == "Slow login page" && written.autoTitled == true && written.customTitle == nil)
        #expect(!SessionStore.retitleDue(turn: 2, titledAt: written.titledAtTurn))
        #expect(SessionStore.retitleDue(turn: 4, titledAt: written.titledAtTurn))
        let unnamed = try await adopted(nil)
        #expect(unnamed.autoTitled == nil && unnamed.customTitle == nil && unnamed.titledAtTurn == nil)
    }

    @Test("KEEP, silence and a restatement leave the title alone")
    func keepsTheTitle() {
        #expect(Titler.replacement(from: "KEEP", current: "Fix login crash") == nil)
        #expect(Titler.replacement(from: " keep.\n", current: "Fix login crash") == nil)
        #expect(Titler.replacement(from: "", current: "Fix login crash") == nil)
        #expect(Titler.replacement(from: "\"Fix login crash\"", current: "Fix login crash") == nil)
        #expect(Titler.replacement(from: "One\nTwo", current: "Fix login crash") == nil)
    }

    @Test("A title call saves no session, so no client ever lists it")
    func titleCallLeavesNoTranscript() {
        let arguments = Titler.arguments(prompt: "Write a title")
        #expect(arguments.first == "-p")
        #expect(arguments.contains("--no-session-persistence"))
        #expect(arguments.last == "Write a title")
    }

    @Test("A title call is shown nothing a title could pick up: no prompt of Claude Code's, no tools, no folder that names the job")
    func titleCallSeesOnlyTheConversation() throws {
        let arguments = Titler.arguments(prompt: "Write a title")
        let role = try #require(arguments.firstIndex(of: "--system-prompt"))
        #expect(!arguments[role + 1].lowercased().contains("title"))
        let tools = try #require(arguments.firstIndex(of: "--tools"))
        #expect(arguments[tools + 1] == "")
        #expect(arguments.contains("--strict-mcp-config"))
        #expect(Titler.quiet["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1")
        let folder = Titler.workingFolder().lowercased()
        #expect(!folder.contains("title") && !folder.contains("tailscode") && !folder.contains("bridge"))
    }

    @Test(
        "A label in front of a title is taken off",
        arguments: [
            ("Title: Tailscode landing page critique", "Tailscode landing page critique"),
            ("Tailscode Titler: Transform Libra into Paid App", "Transform Libra into Paid App"),
            ("Titler: iPhone Air overheating", "iPhone Air overheating"),
            ("title: slow login page", "Slow login page"),
            ("Conversation title: GPU Usage TUI in Rust", "GPU Usage TUI in Rust"),
            ("Brief title for the conversation: Glass Report Bug Sidebar", "Glass Report Bug Sidebar"),
            ("Alt-tab title: \"Alt-tab switcher pinned middle screen", "Alt-tab switcher pinned middle screen"),
        ])
    func takesTheLabelOff(raw: String, title: String) {
        #expect(Titler.unlabelled(raw) == title)
        #expect(Titler.replacement(from: raw, current: "x") == title)
        #expect(Titler.verdict(from: "RENAME: \(raw)", current: "x", count: 2) == .renamed(title))
        #expect(Titler.verdict(from: raw, current: "x", count: 2) == .renamed(title))
    }

    @Test(
        "A colon that belongs to the title stays",
        arguments: [
            "Crucible tvOS: pre-roll title", "Fix page title: wrong after reload", "Title bar height on Linux",
            "Libra People: split Daily and Weekly", "Titles: sort by year", "Title:",
        ])
    func leavesOtherColons(title: String) {
        #expect(Titler.unlabelled(title) == title)
    }

    @Test("Stored names lose the label, save one a person gave")
    func repairsStoredNames() throws {
        func stored(_ more: String) throws -> Session {
            try JSONCoding.decoder.decode(
                Session.self,
                from: Data(
                    """
                    {"id":"S","title":"Title: Slow login","createdAt":"2026-12-27T10:00:00Z",
                    "updatedAt":"2026-12-27T10:00:00Z","directory":"/tmp","model":"opus","effort":"high","messages":[],"autoTitled":true\(more)}
                    """.utf8))
        }
        let chapters = #","chapters":[{"title":"Title: Slow login","turn":1,"startedAt":"2026-12-27T10:00:00Z","namedBy":"model"},{"title":"Title: mine","turn":4,"startedAt":"2026-12-27T10:00:00Z","namedBy":"person"}]"#
        let repaired = Titler.withoutLabels(try stored(chapters))
        #expect(repaired.title == "Slow login")
        #expect(repaired.chapters?.map(\.title) == ["Slow login", "Title: mine"])
        #expect(Titler.withoutLabels(try stored(#","customTitle":true"#)).title == "Title: Slow login")
    }

    @Test("A moved topic wears the new title")
    func takesTheNewTitle() {
        #expect(
            Titler.replacement(from: "\"Migrate settings to SQLite.\"", current: "Fix login crash")
                == "Migrate settings to SQLite")
    }
}
