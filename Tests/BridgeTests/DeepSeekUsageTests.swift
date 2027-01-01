import Foundation
import Testing

@testable import tailscode_server

@Suite struct DeepSeekUsageTests {
    @Test func balanceMapsToAMoneyRow() throws {
        let snapshot = try DeepSeekUsage.parseBalance(balanceJSON(
            available: true, currency: "CNY", total: "110.5", topped: "100.00", granted: "10.50"))

        #expect(snapshot.live)
        #expect(snapshot.providerName == "DeepSeek")
        #expect(snapshot.subtitle == "Prepaid balance")
        #expect(snapshot.source.contains("api.deepseek.com"))
        #expect(snapshot.error == nil)
        #expect(snapshot.gauges.count == 1)

        let balance = snapshot.gauges[0]
        #expect(balance.key == "balance")
        #expect(balance.fraction == 0)
        #expect(balance.usedUSD == 110.5)
        #expect(balance.limitUSD == nil)
        #expect(balance.currency == "CNY")
        #expect(snapshot.details.contains { $0.key == "Topped up" && $0.value == "¥100.00" })
        #expect(snapshot.details.contains { $0.key == "Granted" && $0.value == "¥10.50" })
    }

    @Test func anUnavailableAccountReadsAsTheWall() throws {
        let snapshot = try DeepSeekUsage.parseBalance(balanceJSON(
            available: false, currency: "USD", total: "0", topped: "0", granted: "0"))

        #expect(snapshot.gauges[0].fraction == 1)
    }

    @Test func anEmptyPurseDoesNotHideTheOneWithMoneyInIt() throws {
        let body = Data(
            #"""
            {"is_available":true,"balance_infos":[
            {"currency":"CNY","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"},
            {"currency":"USD","total_balance":"12.50","granted_balance":"0.00","topped_up_balance":"12.50"},
            {"currency":"EUR","total_balance":"3.00"}]}
            """#.utf8)
        let snapshot = try DeepSeekUsage.parseBalance(body)

        #expect(snapshot.gauges[0].usedUSD == 12.5 && snapshot.gauges[0].currency == "USD")
        #expect(snapshot.details.map(\.value) == ["$12.50", "$0.00", "€3.00"])
    }

    @Test func aFailureSaysWhatDeepSeekSaidAndNotItsBody() {
        let body = Data(#"{"error":{"message":"Insufficient Balance","code":"invalid_request_error"}}"#.utf8)

        #expect(DeepSeekUsage.account.provider.failure(status: 402, body: body).description == "Insufficient Balance")
    }

    @Test func aMissingBalanceIsAFailure() {
        #expect(throws: (any Error).self) {
            try DeepSeekUsage.parseBalance(Data(#"{"is_available":true,"balance_infos":[]}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try DeepSeekUsage.parseBalance(Data(#"{"is_available":true}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try DeepSeekUsage.parseBalance(Data("<html>".utf8))
        }
    }

    @Test func aRefusedKeyIsReportedWithoutTheBody() {
        let body = Data(#"{"error":{"message":"Authentication Fails (no such user)"}}"#.utf8)
        let failure = DeepSeekUsage.account.provider.failure(status: 401, body: body)

        #expect(failure.code == "key_expired")
        #expect(!failure.description.contains("{\"error\""))
    }

    @Test func theKeyComesFromOpencodesAuthFile() throws {
        let home = try authHome(["deepseek": ["type": "api", "key": "sk-ds-test"]])
        defer { try? FileManager.default.removeItem(at: home) }

        #expect(DeepSeekUsage.account.provider.key(dataHome: home, environment: [:]) == "sk-ds-test")
    }

    @Test func theServersOwnEnvironmentIsTheFallback() throws {
        let home = try authHome([:])

        #expect(
            DeepSeekUsage.account.provider.key(dataHome: home, environment: ["DEEPSEEK_API_KEY": "sk-ds-env"])
                == "sk-ds-env")
    }

    @Test func noDeepSeekAccountIsNoKey() throws {
        let home = try authHome([:])

        #expect(DeepSeekUsage.account.provider.key(dataHome: home, environment: [:]) == nil)
    }

    private func balanceJSON(
        available: Bool, currency: String, total: String, topped: String, granted: String
    ) -> Data {
        Data(
            #"""
            {"is_available":\#(available),"balance_infos":[{"currency":"\#(currency)",
            "total_balance":"\#(total)","granted_balance":"\#(granted)",
            "topped_up_balance":"\#(topped)"}]}
            """#.utf8)
    }

    private func authHome(_ auth: [String: Any]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepseek-tests-\(UUID().uuidString)")
        if !auth.isEmpty {
            let opencode = dir.appendingPathComponent("opencode")
            try FileManager.default.createDirectory(at: opencode, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: auth)
                .write(to: opencode.appendingPathComponent("auth.json"))
        }
        return dir
    }
}
