import Foundation

/// The Ollama Cloud account's session and weekly windows. The endpoint is undocumented, the one the
/// settings page renders: it works today and community tools depend on it, but it can change without
/// notice, so every failure degrades to absence rather than error.
enum OllamaCloudUsage {
    static let account = KeyedUsage(
        KeyedUsage.Provider(
            name: "Ollama Cloud", subtitle: "Cloud plan · session and weekly windows",
            source: "ollama.com/api/usage", url: URL(string: "https://ollama.com/api/usage")!,
            signIn: "ollama-cloud", variable: "OLLAMA_API_KEY", keyName: "Ollama"),
        cache: UsageSnapshotCache(name: "ollama-cloud"), read: parseUsage)

    /// The account's two windows as fractions, and the plan's cost over its own reporting period.
    /// No reset time is stated or invented: the endpoint gives none, and the renderers show no
    /// countdown for it.
    static func parseUsage(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let limits = json["limits"] as? [String: Any],
            let session = bucket(limits["session"]), let weekly = bucket(limits["weekly"])
        else {
            throw KeyedUsage.Failure(description: "ollama.com returned an unreadable usage answer")
        }
        var details: [UsageDetail] = []
        if let activity = json["activity"] as? [String: Any],
            let cost = activity["cost"] as? String, !cost.isEmpty
        {
            details.append(UsageDetail(key: "Plan cost", value: "$\(cost)"))
        }
        return UsageSnapshot(
            providerName: account.provider.name,
            subtitle: account.provider.subtitle,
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
}
