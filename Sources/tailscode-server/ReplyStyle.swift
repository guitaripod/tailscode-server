/// How long the person wants replies, as the app that sent the last message said it (Tailscode's
/// Clean). It is the conversation's from that message on and rides after the person's words in
/// every prompt the agent is handed, so a reply that would not be read is never written. A
/// person never sees it: everything that reads a prompt back out of a transcript takes it off.
enum ReplyStyle {
    static let open = "<reply-style>"
    static let close = "</reply-style>"
    static let limit = 1_200

    /// The style a send asks for: nil leaves the conversation's as it is, an empty one clears it.
    static func stored(_ asked: String?) -> String?? {
        guard let asked else { return .none }
        let trimmed = asked.trimmingCharacters(in: .whitespacesAndNewlines)
        return .some(trimmed.isEmpty ? nil : String(trimmed.prefix(limit)))
    }

    /// The prompt the agent is handed. A command is handed as it was typed.
    static func attach(_ prompt: String, _ style: String?) -> String {
        guard let style, !style.isEmpty, !prompt.hasPrefix("/") else { return prompt }
        return prompt + "\n\n" + open + "\n" + style + "\n" + close
    }

    /// A prompt read back out of a transcript, without the style a send put after it.
    static func strip(_ text: String) -> String {
        guard let end = text.range(of: close, options: .backwards),
            text[end.upperBound...].allSatisfy(\.isWhitespace),
            let start = text.range(of: open, options: .backwards, range: text.startIndex..<end.lowerBound)
        else { return text }
        var kept = text[..<start.lowerBound]
        while let last = kept.last, last.isWhitespace { kept.removeLast() }
        return String(kept)
    }
}
