import Foundation
import Testing

@testable import tailscode_server

/// A chat a terminal's Claude Code keeps, with the lines a test gives it, each written so many seconds ago.
private struct TerminalChat {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("terminal-chat-\(UUID().uuidString)", isDirectory: true)
    let id = UUID().uuidString.lowercased()

    private var project: URL { root.appendingPathComponent("-work", isDirectory: true) }

    func index() -> TranscriptIndex { TranscriptIndex(root: root) }

    func keep(_ lines: [[String: Any]], secondsAgo: Double) throws {
        try write(lines, to: project.appendingPathComponent("\(id).jsonl"), secondsAgo: secondsAgo)
    }

    /// An agent the chat sent out, which wrote something this long ago and has not reported back.
    func sendOutAgent(secondsAgo: Double) throws {
        let file = project.appendingPathComponent("\(id)/subagents/agent-a1b2c3.jsonl")
        try write(
            [["type": "user", "isSidechain": true, "message": ["role": "user", "content": "Read the tests"]]], to: file,
            secondsAgo: secondsAgo)
    }

    private func write(_ lines: [[String: Any]], to file: URL, secondsAgo: Double) throws {
        let at = Date().addingTimeInterval(-secondsAgo)
        let text = try lines.map { line in
            let whole = line.merging(["cwd": "/work", "timestamp": at.ISO8601Format()]) { own, _ in own }
            return String(decoding: try JSONSerialization.data(withJSONObject: whole), as: UTF8.self) + "\n"
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.joined().write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: file.path)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    static var prompt: [String: Any] { ["type": "user", "message": ["role": "user", "content": "Get it under a second."]] }

    static func answer(_ block: [String: Any], stop: String) -> [String: Any] {
        [
            "type": "assistant",
            "message": [
                "id": "msg_1", "role": "assistant", "model": "claude-opus-5-6", "stop_reason": stop, "content": [block],
            ],
        ]
    }

    static var done: [String: Any] { answer(["type": "text", "text": "Done. Shall I ship it?"], stop: "end_turn") }

    static var working: [String: Any] {
        answer(["type": "tool_use", "id": "toolu_1", "name": "Bash", "input": ["command": "make"]], stop: "tool_use")
    }

    static var asking: [String: Any] {
        let question: [String: Any] = ["question": "Ship it?", "options": [["label": "Yes"], ["label": "No"]]]
        return answer(
            ["type": "tool_use", "id": "toolu_2", "name": "AskUserQuestion", "input": ["questions": [question]]],
            stop: "tool_use")
    }
}

/// A second Claude Code is never started beside one that is at work, and a chat that waits for its person is
/// not one at work.
@Suite("Whether a terminal's Claude Code is at work in a chat")
struct AtWorkElsewhereTests {
    private func isAtWork(_ last: [String: Any], secondsAgo: Double) async throws -> Bool {
        let chat = TerminalChat()
        defer { chat.cleanUp() }
        try chat.keep([TerminalChat.prompt, last], secondsAgo: secondsAgo)
        return await chat.index().isAtWorkElsewhere(chat.id, countingAgents: true)
    }

    @Test("An answer to what it said a moment ago goes out: its turn is over")
    func overAMomentAgo() async throws {
        #expect(try await !isAtWork(TerminalChat.done, secondsAgo: 1))
    }

    @Test("So does one to the question it has stopped at")
    func asksSinceAMoment() async throws {
        #expect(try await !isAtWork(TerminalChat.asking, secondsAgo: 1))
    }

    @Test("In the middle of a turn, or just given a prompt, it is at work")
    func inTheMiddle() async throws {
        #expect(try await isAtWork(TerminalChat.working, secondsAgo: 1))
        #expect(try await isAtWork(TerminalChat.prompt, secondsAgo: 1))
    }

    @Test("A turn that has written nothing for longer than half a minute is taken for one nobody runs any more")
    func silentForLong() async throws {
        #expect(try await !isAtWork(TerminalChat.working, secondsAgo: 60))
    }

    @Test("Agents it sent out keep it at work after its own turn, unless they are known to be this server's")
    func agentsAreOut() async throws {
        for ago in [1.0, 40.0] {
            let chat = TerminalChat()
            defer { chat.cleanUp() }
            try chat.keep([TerminalChat.prompt, TerminalChat.done], secondsAgo: ago)
            try chat.sendOutAgent(secondsAgo: 1)
            let index = chat.index()
            #expect(await index.isAtWorkElsewhere(chat.id, countingAgents: true), "\(ago) s after its last word")
            #expect(await !index.isAtWorkElsewhere(chat.id, countingAgents: false), "\(ago) s after its last word")
        }
    }
}
