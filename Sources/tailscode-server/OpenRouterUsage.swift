import Foundation

/// The OpenRouter prepaid balance.
enum OpenRouterUsage {
    static let account = KeyedUsage(
        KeyedUsage.Provider(
            name: "OpenRouter", subtitle: "Prepaid balance", source: "openrouter.ai",
            url: URL(string: "https://openrouter.ai/api/v1/credits")!,
            signIn: "openrouter", variable: "OPENROUTER_API_KEY", keyName: "OpenRouter"),
        cache: UsageSnapshotCache(name: "openrouter"), read: parseCredits)

    /// The credits route's answer: what the key has ever been worth and what it has ever spent,
    /// whose difference is the balance left. OpenRouter states both in dollars.
    static func parseCredits(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let block = json["data"] as? [String: Any]
        else {
            throw KeyedUsage.Failure(description: "openrouter.ai returned an unreadable credits answer")
        }
        guard let credits = number(block["total_credits"]), credits >= 0,
            let usage = number(block["total_usage"]), usage >= 0
        else {
            throw KeyedUsage.Failure(description: "openrouter.ai reported no credit totals")
        }
        let remaining = max(0, credits - usage)
        return UsageSnapshot(
            providerName: account.provider.name,
            subtitle: account.provider.subtitle,
            source: "openrouter.ai · live",
            live: true,
            gauges: [PrepaidBalance.gauge(remaining, isEmpty: remaining <= 0)],
            details: [
                UsageDetail(key: "Credits", value: PrepaidBalance.written(credits)),
                UsageDetail(key: "Used", value: PrepaidBalance.written(usage)),
            ])
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }
}
