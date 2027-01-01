import Foundation
import Testing

@testable import tailscode_server

@Suite struct OpenRouterUsageTests {
    @Test func creditsMapToABalanceRow() throws {
        let snapshot = try OpenRouterUsage.parseCredits(creditsJSON(credits: 10, usage: 3.0123))

        #expect(snapshot.live)
        #expect(snapshot.providerName == "OpenRouter")
        #expect(snapshot.subtitle == "Prepaid balance")
        #expect(snapshot.source.contains("openrouter.ai"))
        #expect(snapshot.error == nil)
        #expect(snapshot.gauges.count == 1)

        let balance = snapshot.gauges[0]
        #expect(balance.key == "balance")
        #expect(balance.label == "Balance")
        #expect(balance.fraction == 0)
        #expect(balance.usedUSD == 6.99)
        #expect(balance.limitUSD == nil)
        #expect(balance.resetsAt == nil)
        #expect(snapshot.details.contains { $0.key == "Credits" && $0.value == "$10.00" })
        #expect(snapshot.details.contains { $0.key == "Used" && $0.value == "$3.01" })
    }

    @Test func anEmptyBalanceReadsAsTheWall() throws {
        let snapshot = try OpenRouterUsage.parseCredits(creditsJSON(credits: 5, usage: 5))

        #expect(snapshot.gauges[0].fraction == 1)
        #expect(snapshot.gauges[0].usedUSD == 0)
    }

    @Test func negativeTotalsAreRefused() {
        #expect(throws: (any Error).self) {
            try OpenRouterUsage.parseCredits(creditsJSON(credits: -1, usage: 0))
        }
        #expect(throws: (any Error).self) {
            try OpenRouterUsage.parseCredits(creditsJSON(credits: 10, usage: -1))
        }
    }

    @Test func anUnreadableAnswerIsAFailure() {
        #expect(throws: (any Error).self) {
            try OpenRouterUsage.parseCredits(Data("<html>".utf8))
        }
        #expect(throws: (any Error).self) {
            try OpenRouterUsage.parseCredits(Data(#"{"data":{}}"#.utf8))
        }
    }

    @Test func aRefusedKeyIsReportedWithoutTheBody() {
        let body = Data(
            #"""
            {"error":{"message":"No auth credentials found","code":401}}
            """#.utf8)
        let failure = OpenRouterUsage.account.provider.failure(status: 401, body: body)

        #expect(failure.code == "key_expired")
        #expect(!failure.description.contains("sk-"))
        #expect(!failure.description.contains("{\"error\""))
    }

    @Test func theKeyComesFromOpencodesAuthFile() throws {
        let home = try authHome(["openrouter": ["type": "api", "key": "sk-or-test"]])
        defer { try? FileManager.default.removeItem(at: home) }

        #expect(OpenRouterUsage.account.provider.key(dataHome: home, environment: [:]) == "sk-or-test")
    }

    @Test func theServersOwnEnvironmentIsTheFallback() throws {
        let home = try authHome([:])

        #expect(
            OpenRouterUsage.account.provider.key(dataHome: home, environment: ["OPENROUTER_API_KEY": "sk-or-env"])
                == "sk-or-env")
    }

    @Test func noOpenRouterAccountIsNoKey() throws {
        let home = try authHome([:])

        #expect(OpenRouterUsage.account.provider.key(dataHome: home, environment: [:]) == nil)
    }

    private func creditsJSON(credits: Double, usage: Double) -> Data {
        Data(
            #"""
            {"data":{"total_credits":\#(credits),"total_usage":\#(usage)}}
            """#.utf8)
    }

    private func authHome(_ auth: [String: Any]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openrouter-tests-\(UUID().uuidString)")
        if !auth.isEmpty {
            let opencode = dir.appendingPathComponent("opencode")
            try FileManager.default.createDirectory(at: opencode, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: auth)
                .write(to: opencode.appendingPathComponent("auth.json"))
        }
        return dir
    }
}
