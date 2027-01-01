import Foundation
import TranscriptKit

/// Who speaks in a conversation that a guest was brought into: one model at a time, the guest the
/// person spoke to first. A model that has something to put to the other says so by opening a
/// paragraph with its handle, and the floor goes there; nobody named means the person is next.
enum Floor {
    /// How many times the floor may pass between models before the person is asked back in.
    static let handoverLimit = 8
    static let briefLimit = 24_000
    static let messageLimit = 6_000
    static let tag = "peer-results"

    /// What the conversation's own model is called beside its guests: a Claude model by its family,
    /// any other by its id. A guest of the same name leaves it `lead`, so a handle always names one
    /// of them.
    static func ownHandle(model: String, guests: [String]) -> String {
        var own = PeerRoster.handle(PeerDesk.modelWords(model))
        if own.hasPrefix("claude-"), let family = own.split(separator: "-").dropFirst().first { own = String(family) }
        return own.isEmpty || guests.contains(own) ? "lead" : own
    }

    /// The one of `handles` an answer hands the floor to: the last paragraph outside code that
    /// opens with `@` and a handle. A handle in the middle of a sentence only speaks of somebody.
    static func handedTo(_ answer: String, among handles: [String]) -> String? {
        var fenced = false
        var opensParagraph = true
        var found: String?
        for raw in answer.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fenced.toggle()
                opensParagraph = false
                continue
            }
            guard !fenced else { continue }
            guard !line.isEmpty else {
                opensParagraph = true
                continue
            }
            if opensParagraph, let named = opening(line, among: handles) { found = named }
            opensParagraph = false
        }
        return found
    }

    /// The handle a line opens with, bold or not, and never the beginning of a longer one.
    private static func opening(_ line: String, among handles: [String]) -> String? {
        let bare = line.drop { $0 == "*" || $0 == "_" }
        guard bare.first == "@" else { return nil }
        let name = bare.dropFirst().lowercased()
        return handles.sorted { $0.count > $1.count }.first { handle in
            guard name.hasPrefix(handle) else { return false }
            let after = name.dropFirst(handle.count)
            guard let next = after.first else { return true }
            guard next == "." else { return !next.isLetter && !next.isNumber && next != "-" && next != "_" && next != "/" }
            return after.dropFirst().first.map { !$0.isLetter && !$0.isNumber } ?? true
        }
    }

    /// Whether a message is one the conversation's own model never had: a guest's, the line where
    /// the floor passed, or the person's words to a guest.
    static func isAside(_ message: Message) -> Bool {
        message.speaker != nil || message.addressed?.isEmpty == false
    }

    /// What was said since `handle` last spoke, or since the conversation's own model did for nil,
    /// as the one who is about to speak reads it. Nil when there is nothing it has not heard.
    static func unheard(by handle: String?, in messages: [Message], own: String) -> String? {
        let last = messages.lastIndex { message in
            message.role == .assistant && message.speaker?.handle == handle && !SessionStore.plainText(message).isEmpty
        }
        let since = last.map { Array(messages[($0 + 1)...]) } ?? messages
        let missed = handle == nil ? since.filter(isAside) : since
        return brief(missed, own: own)
    }

    /// Messages as a script, every line under who said it, the newest kept when they are too long.
    static func brief(_ messages: [Message], own: String) -> String? {
        var lines: [String] = []
        var size = 0
        for message in messages.reversed() {
            guard message.role != .system, message.notice == nil else { continue }
            let words = PeerChatPage.plain(SessionStore.plainText(message))
            guard !words.isEmpty else { continue }
            let line = "\(teller(message, own: own)): \(cut(words))"
            guard lines.isEmpty || size + line.count <= briefLimit else {
                lines.append("[Earlier messages are left out.]")
                break
            }
            size += line.count
            lines.append(line)
        }
        return lines.isEmpty ? nil : lines.reversed().joined(separator: "\n\n")
    }

    private static func teller(_ message: Message, own: String) -> String {
        guard message.role == .user else { return "@" + (message.speaker?.handle ?? own) }
        guard let spokenTo = message.addressed, !spokenTo.isEmpty else { return "Person" }
        return "Person, to " + spokenTo.map { "@" + $0.handle }.joined(separator: " and ")
    }

    private static func cut(_ words: String) -> String {
        guard words.count > messageLimit else { return words }
        return words.prefix(messageLimit / 4) + "\n[… cut …]\n" + words.suffix(messageLimit * 3 / 4)
    }

    /// What a guest is told before the words it answers.
    static func welcome(
        guest: String, own: String, others: [String], chat: String, machine: String, folder: String?, changes: Bool,
        heard: String?
    ) -> String {
        var body = "The person brought you into the chat \"\(PeerRoster.escaped(chat))\" on \(PeerRoster.escaped(machine)), where you are @\(guest). The chat's own model is @\(own)"
        let rest = others.filter { $0 != guest && $0 != own }
        if !rest.isEmpty { body += ", and " + rest.map { "@" + $0 }.joined(separator: " and ") + " is here too" }
        body += ". Your answer appears in that chat under your own name, so speak to the person directly and say nothing about being brought in."
        if let folder { body += " Your folder is \(folder)." }
        body += changes
            ? " It is the chat's own folder and nobody else works in it while you speak: do there what the person asks. Do not commit unless they ask."
            : " Do not change any file: read, run what you need to, and answer."
        body += "\n\n" + manners(other: own, otherIs: "the chat's own model")
        var text = "<peer-task lead=\"\(PeerRoster.escaped(own))\" chat=\"\(PeerRoster.escaped(chat))\" machine=\"\(PeerRoster.escaped(machine))\" role=\"guest\" run=\"\(guest)\">\n\(body)\n</peer-task>"
        if let heard {
            text += "\n\n<\(tag) floor=\"\(guest)\">\nSaid in the chat so far:\n\n\(sealed(heard))\n</\(tag)>"
        }
        return text
    }

    /// How a model passes the floor and when it should not.
    static func manners(other: String, otherIs: String) -> String {
        "To put something to \(otherIs), in front of the person, end with a paragraph that opens with @\(other) and says what you want from it. It answers in the same chat and you hear what it says. Do that when its answer would change something: a disagreement to settle, a fact only it has, work that is its to do. When there is nothing left to settle, name nobody, and the person speaks next."
    }

    /// The prompt of a turn that `from` handed over: what was said since, and who waits.
    static func handover(from: String, heard: String?, to handle: String) -> String {
        var text = ""
        if let heard {
            text = "<\(tag) floor=\"\(handle)\">\nSaid in this chat since you last spoke:\n\n\(sealed(heard))\n</\(tag)>\n\n"
        }
        return text + "@\(from) put that to you in front of the person, who reads your answer here. Answer it. "
            + manners(other: from, otherIs: "@\(from)")
    }

    /// What a guest spoken to again has not heard, set before the person's next words to it.
    static func caughtUpGuest(_ heard: String, handle: String) -> String {
        "<\(tag) floor=\"\(handle)\">\nSaid in this chat since you last spoke:\n\n\(sealed(heard))\n</\(tag)>"
    }

    /// What the conversation's own model has not heard, set before the person's next words to it.
    static func caughtUp(_ heard: String) -> String {
        "<\(tag) floor=\"own\">\nSaid in this chat since you last spoke, by the person and a model they brought in. That talk is over: the person speaks to you now, so answer them yourself and put nothing to the other model unless they name it again.\n\n\(sealed(heard))\n</\(tag)>"
    }

    private static func sealed(_ words: String) -> String {
        words.replacingOccurrences(of: "</\(tag)>", with: "<\\/\(tag)>")
    }

    /// Whether a message read back from an agent's own file is the prompt of a turn that was handed
    /// over, which nobody typed and the conversation holds as the line where the floor passed.
    static func isHandover(_ message: Message) -> Bool {
        guard message.role == .user, message.notice == nil else { return false }
        let text = SessionStore.plainText(message)
        return text.contains("put that to you in front of the person, who reads your answer here.")
            && (text.hasPrefix("<\(tag) floor=") || text.hasPrefix("@"))
    }

    /// A person's message read back from an agent's own file without what the bridge set before it.
    static func undressed(_ message: Message) -> Message {
        guard message.role == .user, case .text(let text)? = message.parts.first(where: { if case .text = $0 { true } else { false } }),
            text.hasPrefix("<\(tag) floor="), let close = text.range(of: "</\(tag)>")
        else { return message }
        var bare = message
        let words = text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        bare.parts = message.parts.map { if case .text(text) = $0 { .text(words) } else { $0 } }
        return bare
    }

    /// An agent's own file as the conversation reads: without the prompts of turns handed over.
    static func cleaned(_ file: [Message]) -> [Message] {
        file.filter { !isHandover($0) }.map(undressed)
    }

    /// `file` with what the conversation holds and the agent's own file never did put back, each
    /// where it stood: after the message before it, or by its time when that one is not in the file.
    static func woven(_ file: [Message], with stored: [Message]) -> [Message] {
        guard stored.contains(where: isAside) else { return file }
        var result = file
        var before: String?
        for message in stored {
            defer { before = message.id }
            guard isAside(message), !result.contains(where: { $0.id == message.id }) else { continue }
            if let before, let index = result.firstIndex(where: { $0.id == before }) {
                result.insert(message, at: index + 1)
            } else {
                let index = result.firstIndex { $0.createdAt > message.createdAt } ?? result.endIndex
                result.insert(message, at: index)
            }
        }
        return result
    }
}

/// What a guest is told as it is given the floor: the whole of it when it has no conversation of its
/// own here yet, and only what it has not heard when it has.
struct GuestPrompt: Sendable, Equatable {
    var opening: String
    var continuing: String
}
