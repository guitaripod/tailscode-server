import Foundation

/// The DeepSeek prepaid balance, in the account's own currency.
enum DeepSeekUsage {
    static let account = KeyedUsage(
        KeyedUsage.Provider(
            name: "DeepSeek", subtitle: "Prepaid balance", source: "api.deepseek.com",
            url: URL(string: "https://api.deepseek.com/user/balance")!,
            signIn: "deepseek", variable: "DEEPSEEK_API_KEY", keyName: "DeepSeek"),
        cache: UsageSnapshotCache(name: "deepseek"), read: parseBalance)

    private struct Purse {
        var currency: String?
        var total: Double
        var toppedUp: Double?
        var granted: Double?

        init?(_ info: [String: Any]) {
            guard let total = DeepSeekUsage.money(info["total_balance"]) else { return nil }
            self.total = total
            currency = info["currency"] as? String
            toppedUp = DeepSeekUsage.money(info["topped_up_balance"])
            granted = DeepSeekUsage.money(info["granted_balance"])
        }
    }

    /// The balance route's answer: whether the account can still pay, and the money in it — the
    /// total left, split into what was topped up and what was granted. An account may hold a purse
    /// for each currency it ever paid in: the first with money in it is the balance, and any other
    /// that is not empty is named beside it.
    static func parseBalance(_ data: Data) throws -> UsageSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let infos = json["balance_infos"] as? [[String: Any]], !infos.isEmpty
        else {
            throw KeyedUsage.Failure(description: "api.deepseek.com returned an unreadable balance")
        }
        let purses = infos.compactMap(Purse.init)
        guard let at = purses.firstIndex(where: { $0.total > 0 }) ?? purses.indices.first else {
            throw KeyedUsage.Failure(description: "api.deepseek.com reported no balance")
        }
        let purse = purses[at]
        var details: [UsageDetail] = []
        if let toppedUp = purse.toppedUp {
            details.append(UsageDetail(key: "Topped up", value: PrepaidBalance.written(toppedUp, purse.currency)))
        }
        if let granted = purse.granted {
            details.append(UsageDetail(key: "Granted", value: PrepaidBalance.written(granted, purse.currency)))
        }
        for (index, other) in purses.enumerated() where index != at && other.total > 0 {
            details.append(
                UsageDetail(
                    key: other.currency ?? "Balance", value: PrepaidBalance.written(other.total, other.currency)))
        }
        let canPay = json["is_available"] as? Bool ?? true
        return UsageSnapshot(
            providerName: account.provider.name,
            subtitle: account.provider.subtitle,
            source: "api.deepseek.com · live",
            live: true,
            gauges: [PrepaidBalance.gauge(purse.total, isEmpty: !canPay, currency: purse.currency)],
            details: details)
    }

    /// DeepSeek writes its balances as strings; an unreadable one is no balance at all.
    private static func money(_ value: Any?) -> Double? {
        guard let text = value as? String, let number = Double(text), number.isFinite else {
            return nil
        }
        return number
    }
}
