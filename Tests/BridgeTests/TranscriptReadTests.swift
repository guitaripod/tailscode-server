import Foundation
import Testing

@testable import tailscode_server

/// A transcript written line by line the way the CLI writes one.
private struct Transcript {
    let root: URL
    let id = UUID().uuidString.lowercased()
    let path: String
    private var clock = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("reads-\(UUID().uuidString)")
        let project = root.appendingPathComponent("-home-reads")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        path = project.appendingPathComponent("\(id).jsonl").path
        FileManager.default.createFile(atPath: path, contents: nil)
    }

    private mutating func stamp() -> String {
        clock.addTimeInterval(1)
        return clock.formatted(TranscriptParser.fractionalTimestamp)
    }

    func append(raw: String) throws {
        let handle = try #require(FileHandle(forWritingAtPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(raw.utf8))
    }

    mutating func prompt(_ text: String) throws {
        try append(raw: #"{"type":"user","uuid":"\#(UUID().uuidString)","timestamp":"\#(stamp())","message":{"role":"user","content":"\#(text)"}}"# + "\n")
    }

    mutating func answer(_ text: String) throws {
        try append(raw: #"{"type":"assistant","uuid":"\#(UUID().uuidString)","timestamp":"\#(stamp())","message":{"id":"\#(UUID().uuidString)","role":"assistant","model":"claude-opus-5","stop_reason":"end_turn","content":[{"type":"text","text":"\#(text)"}]}}"# + "\n")
    }

    mutating func goal(_ condition: String, met: Bool) throws {
        try append(raw: #"{"type":"attachment","timestamp":"\#(stamp())","attachment":{"type":"goal_status","condition":"\#(condition)","met":\#(met)}}"# + "\n")
    }

    func index() -> TranscriptIndex {
        TranscriptIndex(
            root: root,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "high", home: root.path))
    }

    var size: Int { TranscriptIndex.statSize(path) ?? 0 }

    var folded: TranscriptFold {
        var fold = TranscriptFold(sessionID: id)
        _ = fold.consume(path: path, from: 0, upTo: size)
        return fold
    }
}

@Suite struct GoalReadTests {
    @Test func theNewestRecordIsFoundWithoutFoldingAndAgreesWithTheFold() async throws {
        var transcript = try Transcript()
        let index = transcript.index()
        try transcript.prompt("hello")
        try transcript.answer("a goal_status is only a word here")
        #expect(await index.goal(atPath: transcript.path) == nil)
        try transcript.goal("ship it", met: false)
        try transcript.answer(String(repeating: "x", count: 9 << 20))
        #expect(await index.goal(atPath: transcript.path)?.condition == "ship it")
        #expect(await index.goal(atPath: transcript.path) == transcript.folded.goal)
        try transcript.goal("ship it", met: true)
        #expect(await index.goal(atPath: transcript.path)?.met == true)
        #expect(await index.goal(atPath: transcript.path) == transcript.folded.goal)
    }

    @Test func aLineStillBeingWrittenIsReadOnceItEnds() throws {
        var transcript = try Transcript()
        try transcript.prompt("hello")
        let whole = #"{"type":"attachment","attachment":{"type":"goal_status","condition":"later","met":false}}"#
        try transcript.append(raw: String(whole.prefix(60)))
        var read = GoalRead()
        read.advance(atPath: transcript.path)
        #expect(read.goal == nil)
        try transcript.append(raw: String(whole.dropFirst(60)) + "\n")
        read.advance(atPath: transcript.path)
        #expect(read.goal?.condition == "later")
        #expect(read.offset == transcript.size)
    }

    @Test func aFileReplacedByAShorterOneIsReadFromItsBeginning() throws {
        var transcript = try Transcript()
        try transcript.goal("a rather long condition that fills the line", met: false)
        var read = GoalRead()
        read.advance(atPath: transcript.path)
        #expect(read.goal != nil)
        try Data(#"{"type":"mode"}"#.utf8 + [0x0A]).write(to: URL(fileURLWithPath: transcript.path))
        read.advance(atPath: transcript.path)
        #expect(read.goal == nil)
    }
}

@Suite struct TranscriptGrowthTests {
    /// The fold of an old chat is let go; reading it again to report one new line must not report
    /// the whole conversation as new.
    @Test func aLineAddedToAnOldChatReportsOnlyItself() async throws {
        var transcript = try Transcript()
        for turn in 0..<20 {
            try transcript.prompt("prompt \(turn)")
            try transcript.answer("answer \(turn)")
        }
        let index = transcript.index()
        let known = transcript.size
        try transcript.prompt("one more")
        let first = try #require(await index.advanceReportingChanges(atPath: transcript.path, since: known))
        #expect(first.messages.count == 41)
        #expect(first.changed == [try #require(first.messages.last?.id)])
    }

    /// A client opening the chat folds the new line before the observer's sweep gets to it.
    @Test func anotherReaderDoesNotHideAChangeFromTheObserver() async throws {
        var transcript = try Transcript()
        try transcript.prompt("one")
        let index = transcript.index()
        _ = await index.advanceReportingChanges(atPath: transcript.path)
        let known = transcript.size
        try transcript.answer("two")
        _ = await index.foldedMessages(atPath: transcript.path)
        let advance = try #require(await index.advanceReportingChanges(atPath: transcript.path, since: known))
        #expect(advance.changed == [try #require(advance.messages.last?.id)])
    }

    @Test func aTranscriptNeverSeenReportsAllOfItself() async throws {
        var transcript = try Transcript()
        try transcript.prompt("one")
        try transcript.answer("two")
        let advance = try #require(await transcript.index().advanceReportingChanges(atPath: transcript.path))
        #expect(advance.changed.count == 2)
    }

    @Test func bookkeepingIsNotTakenForANewerConversation() async throws {
        var transcript = try Transcript()
        try transcript.prompt("one")
        try transcript.answer("two")
        let said = try #require(TranscriptParser.lastContentDate(atPath: transcript.path))
        try transcript.append(raw: #"{"type":"last-prompt","lastPrompt":"one"}"# + "\n")
        let index = transcript.index()
        #expect(await index.lastSaid(transcript.id, after: said) == nil)
        #expect(await index.lastSaid(transcript.id, after: said.addingTimeInterval(-1)) == said)
    }

    @Test func theEndOfALongTranscriptWearsTheIdsOfTheWhole() throws {
        var transcript = try Transcript()
        for turn in 0..<30 {
            try transcript.prompt("prompt \(turn)")
            try transcript.answer(String(repeating: "z", count: 100_000))
        }
        let end = try #require(
            TranscriptIndex.recentMessages(atPath: transcript.path, size: transcript.size, sessionID: transcript.id))
        let whole = transcript.folded.snapshot
        #expect(end.first?.role == .user)
        #expect(end.count >= 10 && end.count < whole.count)
        #expect(end == Array(whole.suffix(end.count)))
    }

    @Test func theEndOfATranscriptIsReadWithoutFoldingUnlessItIsShort() async throws {
        var transcript = try Transcript()
        try transcript.prompt("one")
        try transcript.answer("two")
        #expect(await transcript.index().end(of: transcript.id)?.count == 2)

        for turn in 0..<30 {
            try transcript.prompt("prompt \(turn)")
            try transcript.answer(String(repeating: "z", count: 100_000))
        }
        let index = transcript.index()
        let end = try #require(await index.end(of: transcript.id))
        #expect(end.count >= 10 && end.count < 62)
        #expect(end.last?.id == transcript.folded.snapshot.last?.id)

        try transcript.prompt("one enormous turn")
        for _ in 0..<9 { try transcript.answer(String(repeating: "y", count: 1 << 20)) }
        #expect(await index.end(of: transcript.id) == nil)
    }
}

@Suite struct HubFeedTests {
    @Test func eventsAreNumberedInTheOrderTheyWereTold() async {
        let hub = Hub()
        let feed = HubFeed(into: hub)
        let attachment = await hub.attach(sinceEpoch: nil, sinceSeq: nil)
        for index in 0..<3000 { feed.publish(.listRemove(id: "\(index)")) }
        var told: [String] = []
        for await frame in attachment.stream {
            if case .listRemove(let id) = frame.event { told.append(id) }
            if told.count == 3000 { break }
        }
        #expect(told == (0..<3000).map(String.init))
        await hub.detach(attachment.id)
    }
}

@Suite struct AnswerLedgerTests {
    private func message(_ id: String, _ text: String, role: Role = .assistant) -> Message {
        Message(id: id, role: role, parts: [.text(text)], createdAt: Date(timeIntervalSince1970: 1_790_000_000))
    }

    private func session(_ messages: [Message], active: Bool = false) -> Session {
        var session = Session(
            id: "s", title: "T", directory: nil, claudeSessionID: nil, model: "opus", effort: "high",
            createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_790_000_000), messages: messages)
        session.active = active
        return session
    }

    /// What a client does with a difference, as docs/protocol.md words it.
    private func apply(_ partial: Session, onto held: [Message]) throws -> [Message] {
        let delta = try #require(partial.delta)
        let joint = try #require(held.firstIndex { $0.id == delta.through })
        var kept = Array(held[...joint])
        for message in delta.rewritten {
            kept[try #require(kept.firstIndex { $0.id == message.id })] = message
        }
        return kept + partial.messages
    }

    @Test func aDifferencePutTogetherIsTheWholeAnswer() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let ledger = AnswerLedger()
            let before = (0..<Int.random(in: 1...12, using: &random)).map { message("m\($0)", "text \($0)") }
            let tag = try ledger.answer(for: session(before)).tag
            if Bool.random() { ledger.letGo(idle: .zero) }
            var after = before
            for _ in 0..<Int.random(in: 0...4, using: &random) {
                switch Int.random(in: 0...3, using: &random) {
                case 0: after.append(message(UUID().uuidString, "new"))
                case 1 where after.count > 1: after.remove(at: Int.random(in: 1..<after.count))
                case 2 where !after.isEmpty:
                    let index = Int.random(in: 0..<after.count)
                    after[index] = message(after[index].id, UUID().uuidString)
                default: after.insert(message(UUID().uuidString, "between"), at: Int.random(in: 1...after.count))
                }
            }
            let now = session(after)
            let answer = try ledger.answer(for: now)
            #expect((answer.tag == tag) == (after == before))
            let partial = try #require(ledger.difference(of: now, answer, ifNoneMatch: tag))
            #expect(try apply(partial, onto: before) == after)
        }
    }

    @Test func anUnchangedConversationKeepsItsTagAndAnythingElseMovesIt() throws {
        let ledger = AnswerLedger()
        let messages = [message("a", "one"), message("b", "two")]
        let tag = try ledger.answer(for: session(messages)).tag
        #expect(try ledger.answer(for: session(messages)).tag == tag)
        #expect(try AnswerLedger().answer(for: session(messages)).tag == tag)
        #expect(try ledger.answer(for: session(messages, active: true)).tag != tag)
        #expect(try ledger.answer(for: session(messages.reversed())).tag != tag)
    }

    @Test func aTagNobodyRemembersIsAnsweredWhole() throws {
        let ledger = AnswerLedger()
        let now = session([message("a", "one")])
        let answer = try ledger.answer(for: now)
        #expect(ledger.difference(of: now, answer, ifNoneMatch: "\"another\"") == nil)
    }

    @Test func messagesAreLetGoAndTheConversationsKeptAreBounded() throws {
        let ledger = AnswerLedger()
        for index in 0..<(AnswerLedger.conversationsKept + 10) {
            var one = session([message("a", "one")])
            one.id = "s\(index)"
            _ = try ledger.answer(for: one)
        }
        #expect(ledger.heldMessages == AnswerLedger.conversationsKept)
        ledger.letGo(idle: .zero)
        #expect(ledger.heldMessages == 0)
    }

    @Test func aTailIsBoundedByWeightAndReachesBackToItsPrompt() {
        let heavy = String(repeating: "h", count: 200_000)
        let messages = (0..<10).flatMap { turn in
            [message("u\(turn)", "ask", role: .user), message("a\(turn)", heavy), message("b\(turn)", heavy)]
        }
        #expect(TranscriptTail.start(in: messages, count: 30) == 27)
        let light = (0..<50).map { message("m\($0)", "x", role: $0.isMultiple(of: 2) ? .user : .assistant) }
        #expect(TranscriptTail.start(in: light, count: 30) == 20)
        #expect(TranscriptTail.start(in: [], count: 30) == 0)
    }
}
