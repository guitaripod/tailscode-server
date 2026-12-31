import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The Ollama Cloud account's session and weekly windows, read with the key this machine's
/// agents already spend against. The person's apps never hold an Ollama key — a copy from the
/// App Store may not even carry one (App Review 3.1.1) — so the machine that bills Ollama Cloud is
/// the machine that reads the windows, and the route answers the account's own numbers. The
/// endpoint is undocumented (`ollama.com/api/usage`, the one the settings page renders): it works
/// today and community tools depend on it, but it can change without notice, so every failure
/// degrades to absence rather than error, and nothing here estimates.
enum OllamaCloudUsage {
    private static let cache = UsageSnapshotCache(name: "ollama-cloud")
    private static let usageURL = URL(string: "https://ollama.com/api/usage")!
    private static let staleWindow: TimeInterval = 24 * 3600

    static func snapshot() async -> UsageSnapshot {
        guard let key = key() else {
            return unavailable("no Ollama Cloud account on this machine", code: "no_account")
        }
        if let fresh = await cache.fresh(within: 60) { return fresh }
        do {
            let snapshot = try await fetchLive(key: key)
            await cache.store(snapshot)
            return snapshot
        } catch {
            let code = (error as? Failure)?.code
            if var stale = await cache.fresh(within: staleWindow), !stale.gauges.isEmpty {
                stale.live = false
                stale.source = stale.source.replacingOccurrences(of: " · live", with: " · cached")
                stale.error = "\(error)"
                stale.errorCode = code
                return stale
            }
            return unavailable("\(error)", code: code)
        }
    }

    /// The key the agents on this machine spend against: opencode keeps the person's Ollama Cloud
    /// sign-in in its auth file, and a key set for this server's own environment is the fallback.
    static func key() -> String? {
        key(dataHome: dataHome(), environment: ProcessInfo.processInfo.environment)
    }

    /// The same lookup with its two sources in the open, so a test holds neither a process
    /// environment nor a home directory of its own.
    static func key(dataHome: URL, environment: [String: String]) -> String? {
        if let fromAuth = authKey(in: dataHome) { return fromAuth }
        if let env = environment["OLLAMA_API_KEY"], !env.isEmpty { return env }
        return nil
    }

    private static func authKey(in home: URL) -> String? {
        let path = home.appendingPathComponent("opencode/auth.json")
        guard let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let block = json["ollama-cloud"] as? [String: Any],
            let key = block["key"] as? String, !key.isEmpty
        else { return nil }
        return key
    }

    private static func fetchLive(key: String) async throws -> UsageSnapshot {
        let (data, status) = try await send(usageURL, key: key)
        guard status == 200 else { throw failure(status: status, body: data) }
        return try parseUsage(data)
    }

    private static func send(_ url: URL, key: String) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.setValue(
            ServerIdentity.userAgent,
            forHTTPHeaderField: "user-agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw Failure.coded(code: "unreachable", message: "\(error.localizedDescription)")
        }
    }

    /// The account's two windows as fractions, and the plan's cost over its own reporting period.
    /// No reset time is stated or invented: the endpoint gives none, and the renderers show no
    /// countdown for it.
    static func parseUsage(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let limits = json["limits"] as? [String: Any],
            let session = bucket(limits["session"]), let weekly = bucket(limits["weekly"])
        else {
            throw Failure.message("ollama.com returned an unreadable usage answer")
        }
        var details: [UsageDetail] = []
        if let activity = json["activity"] as? [String: Any],
            let cost = activity["cost"] as? String, !cost.isEmpty
        {
            details.append(UsageDetail(key: "Plan cost", value: "$\(cost)"))
        }
        return UsageSnapshot(
            providerName: "Ollama Cloud",
            subtitle: "Cloud plan · session and weekly windows",
            source: "ollama.com/api/usage · live",
            live: true,
            gauges: [
                UsageGauge(
                    key: "session", label: "Session", fraction: session, resetsAt: nil,
                    trustedReset: false),
                UsageGauge(
                    key: "weekly", label: "Weekly", fraction: weekly, resetsAt: nil,
                    trustedReset: false),
            ],
            details: details)
    }

    private static func bucket(_ value: Any?) -> Double? {
        guard let block = value as? [String: Any], let usage = block["usage"] as? NSNumber
        else { return nil }
        return min(1, max(0, usage.doubleValue))
    }

    /// The sentence a failed request carries, without the key and without a body a log or a card
    /// would have to truncate later.
    static func failure(status: Int, body: Data) -> Failure {
        if status == 401 {
            return Failure.coded(code: "key_expired", message: "the Ollama key was refused")
        }
        return Failure.coded(
            code: "server_error", message: serverMessage(body) ?? "ollama.com returned \(status)")
    }

    static func serverMessage(_ body: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            for key in ["message", "code"] {
                if let value = json[key] as? String, !value.isEmpty { return value }
            }
        }
        let text = String(decoding: body.prefix(240), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
        return text
    }

    private static func dataHome() -> URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share")
    }

    private static func unavailable(_ reason: String, code: String? = nil) -> UsageSnapshot {
        UsageSnapshot(
            providerName: "Ollama Cloud",
            subtitle: "Cloud plan · session and weekly windows",
            source: "ollama.com/api/usage",
            live: false,
            gauges: [],
            details: [],
            error: reason,
            errorCode: code)
    }

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        case coded(code: String, message: String)

        var code: String? {
            switch self {
            case .message: return nil
            case .coded(let code, _): return code
            }
        }

        var description: String {
            switch self {
            case .message(let text): return text
            case .coded(_, let message): return message
            }
        }
    }
}
