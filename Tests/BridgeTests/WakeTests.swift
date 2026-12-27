import Foundation
import Testing

@testable import tailscode_server

/// An answer the person asked for stays an answer when something sets the agent going again
/// behind it: a finished job, another chat's message, a stop hook. Without a line between them
/// every app read the two as one turn and filed the first away as a step.
@Suite("What woke the agent stands between two answers")
struct WakeTests {
    private func said(_ words: String) -> [String: Any] {
        ["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["text": words]] as [String: Any]]
    }

    private func called(_ id: String) -> [String: Any] {
        [
            "type": "stream_event",
            "event": [
                "type": "content_block_start", "index": 0,
                "content_block": ["type": "tool_use", "id": id, "name": "Bash"] as [String: Any],
            ] as [String: Any],
        ]
    }

    private func user(_ blocks: [[String: Any]]) -> [String: Any] {
        ["type": "user", "message": ["role": "user", "content": blocks] as [String: Any]]
    }

    private func words(_ message: Message) -> String { SessionStore.plainText(message) }

    private func message(_ id: String, _ role: Role, _ words: String) -> Message {
        Message(id: id, role: role, parts: [.text(words)], createdAt: Date(timeIntervalSince1970: 1))
    }

    @Test("A stop hook cuts the turn, and a late result still finds its call")
    func hookCutsTheTurn() {
        var assembler = Assembler(messageID: "X")
        var events: [BridgeEvent] = []
        let hook = user([["type": "text", "text": "Stop hook feedback:\n[/h/follow-through.sh]: Go on."]])
        let result = user([["type": "tool_result", "tool_use_id": "t1", "content": "late"]])
        for object in [called("t1"), said("The whole answer."), hook, said("Nothing to add."), result] {
            assembler.ingest(object, emit: { events.append($0) })
        }
        let messages = assembler.finalMessages()
        #expect(messages.map(\.role) == [.assistant, .user, .assistant])
        #expect(messages[0].id == "X")
        #expect(words(messages[0]) == "The whole answer.")
        #expect(messages[1].notice?.title == "follow-through.sh")
        #expect(words(messages[2]) == "Nothing to add.")
        guard case .tool(let call) = messages[0].parts[0] else { Issue.record("no call"); return }
        #expect(call.output == "late")
        let upserted = events.compactMap { event -> Message? in
            if case .messageUpserted(let message) = event { return message }
            return nil
        }
        #expect(upserted.map(\.id) == messages.dropFirst().map(\.id))
    }

    @Test("A hook that spoke before the agent did, and any other line, cut nothing")
    func nothingToCut() {
        for text in ["Stop hook feedback:\nGo on.", "The reasoning effort was changed."] {
            var assembler = Assembler(messageID: "X")
            if !text.hasPrefix("Stop") { assembler.ingest(said("One."), emit: { _ in }) }
            assembler.ingest(user([["type": "text", "text": text]]), emit: { _ in })
            assembler.ingest(said("Two."), emit: { _ in })
            #expect(assembler.finalMessages().map(\.id) == ["X"])
        }
    }

    @Test("The report of finished work names it")
    func reportIsNamed() {
        let wake = SessionStore.workReport([
            "type": "system", "subtype": "task_notification", "status": "completed",
            "summary": "Background command \"Watch the build\" completed (exit code 0)",
        ])
        #expect(wake?.notice == Notice(work: .command, outcome: .completed, title: "Watch the build"))
        #expect(SessionStore.workReport(["type": "system", "subtype": "init"]) == nil)
    }

    @Test("Two answers in a row from an earlier bridge get the line between them, once")
    func storedChatsAreMarked() {
        let stored = [
            message("u", .user, "status?"), message("a1", .assistant, "The whole answer."),
            message("a2", .assistant, "Nothing new."), message("a3", .assistant, ""),
        ]
        let marked = SessionStore.wakesMarked(stored, agent: nil)
        #expect(marked.map(\.id) == ["u", "a1", "a2-wake", "a2", "a3"])
        #expect(marked[2].notice != nil)
        #expect(SessionStore.wakesMarked(marked, agent: nil) == marked)
        #expect(SessionStore.wakesMarked(stored, agent: "opencode") == stored)
    }

    @Test("The transcript's copy of a wake keeps the name the stream gave it")
    func wakesPairAcrossRecords() {
        let stored = [
            message("u", .user, "go"), message("a1", .assistant, "Yes."),
            HarnessWake.unexplained.message(id: "w", at: Date()), message("a2", .assistant, "Ok."),
        ]
        let folded = [
            message("f1", .user, "go"), message("f2", .assistant, "Yes."),
            HarnessWake.work(summary: "Background command \"x\" completed", outcome: .completed)!
                .message(id: "f3", at: Date()),
            message("f4", .assistant, "Ok."),
        ]
        #expect(SessionStore.named(folded, asPublishedIn: stored).map(\.id) == ["u", "a1", "w", "a2"])
    }
}
