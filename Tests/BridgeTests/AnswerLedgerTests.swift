import Foundation
import Testing

@testable import tailscode_server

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
