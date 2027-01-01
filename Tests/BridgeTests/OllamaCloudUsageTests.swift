import Foundation
import Testing

@testable import tailscode_server

@Suite struct OllamaCloudUsageTests {
    @Test func windowsMapToAccountWideGauges() throws {
        let snapshot = try OllamaCloudUsage.parseUsage(usageJSON(session: 0.2, weekly: 0.95, cost: "12.34"))

        #expect(snapshot.live)
        #expect(snapshot.providerName == "Ollama Cloud")
        #expect(snapshot.source.contains("ollama.com"))
        #expect(snapshot.error == nil)
        #expect(snapshot.gauges.count == 2)

        let session = snapshot.gauges[0]
        #expect(session.key == "session")
        #expect(session.fraction == 0.2)
        #expect(session.resetsAt == nil)
        #expect(session.usedUSD == nil)
        let weekly = snapshot.gauges[1]
        #expect(weekly.key == "weekly")
        #expect(weekly.fraction == 0.95)
        #expect(snapshot.details.contains { $0.key == "Plan cost" && $0.value == "$12.34" })
    }

    @Test func aMissingWindowIsAFailure() {
        #expect(throws: (any Error).self) {
            try OllamaCloudUsage.parseUsage(Data(#"{"limits":{}}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try OllamaCloudUsage.parseUsage(Data("<html>".utf8))
        }
    }

    @Test func anAbsentCostIsLeftOut() throws {
        let snapshot = try OllamaCloudUsage.parseUsage(
            Data(#"{"limits":{"session":{"usage":0.1},"weekly":{"usage":0.2}}}"#.utf8))

        #expect(snapshot.details.isEmpty)
    }

    @Test func aRefusedKeyIsReportedWithoutTheBody() {
        let body = Data(#"{"error":{"message":"unauthorized"}}"#.utf8)
        let failure = OllamaCloudUsage.account.provider.failure(status: 401, body: body)

        #expect(failure.code == "key_expired")
        #expect(!failure.description.contains("{\"error\""))
    }

    @Test func theKeyComesFromOpencodesAuthFile() throws {
        let home = try authHome(["ollama-cloud": ["type": "api", "key": "oll-key"]])
        defer { try? FileManager.default.removeItem(at: home) }

        #expect(OllamaCloudUsage.account.provider.key(dataHome: home, environment: [:]) == "oll-key")
    }

    @Test func theServersOwnEnvironmentIsTheFallback() throws {
        let home = try authHome([:])

        #expect(
            OllamaCloudUsage.account.provider.key(dataHome: home, environment: ["OLLAMA_API_KEY": "oll-env"])
                == "oll-env")
    }

    @Test func noOllamaAccountIsNoKey() throws {
        let home = try authHome([:])

        #expect(OllamaCloudUsage.account.provider.key(dataHome: home, environment: [:]) == nil)
    }

    private func usageJSON(session: Double, weekly: Double, cost: String) -> Data {
        Data(
            #"""
            {"activity":{"cost":"\#(cost)"},"limits":{
            "session":{"usage":\#(session)},"weekly":{"usage":\#(weekly)}}}
            """#.utf8)
    }

    private func authHome(_ auth: [String: Any]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollama-tests-\(UUID().uuidString)")
        if !auth.isEmpty {
            let opencode = dir.appendingPathComponent("opencode")
            try FileManager.default.createDirectory(at: opencode, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: auth)
                .write(to: opencode.appendingPathComponent("auth.json"))
        }
        return dir
    }
}
