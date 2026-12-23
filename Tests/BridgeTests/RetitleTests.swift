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

    @Test("A moved topic wears the new title")
    func takesTheNewTitle() {
        #expect(
            Titler.replacement(from: "\"Migrate settings to SQLite.\"", current: "Fix login crash")
                == "Migrate settings to SQLite")
    }
}
