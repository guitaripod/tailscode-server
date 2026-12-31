import Foundation

/// Why a model's provider would not answer, read from the words a failed turn ended with, so a
/// card can say it in a sentence and a client can mark the model before anyone picks it again.
/// Added to, never renamed.
struct ModelRefusal: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        /// The account's balance or plan limit is used up.
        case balance
        /// Too many requests for now; it passes on its own.
        case limit
        /// The provider has no key, or refused the one it has.
        case key
        /// The agent is not signed in to the provider.
        case signIn
        /// The agent does not run that model.
        case model
        /// The provider's free models are used up for now. Only its free models wear it; a paid
        /// one may still answer.
        case free
    }

    var kind: Kind
    /// The provider as the model names it: `opencode-go`, `kimi-code`, `deepseek`.
    var provider: String?
    /// The provider as a person reads it: "OpenCode Go".
    var providerName: String?
    /// When the provider said it takes requests again.
    var resetsAt: Date?
    /// When the refusal was heard.
    var at: Date
    /// The refusal as one plain sentence, for a lead and for a client that cannot word the kind.
    var words: String

    /// How long a refusal that named no reset is believed.
    static func believed(_ kind: Kind) -> TimeInterval {
        switch kind {
        case .limit: return 2 * 60
        case .free: return 3600
        case .balance: return 6 * 3600
        case .key, .signIn, .model: return 24 * 3600
        }
    }

    /// Whether the refusal still stands at `now`.
    func stands(at now: Date) -> Bool {
        if let resetsAt { return now < resetsAt }
        return now.timeIntervalSince(at) < Self.believed(kind)
    }

    /// The refusal a failed turn's words carry, nil for any other failure. `model` is the model as
    /// the agent names it (`opencode-go/glm-5.3`), `agent` the agent's name.
    static func read(_ failure: String, model: String?, agent: String, now: Date = Date()) -> ModelRefusal? {
        let text = cleaned(failure)
        guard !text.isEmpty else { return nil }
        let lowered = text.lowercased()
        guard let kind = kind(of: lowered) else { return nil }
        let provider = provider(in: lowered, model: model)
        let name = provider.map(displayName) ?? agent
        let resets = resetDelay(in: lowered).map { now.addingTimeInterval($0) }
        return ModelRefusal(
            kind: kind, provider: provider, providerName: name, resetsAt: resets, at: now,
            words: sentence(kind, provider: name, agent: agent, model: model, resets: resets, now: now))
    }

    /// The refusal for a model the agent does not run.
    static func unknownModel(_ model: String, agent: String, machine: String, now: Date = Date()) -> ModelRefusal {
        ModelRefusal(
            kind: .model, provider: nil, providerName: agent, resetsAt: nil, at: now,
            words: "\(agent) does not run \(model) on \(machine). Pick one of the models it lists.")
    }

    /// The failure without the transport's wrapping: "Internal error: turn failed: …" and an error
    /// type glued to the front say nothing a person needs.
    static func cleaned(_ failure: String) -> String {
        var text = failure.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrappers = [#"^Internal error:\s*"#, #"^turn failed:\s*"#, #"^[A-Za-z]+Error:\s*"#, #"^Error:\s*"#]
        var changed = true
        while changed {
            changed = false
            for wrapper in wrappers {
                if let range = text.range(of: wrapper, options: .regularExpression) {
                    text.removeSubrange(range)
                    changed = true
                }
            }
        }
        return text
    }

    private static func kind(of text: String) -> Kind? {
        if text.contains("not signed in to") || text.contains("is signed out") { return .signIn }
        let free = ["free usage limit", "free usage", "free tier", "free quota", "free limit", "free requests", "free-models-per-"]
        if free.contains(where: text.contains) { return .free }
        let balance = [
            "usage limit reached", "insufficient balance", "insufficient_balance", "insufficient credit",
            "insufficient_quota", "exceeded your current quota", "quota exceeded", "out of credits",
            "credit balance is too low", "payment required", "billing", "402 ", "http 402",
            "spending limit", "monthly limit", "weekly limit",
        ]
        if balance.contains(where: text.contains) { return .balance }
        let key = [
            "no api key", "api key not", "invalid api key", "invalid_api_key", "invalid x-api-key",
            "incorrect api key", "missing api key", "401 ", "http 401", "unauthorized", "authentication_error",
        ]
        if key.contains(where: text.contains) { return .key }
        let limit = ["rate limit", "rate-limit", "rate_limit", "too many requests", "429 ", "http 429", "overloaded"]
        if limit.contains(where: text.contains) { return .limit }
        if text.contains("model not found") || text.contains("unknown model") || text.contains("model_not_found") {
            return .model
        }
        return nil
    }

    /// The provider the refusal is about: the model's own first part, or a provider the words name.
    private static func provider(in text: String, model: String?) -> String? {
        if let route = model.flatMap(routeOfPair) { return route }
        if let model, let slash = model.firstIndex(of: "/"), slash != model.startIndex {
            return String(model[..<slash])
        }
        for (id, _) in names where text.contains(id) { return id }
        return nil
    }

    /// The provider route of a model DeepSeek Harness names as a pair,
    /// `["deepseek-official","deepseek-v4-flash"]`, so its refusal names DeepSeek, not the agent.
    private static func routeOfPair(_ model: String) -> String? {
        guard model.hasPrefix("["), let data = model.data(using: .utf8),
            let pair = try? JSONDecoder().decode([String].self, from: data), let route = pair.first, !route.isEmpty
        else { return nil }
        return route
    }

    private static let names: [(String, String)] = [
        ("opencode-go", "OpenCode Go"), ("opencode", "OpenCode Zen"), ("kimi-code", "Kimi Code"),
        ("moonshot", "Moonshot"), ("deepseek", "DeepSeek"), ("ollama-cloud", "Ollama Cloud"),
        ("ollama", "Ollama"), ("openrouter", "OpenRouter"), ("anthropic", "Anthropic"), ("openai", "OpenAI"),
        ("xai", "xAI"), ("google", "Google"), ("gemini", "Gemini"), ("zai", "Z.ai"), ("groq", "Groq"),
        ("mistral", "Mistral"), ("github-copilot", "GitHub Copilot"),
    ]

    static func displayName(_ provider: String) -> String {
        if let known = names.first(where: { $0.0 == provider }) { return known.1 }
        if provider.hasPrefix("deepseek") { return "DeepSeek" }
        return provider.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Seconds until the provider takes requests again, from "resets in 14d 3h", "try again in
    /// 34s", "retry after 20 seconds" or "in 1m30s".
    static func resetDelay(in text: String) -> TimeInterval? {
        let leads = [#"resets? in "#, #"try again in "#, #"retry after "#, #"retry in "#, #"available again in "#]
        for lead in leads {
            guard let start = text.range(of: lead, options: .regularExpression) else { continue }
            let rest = text[start.upperBound...].prefix(40)
            if let seconds = duration(String(rest)) { return seconds }
        }
        return nil
    }

    private static func duration(_ text: String) -> TimeInterval? {
        let pattern = #"^\s*((?:\d+(?:\.\d+)?\s*(?:days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z])\s*,?\s*(?:and\s*)?)+)"#
        guard let whole = text.range(of: pattern, options: .regularExpression) else { return nil }
        let units = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)(?![a-z])"#)
        let span = String(text[whole])
        var total: TimeInterval = 0
        for match in units?.matches(in: span, range: NSRange(span.startIndex..., in: span)) ?? [] {
            guard let number = Range(match.range(at: 1), in: span).flatMap({ Double(span[$0]) }),
                let unit = Range(match.range(at: 2), in: span).map({ span[$0] })
            else { continue }
            switch unit.first {
            case "d": total += number * 86400
            case "h": total += number * 3600
            case "m": total += number * 60
            default: total += number
            }
        }
        return total > 0 ? total : nil
    }

    private static func sentence(
        _ kind: Kind, provider: String, agent: String, model: String?, resets: Date?, now: Date
    ) -> String {
        let after = resets.map { " It takes requests again in \(Self.span($0.timeIntervalSince(now)))." } ?? ""
        switch kind {
        case .balance: return "\(provider) has no balance or plan left for this model.\(after)"
        case .limit: return "\(provider) is limiting requests right now.\(after)"
        case .key: return "\(provider) has no working key on this machine. Add one, or pick another model."
        case .signIn: return "\(agent) is not signed in to \(provider) on this machine. Sign in there, or pick another model."
        case .model: return "\(agent) does not run \(model ?? "that model") here. Pick one of the models it lists."
        case .free: return "\(provider)'s free models have reached their usage limit.\(after)"
        }
    }

    /// "14 days", "3 hours", "12 minutes", "40 seconds": the largest whole unit.
    static func span(_ seconds: TimeInterval) -> String {
        let value = max(0, seconds)
        func unit(_ count: Int, _ word: String) -> String { "\(count) \(word)\(count == 1 ? "" : "s")" }
        if value >= 86400 { return unit(Int(value / 86400), "day") }
        if value >= 3600 { return unit(Int(value / 3600), "hour") }
        if value >= 60 { return unit(Int(value / 60), "minute") }
        return unit(Int(value.rounded(.up)), "second")
    }
}

/// The refusals this machine's agents heard lately, by agent and provider, so the catalog can say
/// which models will not answer before anyone picks them. A turn that answers through the same
/// provider clears its refusal.
actor ModelRefusals {
    private var heard: [String: ModelRefusal] = [:]

    /// The key for an agent's model: `opencode/opencode-go` for `opencode-go/glm-5.3`, the agent
    /// alone for a model with no provider part.
    static func key(agent: String, model: String?) -> String {
        guard let model, let slash = model.firstIndex(of: "/"), slash != model.startIndex else { return agent }
        return agent + "/" + model[..<slash]
    }

    /// Where a provider's free allowance is kept, apart from its balance, so neither hides the other.
    static func freeKey(agent: String, model: String?) -> String {
        key(agent: agent, model: model) + "~free"
    }

    /// `modelOnly` is a refusal that says nothing of the provider's other models.
    func record(_ refusal: ModelRefusal, agent: String, model: String?, modelOnly: Bool = false) {
        switch refusal.kind {
        case _ where modelOnly: heard[agent + "#" + (model ?? "")] = refusal
        case .model: heard[agent + "#" + (model ?? "")] = refusal
        case .free: heard[Self.freeKey(agent: agent, model: model)] = refusal
        default: heard[Self.key(agent: agent, model: model)] = refusal
        }
    }

    /// Whether the model costs nothing, so a provider's empty balance does not stop it and its
    /// answer says nothing about that balance: `opencode-go/subq-savant-1.4-free`.
    static func isFree(_ model: String) -> Bool {
        let lowered = model.lowercased()
        return lowered.hasSuffix("-free") || lowered.hasSuffix(":free")
    }

    func clear(agent: String, model: String?) {
        heard[agent + "#" + (model ?? "")] = nil
        let key = Self.key(agent: agent, model: model)
        guard let model, Self.isFree(model) else {
            heard[key] = nil
            return
        }
        heard[Self.freeKey(agent: agent, model: model)] = nil
        if heard[key]?.kind != .balance { heard[key] = nil }
    }

    /// The refusal standing for one model, if any.
    func refusal(agent: String, model: String, now: Date = Date()) -> ModelRefusal? {
        let keys = [agent + "#" + model, Self.key(agent: agent, model: model), Self.freeKey(agent: agent, model: model)]
        for key in keys {
            guard let found = heard[key] else { continue }
            guard found.stands(at: now) else {
                heard[key] = nil
                continue
            }
            if found.kind == .balance, Self.isFree(model) { continue }
            if found.kind == .free, !Self.isFree(model) { continue }
            return found
        }
        return nil
    }

    /// The catalog's rows, each wearing the refusal that stands for its model.
    func annotate(_ rows: [AgentModelRow], now: Date = Date()) -> [AgentModelRow] {
        rows.map { row in
            var row = row
            row.refusal = refusal(agent: row.provider, model: row.id, now: now)
            return row
        }
    }

    /// Whether a router says the limit is that of the one model's host behind it, as OpenRouter does
    /// for a shared pool that is full, while its other models go on answering.
    static func isUpstream(_ failure: String) -> Bool {
        failure.lowercased().contains("rate-limited upstream")
    }

    /// Hears how a turn with an agent ended: a refusal is kept, an answer clears the provider.
    func turnEnded(agent: String, agentName: String, model: String?, failure: String?, stopped: Bool) {
        guard !stopped else { return }
        guard let failure else {
            clear(agent: agent, model: model)
            return
        }
        guard let refusal = ModelRefusal.read(failure, model: model, agent: agentName) else { return }
        record(
            refusal, agent: agent, model: model,
            modelOnly: refusal.kind == .limit && Self.isUpstream(failure))
    }
}
