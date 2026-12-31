import Foundation

/// Why a run failed, as opencode keeps it on the record that closes the run: its own sentence, and
/// the provider's whole reply beside it.
///
/// opencode's sentence is the reply's top line, which a router fills with "Provider returned error"
/// whatever happened. The reason is then further in, under `error.metadata.raw`, as a sentence or as
/// another provider's reply written into a string.
struct OpencodeRunError: Decodable, Sendable {
    struct Response: Decodable, Sendable {
        var body: String?
    }

    var message: String?
    var response: Response?

    private static let empty = "provider returned error"

    /// The failure as the provider put it, with when it lets up where the reply says so.
    func words(now: Date = Date()) -> String? {
        let said = Self.text(message)
        let reply = Self.object(response?.body)?["error"] as? [String: Any]
        let metadata = reply?["metadata"] as? [String: Any]
        let isEmpty = said.map { $0.lowercased() == Self.empty } ?? true
        let inner = isEmpty ? Self.reason(metadata?["raw"] as? String) : nil
        guard let words = inner ?? said ?? Self.text(reply?["message"] as? String) else { return nil }
        guard ModelRefusal.resetDelay(in: words.lowercased()) == nil,
            let reset = Self.reset(metadata?["headers"] as? [String: Any]), reset > now
        else { return words }
        let ended = words.hasSuffix(".") ? words : words + "."
        return "\(ended) Resets in \(ModelRefusal.span(reset.timeIntervalSince(now)))."
    }

    /// The sentence in what the provider behind a router replied.
    private static func reason(_ raw: String?) -> String? {
        guard let object = object(raw) else { return text(raw) }
        let error = object["error"] as? [String: Any]
        return text(error?["message"] as? String) ?? text(object["message"] as? String)
            ?? text(object["error"] as? String) ?? text(raw)
    }

    /// The moment `X-RateLimit-Reset` names, in milliseconds since 1970.
    private static func reset(_ headers: [String: Any]?) -> Date? {
        guard let value = headers?["X-RateLimit-Reset"],
            let milliseconds = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        else { return nil }
        return OpencodeAPI.date(milliseconds)
    }

    private static func object(_ text: String?) -> [String: Any]? {
        guard let data = text?.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func text(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
