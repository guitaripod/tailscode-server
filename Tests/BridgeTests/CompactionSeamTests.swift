import Foundation
import Testing

@testable import tailscode_server

/// A compaction is a seam in the conversation, and both records of a conversation — the turn the
/// bridge streams and the transcript it reads back — have to hold it in the same shape, or a
/// client watching a `/compact` land sees the seam twice and the chat stays live after it.
@Suite("Compaction seams")
struct CompactionSeamTests {
    private static var boundary: [String: Any] {
        [
        "type": "system", "subtype": "compact_boundary",
        "compact_metadata": [
            "trigger": "manual", "pre_tokens": 513_000, "post_tokens": 12_400,
            "duration_ms": 133_000,
        ] as [String: Any],
        ]
    }
    private static var compacting: [String: Any] {
        [
        "type": "system", "subtype": "status", "status": "compacting",
        ]
    }
    private static var compacted: [String: Any] {
        [
        "type": "system", "subtype": "status", "compact_result": "ok",
        ]
    }
    private static var result: [String: Any] { ["type": "result", "subtype": "success"] }

    private static func delta(_ text: String) -> [String: Any] {
        [
            "type": "stream_event",
            "event": [
                "type": "content_block_delta", "index": 0, "delta": ["text": text],
            ] as [String: Any],
        ]
    }

    private static func blockStart() -> [String: Any] {
        [
            "type": "stream_event",
            "event": [
                "type": "content_block_start", "index": 0,
                "content_block": ["type": "text"] as [String: Any],
            ] as [String: Any],
        ]
    }

    private func seam(_ message: Message) -> Compaction? {
        guard message.parts.count == 1, case .compaction(let value) = message.parts[0] else {
            return nil
        }
        return value
    }

    private func upserts(_ events: [BridgeEvent]) -> [Message] {
        events.compactMap { event in
            if case .messageUpserted(let message) = event { return message }
            return nil
        }
    }

    @Test("A manual /compact settles as one seam under the bubble the store announced")
    func manualCompactIsTheAnnouncedMessage() {
        var assembler = Assembler(messageID: "X")
        var events: [BridgeEvent] = []
        for object in [Self.compacting, Self.compacted, Self.boundary, Self.result] {
            assembler.ingest(object, emit: { events.append($0) })
        }
        let messages = assembler.finalMessages()
        #expect(messages.map(\.id) == ["X"])
        #expect(messages.map(\.role) == [.system])
        #expect(seam(messages[0])?.tokensBefore == 513_000)
        #expect(seam(messages[0])?.trigger == "manual")
        #expect(assembler.didCompact)
        let announced = upserts(events)
        #expect(announced.allSatisfy { $0.id == "X" && $0.role == .system })
        #expect(announced.last.flatMap(seam)?.tokensAfter == 12_400)
    }

    @Test("A compaction in the middle of an answer splits it around the seam")
    func midTurnCompactionSplitsTheAnswer() {
        var assembler = Assembler(messageID: "X")
        var events: [BridgeEvent] = []
        let emit: (BridgeEvent) -> Void = { events.append($0) }
        assembler.ingest(Self.blockStart(), emit: emit)
        assembler.ingest(Self.delta("before the seam"), emit: emit)
        assembler.ingest(Self.compacting, emit: emit)
        assembler.ingest(Self.compacted, emit: emit)
        assembler.ingest(Self.boundary, emit: emit)
        assembler.ingest(Self.blockStart(), emit: emit)
        assembler.ingest(Self.delta("after the seam"), emit: emit)
        assembler.ingest(Self.result, emit: emit)

        let messages = assembler.finalMessages()
        #expect(messages.count == 3)
        #expect(messages[0].id == "X")
        #expect(messages.map(\.role) == [.assistant, .system, .assistant])
        #expect(messages[2].id != "X")
        #expect(seam(messages[1]) != nil)
        #expect(messages[1].id != "X" && messages[1].id != messages[2].id)

        let announced = upserts(events)
        let seamAt = announced.firstIndex { $0.role == .system }
        let afterAt = announced.firstIndex { $0.id == messages[2].id }
        #expect(seamAt != nil && afterAt != nil && seamAt! < afterAt!)
        let deltaTargets = events.compactMap { event -> String? in
            if case .partTextDelta(let id, _) = event { return id }
            return nil
        }
        #expect(deltaTargets == ["X", messages[2].id])
    }

    @Test("A compaction before the first word leaves no empty bubble behind")
    func compactionBeforeTheFirstWord() {
        var assembler = Assembler(messageID: "X")
        var events: [BridgeEvent] = []
        let emit: (BridgeEvent) -> Void = { events.append($0) }
        assembler.ingest(Self.compacting, emit: emit)
        assembler.ingest(Self.compacted, emit: emit)
        assembler.ingest(Self.boundary, emit: emit)
        assembler.ingest(Self.blockStart(), emit: emit)
        assembler.ingest(Self.delta("the answer"), emit: emit)
        assembler.ingest(Self.result, emit: emit)

        let messages = assembler.finalMessages()
        #expect(messages.map(\.role) == [.system, .assistant])
        #expect(messages[0].id == "X")
        let announced = upserts(events)
        #expect(announced.contains { $0.id == messages[1].id && $0.role == .assistant })
        #expect(!announced.contains { $0.id == "X" && $0.role == .assistant })
    }

    private func message(_ id: String, _ role: Role, _ parts: [Part]) -> Message {
        Message(id: id, role: role, parts: parts, createdAt: Date(timeIntervalSince1970: 0))
    }

    @Test("The transcript's seam wears the name the turn streamed it under")
    func seamPairsWithSeam() {
        let stored = [
            message("STORE-U", .user, [.text("/compact")]),
            message("STORE-S", .system, [.compaction(Compaction(tokensBefore: 513_000))]),
        ]
        let folded = [
            message("fold-u", .user, [.text("/compact")]),
            message(
                "fold-s", .system,
                [.compaction(Compaction(tokensBefore: 513_000, summary: "the summary"))]),
        ]
        let named = SessionStore.named(folded, asPublishedIn: stored)
        #expect(named.map(\.id) == ["STORE-U", "STORE-S"])
    }

    @Test("A seam is never taken for the answer that follows it")
    func seamNeverPairsWithWords() {
        let stored = [
            message("STORE-U", .user, [.text("/compact")]),
            message("STORE-S", .assistant, [.compaction(Compaction())]),
            message("STORE-U2", .user, [.text("next")]),
        ]
        let folded = [
            message("fold-u", .user, [.text("/compact")]),
            message("fold-a", .assistant, [.text("Done.")]),
            message("fold-u2", .user, [.text("next")]),
        ]
        let named = SessionStore.named(folded, asPublishedIn: stored)
        #expect(named.map(\.id) == ["STORE-U", "fold-a", "fold-u2"])
    }

    @Test("Across a gap a seam is identified by its numbers alone")
    func seamAnchorsOnItsNumbers() {
        let stored = [
            message("STORE-A", .assistant, [.text("a partial the store kept")]),
            message("STORE-S", .system, [.compaction(Compaction(tokensBefore: 513_000))]),
            message("STORE-T", .system, [.compaction(Compaction(tokensBefore: 99))]),
        ]
        let folded = [
            message("fold-a", .assistant, [.text("what the terminal wrote instead, quite different")]),
            message("fold-t", .system, [.compaction(Compaction(tokensBefore: 99))]),
        ]
        let named = SessionStore.named(folded, asPublishedIn: stored)
        #expect(named.map(\.id) == ["fold-a", "STORE-T"])
    }
}
