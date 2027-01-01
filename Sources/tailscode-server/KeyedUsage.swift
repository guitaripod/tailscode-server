import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What an account is worth or has used, read with the key this machine's agents already spend against.
/// The person's apps never hold such a key — a copy from the App Store may not even carry one (App
/// Review 3.1.1) — so the machine that bills the provider is the machine that reads it. A provider is
/// one address and how its answer reads; the key, the cache and what happens when nobody answers are
/// the same for all of them. Nothing here estimates.
actor KeyedUsage {
    struct Provider: Sendable {
        var name: String
        var subtitle: String
        var source: String
        var url: URL
        /// The block of opencode's sign-in file that holds the key.
        var signIn: String
        /// The variable of this server's own environment that may hold it instead.
        var variable: String
        /// What the key is called in the sentence that says it was refused.
        var keyName: String

        func key(dataHome: URL, environment: [String: String]) -> String? {
            if let signedIn = OpencodeAuth.key(for: signIn, in: dataHome) { return signedIn }
            if let own = environment[variable], !own.isEmpty { return own }
            return nil
        }

        /// The sentence a failed request carries, without the key and without a body a log or a card
        /// would have to truncate later.
        func failure(status: Int, body: Data) -> Failure {
            if status == 401 {
                return Failure(code: "key_expired", description: "the \(keyName) key was refused")
            }
            return Failure(
                code: "server_error",
                description: Self.message(in: body) ?? "\(url.host() ?? name) returned \(status)")
        }

        private static func message(in body: Data) -> String? {
            if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                for block in [json["error"] as? [String: Any], json].compactMap({ $0 }) {
                    for key in ["message", "code"] {
                        if let value = block[key] as? String, !value.isEmpty { return value }
                    }
                }
                return json["error"] as? String
            }
            let text = String(decoding: body.prefix(240), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("<") else { return nil }
            return text
        }
    }

    struct Failure: Error, CustomStringConvertible {
        var code: String?
        var description: String
    }

    typealias Answer = @Sendable (_ url: URL, _ key: String) async throws -> (body: Data, status: Int)

    private static let freshFor: TimeInterval = 60
    private static let staleFor: TimeInterval = 24 * 3600
    /// How long a provider that failed is left alone. Every open app asks, and one that does not
    /// answer holds each of them for as long as a request may take.
    private static let restsFor: TimeInterval = 60

    nonisolated let provider: Provider
    private let cache: UsageSnapshotCache
    private let read: @Sendable (Data) throws -> UsageSnapshot
    private let ask: Answer
    private var reading: (key: String, task: Task<UsageSnapshot, Never>)?
    private var failed: (key: String, failure: Failure, at: Date)?

    init(
        _ provider: Provider, cache: UsageSnapshotCache, ask: @escaping Answer = KeyedUsage.request,
        read: @escaping @Sendable (Data) throws -> UsageSnapshot
    ) {
        self.provider = provider
        self.cache = cache
        self.ask = ask
        self.read = read
    }

    func snapshot() async -> UsageSnapshot {
        await snapshot(
            key: provider.key(
                dataHome: OpencodeAuth.dataHome(), environment: ProcessInfo.processInfo.environment))
    }

    /// The reading for the account behind `key`. Apps that ask at the same moment share one request.
    func snapshot(key: String?) async -> UsageSnapshot {
        guard let key else {
            return unavailable(
                Failure(code: "no_account", description: "no \(provider.name) account on this machine"))
        }
        if let fresh = await cache.fresh(within: Self.freshFor) { return fresh }
        if let failed, failed.key == key, Date().timeIntervalSince(failed.at) < Self.restsFor {
            return await lastReading(after: failed.failure)
        }
        if let reading, reading.key == key { return await reading.task.value }
        let task = Task { await self.fetch(key) }
        reading = (key, task)
        let snapshot = await task.value
        if reading?.task == task { reading = nil }
        return snapshot
    }

    private func fetch(_ key: String) async -> UsageSnapshot {
        do {
            let (body, status) = try await ask(provider.url, key)
            guard status == 200 else { throw provider.failure(status: status, body: body) }
            let snapshot = try read(body)
            await cache.store(snapshot)
            failed = nil
            return snapshot
        } catch {
            let failure = error as? Failure ?? Failure(code: "unreachable", description: error.localizedDescription)
            failed = (key, failure, Date())
            return await lastReading(after: failure)
        }
    }

    private func lastReading(after failure: Failure) async -> UsageSnapshot {
        guard var stale = await cache.fresh(within: Self.staleFor), !stale.gauges.isEmpty else {
            return unavailable(failure)
        }
        stale.live = false
        stale.source = stale.source.replacingOccurrences(of: " · live", with: " · cached")
        stale.error = failure.description
        stale.errorCode = failure.code
        return stale
    }

    private func unavailable(_ failure: Failure) -> UsageSnapshot {
        UsageSnapshot(
            providerName: provider.name, subtitle: provider.subtitle, source: provider.source, live: false,
            gauges: [], details: [], error: failure.description, errorCode: failure.code)
    }

    private static func request(_ url: URL, key: String) async throws -> (body: Data, status: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.setValue(ServerIdentity.userAgent, forHTTPHeaderField: "user-agent")
        let (body, response) = try await URLSession.shared.data(for: request)
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// A prepaid balance as the apps draw one. It is not a quota: it has no cap and no reset, so its single
/// gauge is the money itself (`usedUSD` with no `limitUSD`), and an empty balance reads as the wall it is.
enum PrepaidBalance {
    static func gauge(_ money: Double, isEmpty: Bool, currency: String? = nil) -> UsageGauge {
        UsageGauge(
            key: "balance", label: "Balance", fraction: isEmpty ? 1 : 0, resetsAt: nil, trustedReset: false,
            usedUSD: cents(money), currency: currency)
    }

    static func written(_ money: Double, _ currency: String? = nil) -> String {
        let figure = String(format: "%.2f", cents(money))
        switch currency {
        case "USD", nil: return "$\(figure)"
        case "CNY": return "¥\(figure)"
        case "EUR": return "€\(figure)"
        case let code?: return "\(code) \(figure)"
        }
    }

    /// Whole cents, and never a zero below zero.
    private static func cents(_ money: Double) -> Double {
        let cents = (money * 100).rounded() / 100
        return cents == 0 ? 0 : cents
    }
}
