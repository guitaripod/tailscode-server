import Crypto
import Foundation

/// What a session read says when it answers with the difference from the copy a client holds.
///
/// `messages` beside it are the ones after ``through``, whole and in order. A client keeps its own
/// copy up to and including that message, puts each of ``rewritten`` over the message of the same
/// id, and holds exactly what a full read would have given it.
struct TranscriptDelta: Codable, Sendable, Equatable {
    var through: String
    var rewritten: [Message]
    /// What the whole conversation weighs, for a client that budgets what it holds.
    var bytes: Int
}

/// What this bridge recently answered each conversation's readers with, message by message, so the
/// next read of it can be answered with what has changed since.
///
/// Every reconnect, record check and settled turn reads a conversation again, and all but the last
/// message or two are the ones the client already has. The whole of it used to be encoded, hashed
/// and gzipped each time, which was most of what a busy bridge spent its processor on, and then sent.
/// Here each message is digested once and again only when it changes; the tag of an answer is made of
/// those digests, so finding nothing new costs a comparison, and a client that names a tag still
/// remembered here is sent the messages whose digests moved.
///
/// Only digests are kept for long. The messages they were made from are held while a conversation is
/// being read, sharing the store's own storage, and let go soon after (``letGo(idle:)``).
final class AnswerLedger: @unchecked Sendable {
    struct Mark: Equatable {
        var digest: Data
        var bytes: Int
    }

    struct Answer {
        var tag: String
        var ids: [String]
        var marks: [Mark]

        var bytes: Int { marks.reduce(0) { $0 + $1.bytes } }
    }

    private struct Slot {
        var messages: [Message]
        var answers: [Answer]
        var touched: ContinuousClock.Instant
    }

    /// Clients of one conversation read it at different moments, so a few answers back are kept.
    static let answersKept = 6
    static let conversationsKept = 64

    private let lock = NSLock()
    private var slots: [String: Slot] = [:]

    /// The answer `session` makes, remembered as the newest one its readers were given.
    func answer(for session: Session) throws -> Answer {
        let slot = lock.withLock { slots[session.id] }
        let known = slot?.messages ?? []
        let knownMarks = slot?.answers.last?.marks ?? []
        let marks = try session.messages.enumerated().map { index, message in
            if index < known.count, index < knownMarks.count, known[index] == message {
                return knownMarks[index]
            }
            let data = try JSONCoding.stableEncoder.encode(message)
            return Mark(digest: Data(SHA256.hash(data: data).prefix(16)), bytes: data.count)
        }
        var envelope = session
        envelope.messages = []
        var hash = SHA256()
        hash.update(data: try JSONCoding.stableEncoder.encode(envelope))
        for mark in marks { hash.update(data: mark.digest) }
        let answer = Answer(
            tag: Validation.tag(digest: hash.finalize()), ids: session.messages.map(\.id), marks: marks)
        remember(answer, messages: session.messages, of: session.id)
        return answer
    }

    private func remember(_ answer: Answer, messages: [Message], of id: String) {
        lock.withLock {
            var answers = slots[id]?.answers.filter { $0.tag != answer.tag } ?? []
            answers.append(answer)
            slots[id] = Slot(
                messages: messages, answers: answers.suffix(Self.answersKept), touched: .now)
            while slots.count > Self.conversationsKept,
                let oldest = slots.min(by: { $0.value.touched < $1.value.touched })?.key
            { slots[oldest] = nil }
        }
    }

    /// `session` cut down to what a client holding the answer tagged in `ifNoneMatch` lacks, or
    /// nil when that answer is not remembered, shares no beginning with this one, or holds two
    /// messages under one id, which a client could not tell apart.
    func difference(of session: Session, _ answer: Answer, ifNoneMatch: String) -> Session? {
        let held = lock.withLock {
            slots[session.id]?.answers.last { Validation.matches(ifNoneMatch, $0.tag) }
        }
        guard let held else { return nil }
        let kept = zip(held.ids, answer.ids).prefix { $0 == $1 }.count
        guard kept > 0, Set(answer.ids.prefix(kept)).count == kept else { return nil }
        var partial = session
        partial.messages = Array(session.messages[kept...])
        partial.delta = TranscriptDelta(
            through: answer.ids[kept - 1],
            rewritten: (0..<kept).filter { held.marks[$0] != answer.marks[$0] }
                .map { session.messages[$0] },
            bytes: answer.bytes)
        return partial
    }

    /// Lets go of the messages of every conversation nobody has read within `idle`. Their digests
    /// stay, so a client that comes back is still sent only what changed.
    func letGo(idle: Duration = .seconds(120), now: ContinuousClock.Instant = .now) {
        lock.withLock {
            for (id, slot) in slots where now - slot.touched >= idle && !slot.messages.isEmpty {
                slots[id]?.messages = []
            }
        }
    }

    var heldMessages: Int { lock.withLock { slots.values.reduce(0) { $0 + $1.messages.count } } }
}

/// The end of a conversation, for a client that wants to show it before it has read the rest.
enum TranscriptTail {
    /// About what a phone draws from in the first moment. One answer can be a megabyte of tool
    /// output, so a tail is measured by weight as well as by count.
    static let budget = 256 * 1024
    static let most = 200

    /// The newest messages of `messages`, at most `count` and about ``budget`` bytes of them, but
    /// always back to the person's latest prompt: an answer without its question is not an end.
    static func start(in messages: [Message], count: Int) -> Int {
        var start = messages.count
        var weight = 0
        var prompted = false
        while start > 0 {
            let next = messages[start - 1]
            weight += self.weight(of: next)
            let fits = messages.count - start < count && weight <= budget
            guard fits || !prompted else { break }
            start -= 1
            if next.role == .user { prompted = true }
        }
        return start
    }

    static func weight(of message: Message) -> Int {
        message.parts.reduce(into: 0) { total, part in
            switch part {
            case .text(let text), .reasoning(let text): total += text.utf8.count
            case .tool(let call): total += call.input.utf8.count + (call.output?.utf8.count ?? 0)
            default: total += 256
            }
        }
    }
}
