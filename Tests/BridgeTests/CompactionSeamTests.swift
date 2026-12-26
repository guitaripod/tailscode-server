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

    private static func boundary(before: Int, after: Int, ms: Int) -> [String: Any] {
        [
            "type": "system", "subtype": "compact_boundary",
            "compact_metadata": [
                "trigger": "auto", "pre_tokens": before, "post_tokens": after, "duration_ms": ms,
            ] as [String: Any],
        ]
    }

    @Test("Every compaction of a long turn keeps its own numbers and its own time", arguments: [true, false])
    func seamsKeepTheirOwnNumbers(resultFirst: Bool) throws {
        var assembler = Assembler(messageID: "A")
        let emit: (BridgeEvent) -> Void = { _ in }
        let trades = [(370_000, 30_000, 72_000), (367_000, 22_000, 56_000), (380_000, 41_000, 90_000)]
        for (before, after, ms) in trades {
            assembler.ingest(Self.blockStart(), emit: emit)
            assembler.ingest(Self.delta("work before \(before)"), emit: emit)
            let record = Self.boundary(before: before, after: after, ms: ms)
            let pair = resultFirst ? [Self.compacted, record] : [record, Self.compacted]
            for line in [Self.compacting] + pair { assembler.ingest(line, emit: emit) }
            Thread.sleep(forTimeInterval: 0.01)
        }
        assembler.ingest(Self.result, emit: emit)
        let first = assembler.finalMessages().filter { seam($0) != nil }
        #expect(first.compactMap { seam($0)?.tokensBefore } == trades.map(\.0))
        #expect(first.compactMap { seam($0)?.tokensAfter } == trades.map(\.1))
        #expect(first.compactMap { seam($0)?.durationMs } == trades.map { Double($0.2) })
        #expect(zip(first, first.dropFirst()).allSatisfy { $0.createdAt < $1.createdAt })
        let again = assembler.finalMessages().filter { seam($0) != nil }
        #expect(again.map(\.createdAt) == first.map(\.createdAt), "a read does not move a seam to now")
    }

    @Test("Numbers an older version wrote on every seam of a turn are left to the last one")
    func borrowedNumbersAreTakenBack() {
        func message(_ id: String, _ role: Role, _ part: Part) -> Message {
            Message(id: id, role: role, parts: [part], createdAt: Date(timeIntervalSince1970: 0))
        }
        let shared = Compaction(trigger: "auto", tokensBefore: 368_643, tokensAfter: 23_536, durationMs: 56_158)
        var last = shared
        last.summary = "what is carried"
        let own = Compaction(trigger: "auto", tokensBefore: 371_000, tokensAfter: 20_000, durationMs: 41_000)
        let read = StoreWriter.withoutBorrowedNumbers([
            message("s0", .system, .compaction(shared)), message("u", .user, .text("go on")),
            message("s1", .system, .compaction(shared)), message("a", .assistant, .text("work")),
            message("s2", .system, .compaction(shared)), message("s3", .system, .compaction(last)),
            message("u2", .user, .text("again")), message("s4", .system, .compaction(own)),
            message("s5", .system, .compaction(last)),
        ])
        let bare = Compaction(trigger: "auto")
        #expect(read.compactMap(seam) == [shared, bare, bare, last, own, last])
        #expect(read.map(\.id) == ["s0", "u", "s1", "a", "s2", "s3", "u2", "s4", "s5"])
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
