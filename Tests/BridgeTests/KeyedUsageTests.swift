import Foundation
import Testing

@testable import tailscode_server

@Suite struct KeyedUsageTests {
    private actor Desk {
        private(set) var asked: [String] = []
        private var status = 200

        func answer(_ key: String) async throws -> (body: Data, status: Int) {
            asked.append(key)
            try await Task.sleep(for: .milliseconds(50))
            return (Data(#"{"error":{"message":"the pool is full"}}"#.utf8), status)
        }

        func refuse(with status: Int) { self.status = status }
    }

    private let desk = Desk()
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("keyed-usage-\(UUID().uuidString)")

    private func account() throws -> KeyedUsage {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return KeyedUsage(
            OpenRouterUsage.account.provider, cache: UsageSnapshotCache(name: "test", directory: folder),
            ask: { [desk] _, key in try await desk.answer(key) },
            read: { _ in
                UsageSnapshot(
                    providerName: "OpenRouter", subtitle: "", source: "openrouter.ai · live", live: true,
                    gauges: [PrepaidBalance.gauge(4, isEmpty: false)], details: [])
            })
    }

    @Test func appsThatAskAtOnceShareOneRequest() async throws {
        let account = try account()
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 { group.addTask { await account.snapshot(key: "a").live } }
            return await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
        }

        #expect(live == 5)
        #expect(await desk.asked == ["a"])
    }

    @Test func aProviderThatFailedIsLeftAloneUntilAnotherKeyComes() async throws {
        let account = try account()
        defer { try? FileManager.default.removeItem(at: folder) }
        await desk.refuse(with: 503)
        let first = await account.snapshot(key: "a")
        let second = await account.snapshot(key: "a")

        #expect(first.error == "the pool is full")
        #expect(second.error == first.error && second.errorCode == "server_error")
        #expect(await desk.asked == ["a"])

        await desk.refuse(with: 200)
        #expect(await account.snapshot(key: "b").live)
        #expect(await desk.asked == ["a", "b"])
    }

    @Test func aMachineWithoutAKeyAsksNobody() async throws {
        let none = try await account().snapshot(key: nil)
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(none.errorCode == "no_account")
        #expect(await desk.asked.isEmpty)
    }
}
