import Foundation

/// What a round says it came to, read from the end of its last answer. The form is lines a person
/// can read as they are — `Headline:`, `Did:`, `Learned:`, `Next:`, `Ask:` — because the same
/// answer stands in the round's conversation, and because every agent can write it.
struct HorizonReport: Sendable, Equatable {
    struct Question: Sendable, Equatable {
        var text: String
        var choices: [String]
    }

    var headline: String
    var did: [String] = []
    var learned: [String] = []
    var next: String?
    var asks: [Question] = []
    /// Ids of questions it no longer needs answered.
    var withdrawn: [String] = []
    var reached = false

    static let nothingNew = "NOTHING NEW"
    static let lineLimit = 400
    static let lines = 12
    static let choiceLimit = 4

    var isQuiet: Bool { headline.uppercased().hasPrefix(Self.nothingNew) && asks.isEmpty }

    /// The report in `answer`, or nil where it holds none. Only what follows the last headline
    /// counts, so a report quoted earlier in the answer is not mistaken for the one it ends with.
    static func read(_ answer: String) -> HorizonReport? {
        let lines = answer.split(whereSeparator: \.isNewline).map { label(of: String($0)) }
        guard let first = lines.lastIndex(where: { $0?.name == "headline" }), let headline = lines[first]?.text,
            !headline.isEmpty
        else { return nil }
        var report = HorizonReport(headline: clipped(headline))
        for case let line? in lines[(first + 1)...] where !line.text.isEmpty {
            switch line.name {
            case "did": if report.did.count < Self.lines { report.did.append(clipped(line.text)) }
            case "learned": if report.learned.count < Self.lines { report.learned.append(clipped(line.text)) }
            case "next": report.next = report.next.map { clipped($0 + " " + line.text) } ?? clipped(line.text)
            case "ask": if report.asks.count < 3, let ask = question(line.text) { report.asks.append(ask) }
            case "withdraw": report.withdrawn += line.text.split { !$0.isLetter && !$0.isNumber }.map { $0.lowercased() }
            case "reached": report.reached = ["yes", "true"].contains(word(line.text))
            default: continue
            }
        }
        return report
    }

    /// The first sentence of an answer that carries no report, so a round that forgot its form
    /// still says something.
    static func fallback(_ answer: String) -> String? {
        let line = answer.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#*->_` \t")) }
            .first { !$0.isEmpty }
        return line.map { String($0.prefix(200)) }
    }

    private static let labels: Set<String> = ["headline", "did", "learned", "next", "ask", "withdraw", "reached"]

    private static func label(of line: String) -> (name: String, text: String)? {
        let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t-*•>#"))
        guard let colon = bare.firstIndex(of: ":") else { return nil }
        let name = bare[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " *_`")).lowercased()
        guard labels.contains(name) else { return nil }
        let text = bare[bare.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t*"))
        return (name, text)
    }

    /// `question | choice | choice`. Short choices, which a person presses rather than types.
    private static func question(_ text: String) -> Question? {
        let pieces = text.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let asked = pieces.first else { return nil }
        return Question(
            text: clipped(asked), choices: pieces.dropFirst().prefix(choiceLimit).map { String($0.prefix(60)) })
    }

    private static func word(_ text: String) -> String {
        text.lowercased().prefix { $0.isLetter }.description
    }

    private static func clipped(_ text: String) -> String { String(text.prefix(lineLimit)) }
}
