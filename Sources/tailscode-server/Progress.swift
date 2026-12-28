import Foundation

/// News from work that is still going on, which says one line after another.
///
/// Claude Code can watch a job and is set going again by every line the job prints. Each of those
/// turns ends in a sentence such as "Step 3 is running", and a chat that puts a line in front of
/// every one of them is a page of noise about nothing. So a short sentence that nobody asked for
/// gives way to the next: the two are one turn, and every app shows the last words of a turn and
/// keeps the earlier ones in the account of its work.
///
/// What the person might miss never gives way: an answer they asked for, one about work that ended,
/// a question, a file, a link or a path, and anything longer than a sentence or two.
enum Progress {
    /// The longest answer that counts as a word on the way.
    static let longest = 280

    /// Whether the answer these messages end in gives way to one that begins now for no reason the
    /// harness has told.
    static func goesOn<Messages: BidirectionalCollection>(after messages: Messages) -> Bool
    where Messages.Element == Message {
        guard let last = messages.last, last.role == .assistant, isBrief(last) else { return false }
        return messages.last { $0.role != .assistant }.map(isUnexplained) ?? false
    }

    /// The messages of a chat with one line, not many, in front of such a run of sentences, and
    /// with a line where an earlier bridge stored two answers one straight after the other.
    static func folded(_ messages: [Message]) -> [Message] {
        lined(messages, betweenAnswers: true)
    }

    /// The transcript's account of a chat, where a line a watched job printed is written like the
    /// report of work that failed.
    static func read(_ messages: [Message]) -> [Message] {
        let told = messages.map { message in
            guard message.notice != nil, SessionStore.plainText(message).hasPrefix("Monitor event: ")
            else { return message }
            return HarnessWake.unexplained.message(id: message.id, at: message.createdAt)
        }
        return lined(told, betweenAnswers: false)
    }

    private static func lined(_ messages: [Message], betweenAnswers: Bool) -> [Message] {
        var kept: [Message] = []
        kept.reserveCapacity(messages.count)
        for message in messages {
            if message.role == .assistant, !message.isBlank, let before = kept.last {
                if isUnexplained(before) {
                    if goesOn(after: kept.dropLast()) { kept.removeLast() }
                } else if betweenAnswers, before.role == .assistant, before.endsInWords, !goesOn(after: kept) {
                    kept.append(HarnessWake.unexplained.message(id: message.id + "-wake", at: message.createdAt))
                }
            }
            kept.append(message)
        }
        return kept
    }

    private static func isUnexplained(_ message: Message) -> Bool {
        message.notice == HarnessWake.unexplained.notice
    }

    private static func isBrief(_ message: Message) -> Bool {
        let words = SessionStore.plainText(message).trimmingCharacters(in: .whitespacesAndNewlines)
        let holdsFile = message.parts.contains { part in
            if case .file = part { return true }
            return false
        }
        return !holdsFile && !words.isEmpty && words.count <= longest && !words.hasSuffix("?")
            && !words.contains { $0 == "/" || $0.isNewline }
    }
}

extension Message {
    /// Whether it holds nothing at all.
    var isBlank: Bool {
        parts.allSatisfy { part in
            guard case .text(let words) = part else { return false }
            return words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Whether the last thing in it, apart from files, is something said.
    var endsInWords: Bool {
        let last = parts.last { part in
            if case .file = part { return false }
            return true
        }
        guard case .text(let words)? = last else { return false }
        return !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
