import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The OpenRouter prepaid balance, read with the key this machine's agents already spend
/// against. The person's apps never hold an OpenRouter key — a copy from the App Store may not
/// even carry one (App Review 3.1.1) — so the machine that bills OpenRouter is the machine that
/// reads the balance, and the route answers what the key's account is worth. A balance is not a
/// quota: it carries no cap and no reset, so its single gauge is the money itself (`usedUSD`
/// with no `limitUSD`, the shape the apps already render as a balance row) and an empty balance
/// reads as the wall it is. Nothing here estimates.
enum OpenRouterUsage {
    private static let cache = UsageSnapshotCache(name: "openrouter")
    private static let creditsURL = URL(string: "https://openrouter.ai/api/v1/credits")!
    private static let staleWindow: TimeInterval = 24 * 3600

    static func snapshot() async -> UsageSnapshot {
        guard let key = key() else {
            return unavailable("no OpenRouter account on this machine", code: "no_account")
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

    /// The key the agents on this machine spend against: opencode keeps the person's OpenRouter
    /// sign-in in its auth file, and a key set for this server's own environment is the fallback.
    static func key() -> String? {
        key(dataHome: dataHome(), environment: ProcessInfo.processInfo.environment)
    }

    /// The same lookup with its two sources in the open, so a test holds neither a process
    /// environment nor a home directory of its own.
    static func key(dataHome: URL, environment: [String: String]) -> String? {
        if let fromAuth = authKey(in: dataHome) { return fromAuth }
        if let env = environment["OPENROUTER_API_KEY"], !env.isEmpty { return env }
        return nil
    }

    private static func authKey(in home: URL) -> String? {
        let path = home.appendingPathComponent("opencode/auth.json")
        guard let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let block = json["openrouter"] as? [String: Any],
            let key = block["key"] as? String, !key.isEmpty
        else { return nil }
        return key
    }

    private static func fetchLive(key: String) async throws -> UsageSnapshot {
        let (data, status) = try await send(creditsURL, key: key)
        guard status == 200 else { throw failure(status: status, body: data) }
        return try parseCredits(data)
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

    /// The credits route's answer: what the key has ever been worth and what it has ever spent,
    /// whose difference is the balance left. OpenRouter states both in dollars.
    static func parseCredits(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let block = json["data"] as? [String: Any]
        else {
            throw Failure.message("openrouter.ai returned an unreadable credits answer")
        }
        guard let credits = number(block["total_credits"]), credits >= 0,
            let usage = number(block["total_usage"]), usage >= 0
        else {
            throw Failure.message("openrouter.ai reported no credit totals")
        }
        let remaining = max(0, credits - usage)
        let empty = remaining <= 0
        return UsageSnapshot(
            providerName: "OpenRouter",
            subtitle: "Prepaid balance",
            source: "openrouter.ai · live",
            live: true,
            gauges: [
                UsageGauge(
                    key: "balance",
                    label: "Balance",
                    fraction: empty ? 1 : 0,
                    resetsAt: nil,
                    trustedReset: false,
                    usedUSD: rounded(remaining))
            ],
            details: [
                UsageDetail(key: "Credits", value: money(credits)),
                UsageDetail(key: "Used", value: money(usage)),
            ])
    }

    /// The sentence a failed request carries, without the key and without a body a log or a card
    /// would have to truncate later.
    static func failure(status: Int, body: Data) -> Failure {
        if status == 401 {
            return Failure.coded(code: "key_expired", message: "the OpenRouter key was refused")
        }
        return Failure.coded(
            code: "server_error",
            message: serverMessage(body) ?? "openrouter.ai returned \(status)")
    }

    static func serverMessage(_ body: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let error = json["error"] as? [String: Any] {
                if let message = error["message"] as? String { return message }
                if let code = error["code"] as? String { return code }
            }
            for key in ["message", "code"] {
                if let value = json[key] as? String, !value.isEmpty { return value }
            }
        }
        let text = String(decoding: body.prefix(240), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
        return text
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String, let number = Double(string) { return number }
        return nil
    }

    private static func rounded(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    private static func money(_ value: Double) -> String {
        String(format: "$%.2f", rounded(value))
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
            providerName: "OpenRouter",
            subtitle: "Prepaid balance",
            source: "openrouter.ai",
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
