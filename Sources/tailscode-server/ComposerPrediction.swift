import AgentCore
import Foundation
import Hummingbird

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

struct ComposerPredictionAnswer: Encodable {
    let suggestion: String?

    private enum CodingKeys: String, CodingKey { case suggestion }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let suggestion {
            try container.encode(suggestion, forKey: .suggestion)
        } else {
            try container.encodeNil(forKey: .suggestion)
        }
    }
}

enum ComposerPredictionPrompt {
    static let maxTurns = 6
    static let maxChars = 6000
    static let userCap = 1200
    static let assistantCap = 500

    struct Turn: Sendable, Equatable {
        let user: String
        let assistant: String
    }

    static func text(of message: Message) -> String {
        message.parts.compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func lastAssistantText(in messages: [Message]) -> String {
        for message in messages.reversed() where message.role == .assistant {
            let value = text(of: message)
            if !value.isEmpty { return value }
        }
        return ""
    }

    static func turns(from messages: [Message]) -> [Turn]? {
        var raw: [Turn] = []
        var currentUser: String?
        var assistantParts: [String] = []

        func flush() {
            guard let user = currentUser,
                !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            let assistant = assistantParts.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !assistant.isEmpty else { return }
            raw.append(
                Turn(
                    user: clip(redact(user, cap: userCap), to: userCap),
                    assistant: clip(redact(assistant, cap: assistantCap), to: assistantCap)))
        }

        for message in messages {
            if message.notice != nil { continue }
            switch message.role {
            case .system:
                continue
            case .user:
                if message.notice != nil { continue }
                let value = text(of: message)
                if value.isEmpty { continue }
                flush()
                currentUser = value
                assistantParts = []
            case .assistant:
                let value = text(of: message)
                if !value.isEmpty, currentUser != nil { assistantParts.append(value) }
            }
        }

        guard
            let lastMeaningful = messages.last(where: { $0.role != .system }),
            lastMeaningful.role == .assistant,
            (lastMeaningful.error ?? "").isEmpty,
            !assistantParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        else { return nil }
        flush()
        guard !raw.isEmpty else { return nil }
        return Array(raw.suffix(maxTurns))
    }

    static func transcript(from turns: [Turn]) -> String? {
        guard !turns.isEmpty else { return nil }
        var kept = turns
        func rendered(_ turns: [Turn]) -> String {
            turns.map { "user: \($0.user)\n\nassistant: \($0.assistant)" }.joined(separator: "\n\n")
        }
        while kept.count > 1, rendered(kept).count > maxChars {
            kept.removeFirst()
        }
        let text = rendered(kept)
        return text.isEmpty || text.count > maxChars ? nil : text
    }

    static func clip(_ text: String, to cap: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > cap else { return trimmed }
        guard cap > 4 else { return String(trimmed.prefix(cap)) }
        let head = cap * 2 / 3
        let tail = max(1, cap - head - 3)
        return String(trimmed.prefix(head)) + " … " + String(trimmed.suffix(tail))
    }

    private static let secretWords = [
        "token", "key", "secret", "pass", "auth", "bearer", "credential", "cookie", "session",
    ]

    static func redact(_ raw: String, cap: Int) -> String {
        var text = String(raw.prefix(cap * 2))
        let patterns: [(String, String)] = [
            ("(?i)(://[^/\\s:@]+:)[^@\\s/]+(@)", "$1…$2"),
            ("(?i)(authorization:\\s*)(bearer\\s+|basic\\s+|token\\s+)?[^\\s'\"]+", "$1$2…"),
            (
                "(?i)(\\b[A-Za-z0-9_]*(?:\(secretWords.joined(separator: "|")))[A-Za-z0-9_]*=)(\"[^\"]*\"|'[^']*'|[^\\s]+)",
                "$1…"
            ),
            (
                "(?i)(--?[A-Za-z-]*(?:\(secretWords.joined(separator: "|")))[A-Za-z-]*[=\\s]+)(\"[^\"]*\"|'[^']*'|[^\\s-][^\\s]*)",
                "$1…"
            ),
            ("\\b[A-Za-z0-9+/_=-]{28,}\\b", "…"),
        ]
        for (pattern, template) in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            text = expression.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        return text
    }
}

actor ComposerPredictionDesk {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct Config: Sendable {
        var baseURL: String
        var model: String
        var apiKey: String?
        var timeout: TimeInterval
    }

    private struct CacheEntry {
        let suggestion: String?
        let expires: Date
    }

    private struct InFlight {
        let turn: String
        let task: Task<String?, Never>
    }

    static let liveTransport: Transport = { request in
        try await URLSession.shared.data(for: request)
    }

    private let config: Config
    private let transport: Transport
    private let clock: @Sendable () -> Date
    private var cache: [String: CacheEntry] = [:]
    private var inFlight: [String: InFlight] = [:]

    init(
        config: Config, transport: @escaping Transport = ComposerPredictionDesk.liveTransport,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.transport = transport
        self.clock = clock
    }

    nonisolated static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ComposerPredictionDesk {
        func value(_ key: String) -> String? {
            environment[key].flatMap { $0.isEmpty ? nil : $0 }
        }
        return ComposerPredictionDesk(
            config: Config(
                baseURL: value("BRIDGE_PREDICTION_BASE") ?? "http://127.0.0.1:8081/v1",
                model: value("BRIDGE_PREDICTION_MODEL") ?? "unrager-4b-gguf",
                apiKey: value("BRIDGE_PREDICTION_API_KEY"),
                timeout: TimeInterval(value("BRIDGE_PREDICTION_TIMEOUT") ?? "") ?? 8))
    }

    func ask(session: String, turn: String, transcript: String, assistant: String) async
        -> String?
    {
        let now = clock()
        let key = "\(session)|\(turn)|\(config.model)"
        if let held = cache[key], held.expires > now { return held.suggestion }
        if let running = inFlight[session] {
            if running.turn == turn { return await running.task.value }
            running.task.cancel()
        }
        let config = self.config
        let transport = self.transport
        let task = Task<String?, Never> {
            await ComposerPredictionDesk.performAsk(
                config: config, transport: transport, transcript: transcript,
                assistant: assistant)
        }
        inFlight[session] = InFlight(turn: turn, task: task)
        let result = await task.value
        if inFlight[session]?.turn == turn { inFlight[session] = nil }
        let ttl: TimeInterval = result == nil ? 10 : 60
        cache[key] = CacheEntry(suggestion: result, expires: clock().addingTimeInterval(ttl))
        if cache.count > 128 {
            cache = cache.filter { $0.value.expires > now }
        }
        return result
    }

    private nonisolated static func performAsk(
        config: Config, transport: Transport, transcript: String, assistant: String
    ) async -> String? {
        guard !Task.isCancelled, await isWarm(config: config, transport: transport) else {
            return nil
        }
        guard let url = URL(string: config.baseURL.trimmedTrailingSlash + "/chat/completions")
        else { return nil }
        let body: [String: Any] = [
            "model": config.model, "stream": false, "temperature": 0, "max_tokens": 64,
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": [
                ["role": "system", "content": ComposerPredictionRules.systemPrompt],
                [
                    "role": "user",
                    "content": transcript + "\n\nPredict the user's next message, or reply SKIP.",
                ],
            ],
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = config.timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = config.apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = payload
        guard let (data, response) = try? await transport(request),
            let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let choice = (object["choices"] as? [[String: Any]])?.first,
            let message = choice["message"] as? [String: Any],
            let content = message["content"] as? String
        else { return nil }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let reasoning = message["reasoning_content"] as? String, !reasoning.isEmpty
        {
            return nil
        }
        return ComposerPredictionRules.clean(content, assistant: assistant)
    }

    private nonisolated static func isWarm(config: Config, transport: Transport) async -> Bool {
        guard let url = URL(string: config.baseURL.trimmedTrailingSlash + "/models") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = min(config.timeout, 1.5)
        guard let (data, response) = try? await transport(request),
            let http = response as? HTTPURLResponse, http.statusCode == 200,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rows = object["data"] as? [[String: Any]],
            let row = rows.first(where: { ($0["id"] as? String) == config.model })
        else { return false }
        if let status = row["status"] as? [String: Any], let value = status["value"] as? String {
            return value == "loaded"
        }
        if (row["meta"] as? [String: Any])?["llamaswap"] != nil { return false }
        let ownedBy = (row["owned_by"] as? String)?.lowercased()
        let port = URL(string: config.baseURL)?.port
        if ownedBy == "library" || port == 11434 {
            let root = config.baseURL.trimmedTrailingSlash
                .replacingOccurrences(of: "/v1", with: "")
            guard let psURL = URL(string: root + "/api/ps") else { return false }
            var psRequest = URLRequest(url: psURL)
            psRequest.httpMethod = "GET"
            psRequest.timeoutInterval = min(config.timeout, 1.5)
            guard let (psData, psResponse) = try? await transport(psRequest),
                let psHTTP = psResponse as? HTTPURLResponse, psHTTP.statusCode == 200,
                let psObject = try? JSONSerialization.jsonObject(with: psData) as? [String: Any],
                let models = psObject["models"] as? [[String: Any]]
            else { return false }
            let wanted = config.model.contains(":") ? config.model : config.model + ":"
            return models.contains { model in
                guard let name = model["name"] as? String else { return false }
                return name == config.model || name == config.model + ":latest"
                    || name.hasPrefix(wanted)
            }
        }
        return true
    }
}

extension String {
    fileprivate var trimmedTrailingSlash: String {
        var value = trimmingCharacters(in: .whitespaces)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

enum ComposerPredictionSession {
    enum Reading {
        case unknown
        case open
        case settled([Message])
    }

    static func read(
        id: String, store: SessionStore, index: TranscriptIndex,
        conversations: AgentConversations?
    ) async -> Reading {
        if let stored = await store.get(id) {
            if await isOpen(stored, store: store, index: index) { return .open }
            return .settled(stored.messages)
        }
        if let discovered = await index.session(id) {
            if await index.hasOpenTurn(id) { return .open }
            return .settled(discovered.messages)
        }
        if let found = await conversations?.conversation(id) {
            return .settled(found.messages)
        }
        return .unknown
    }

    private static func isOpen(
        _ session: Session, store: SessionStore, index: TranscriptIndex
    ) async -> Bool {
        if await store.hasQueuedOrRunningTurn(session.id) { return true }
        if !(await store.heldPermissions(session.id)).isEmpty { return true }
        if !(await store.queueSnapshot(session.id).queue.isEmpty) { return true }
        if await store.liveTurnMessage(session.id) != nil { return true }
        if let claudeID = session.claudeSessionID {
            if await store.hasRunnerTurnInFlight(claudeSessionID: claudeID) { return true }
            if await !store.recentRunnerActivity(
                claudeSessionID: claudeID, within: TranscriptIndex.activityWindow),
                await index.hasOpenTurn(claudeID)
            {
                return true
            }
        }
        return false
    }
}

func registerComposerPredictionRoutes(
    _ router: Router<BridgeRequestContext>, store: SessionStore, index: TranscriptIndex,
    conversations: AgentConversations?, desk: ComposerPredictionDesk
) {
    router.post("sessions/:id/prediction") { _, context in
        let id = context.parameters.get("id") ?? ""
        let reading = await ComposerPredictionSession.read(
            id: id, store: store, index: index, conversations: conversations)
        switch reading {
        case .unknown:
            return jsonResponse(["error": "not found"], status: .notFound)
        case .open:
            return jsonResponse(ComposerPredictionAnswer(suggestion: nil))
        case .settled(let messages):
            guard let turns = ComposerPredictionPrompt.turns(from: messages),
                let transcript = ComposerPredictionPrompt.transcript(from: turns),
                let last = messages.last(where: { $0.role == .assistant })
            else {
                return jsonResponse(ComposerPredictionAnswer(suggestion: nil))
            }
            let assistant = ComposerPredictionPrompt.lastAssistantText(in: messages)
            let suggestion = await desk.ask(
                session: id, turn: last.id, transcript: transcript, assistant: assistant)
            return jsonResponse(ComposerPredictionAnswer(suggestion: suggestion))
        }
    }
}
