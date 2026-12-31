import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The DeepSeek prepaid balance, read with the key this machine's agents already spend against.
/// The person's apps never hold a DeepSeek key — a copy from the App Store may not even carry one
/// (App Review 3.1.1) — so the machine that bills DeepSeek is the machine that reads the balance,
/// and the route answers what the key's account is worth. A balance is not a quota: it carries no
/// cap and no reset, so its single gauge is the money itself (`usedUSD` with no `limitUSD`, the
/// shape every client renders as a balance row) and an empty balance reads as the wall it is.
/// DeepSeek answers in the account's own currency, carried beside the money. Nothing here
/// estimates.
enum DeepSeekUsage {
    private static let cache = UsageSnapshotCache(name: "deepseek")
    private static let balanceURL = URL(string: "https://api.deepseek.com/user/balance")!
    private static let staleWindow: TimeInterval = 24 * 3600

    static func snapshot() async -> UsageSnapshot {
        guard let key = key() else {
            return unavailable("no DeepSeek account on this machine", code: "no_account")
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

    /// The key the agents on this machine spend against: opencode keeps the person's DeepSeek
    /// sign-in in its auth file, and a key set for this server's own environment is the fallback.
    static func key() -> String? {
        key(dataHome: dataHome(), environment: ProcessInfo.processInfo.environment)
    }

    /// The same lookup with its two sources in the open, so a test holds neither a process
    /// environment nor a home directory of its own.
    static func key(dataHome: URL, environment: [String: String]) -> String? {
        if let fromAuth = authKey(in: dataHome) { return fromAuth }
        if let env = environment["DEEPSEEK_API_KEY"], !env.isEmpty { return env }
        return nil
    }

    private static func authKey(in home: URL) -> String? {
        let path = home.appendingPathComponent("opencode/auth.json")
        guard let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let block = json["deepseek"] as? [String: Any],
            let key = block["key"] as? String, !key.isEmpty
        else { return nil }
        return key
    }

    private static func fetchLive(key: String) async throws -> UsageSnapshot {
        let (data, status) = try await send(balanceURL, key: key)
        guard status == 200 else { throw failure(status: status, body: data) }
        return try parseBalance(data)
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

    /// The balance route's answer: whether the account can still pay, and the money in it — the
    /// total left, split into what was topped up and what was granted. DeepSeek names the currency
    /// of every figure it sends.
    static func parseBalance(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let infos = json["balance_infos"] as? [[String: Any]], let info = infos.first
        else {
            throw Failure.message("api.deepseek.com returned an unreadable balance")
        }
        guard let total = money(info["total_balance"]) else {
            throw Failure.message("api.deepseek.com reported no balance")
        }
        let available = json["is_available"] as? Bool ?? true
        let currency = info["currency"] as? String
        var details: [UsageDetail] = []
        if let topped = money(info["topped_up_balance"]) {
            details.append(UsageDetail(key: "Topped up", value: amount(topped, currency)))
        }
        if let granted = money(info["granted_balance"]) {
            details.append(UsageDetail(key: "Granted", value: amount(granted, currency)))
        }
        return UsageSnapshot(
            providerName: "DeepSeek",
            subtitle: "Prepaid balance",
            source: "api.deepseek.com · live",
            live: true,
            gauges: [
                UsageGauge(
                    key: "balance",
                    label: "Balance",
                    fraction: available ? 0 : 1,
                    resetsAt: nil,
                    trustedReset: false,
                    usedUSD: rounded(total),
                    currency: currency)
            ],
            details: details)
    }

    /// The sentence a failed request carries, without the key and without a body a log or a card
    /// would have to truncate later.
    static func failure(status: Int, body: Data) -> Failure {
        if status == 401 {
            return Failure.coded(code: "key_expired", message: "the DeepSeek key was refused")
        }
        return Failure.coded(
            code: "server_error",
            message: serverMessage(body) ?? "api.deepseek.com returned \(status)")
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

    /// DeepSeek writes its balances as strings; an unreadable one is no balance at all.
    private static func money(_ value: Any?) -> Double? {
        guard let text = value as? String, let number = Double(text), number.isFinite else {
            return nil
        }
        return number
    }

    private static func rounded(_ value: Double) -> Double {
        let cents = (value * 100).rounded() / 100
        return cents == 0 ? 0 : cents
    }

    static func amount(_ value: Double, _ currency: String?) -> String {
        switch currency {
        case "USD": return String(format: "$%.2f", value)
        case "CNY": return String(format: "¥%.2f", value)
        case "EUR": return String(format: "€%.2f", value)
        case let code?: return "\(code) \(String(format: "%.2f", value))"
        case nil: return String(format: "$%.2f", value)
        }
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
            providerName: "DeepSeek",
            subtitle: "Prepaid balance",
            source: "api.deepseek.com",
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
