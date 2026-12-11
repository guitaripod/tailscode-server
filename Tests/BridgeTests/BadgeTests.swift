import Foundation
import Testing

@testable import tailscode_server

private actor PushRecorder: DevicePushTransport {
    struct Sent: Sendable {
        var token: String
        var body: Data
        var type: String
        var priority: String
        var collapseID: String?

        var object: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var aps: [String: Any] { object["aps"] as? [String: Any] ?? [:] }
        var badge: Int? { aps["badge"] as? Int }
        var withdraw: [String]? { object["withdraw"] as? [String] }
    }

    nonisolated var bundleTopic: String { "com.example.app" }
    private var sent: [Sent] = []

    func send(
        body: Data, token: String, environment: String,
        topic: String, pushType: String, priority: String, collapseID: String?
    ) async -> (status: Int, reason: String?) {
        sent.append(Sent(token: token, body: body, type: pushType, priority: priority, collapseID: collapseID))
        return (200, nil)
    }

    func all() -> [Sent] { sent }
    func last(to token: String) -> Sent? { sent.last { $0.token == token } }
    func clear() { sent = [] }
}

@Suite("A push carries the icon's number, so a chat read at a desk leaves the phone's icon at once")
struct BadgeTests {
    private let t0 = Date(timeIntervalSince1970: 1_900_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    private func pusher(_ recorder: PushRecorder, url: URL? = nil) async -> DevicePusher {
        let pusher = DevicePusher(client: recorder, devicesURL: url)
        await pusher.register(token: "aa", environment: "production", rules: DeviceRules(finish: .settled))
        await pusher.register(token: "bb", environment: "production", rules: DeviceRules(finish: .settled))
        return pusher
    }

    private func finish(_ pusher: DevicePusher, _ sessionID: String) async {
        await pusher.pushTurnEnd(
            sessionID: sessionID, title: "Fix the queue", toolCount: 2, failed: false,
            duration: 300, occasion: .workSettled)
    }

    @Test("A read takes its chat off the count, and news after the read counts again")
    func ledger() {
        var ledger = BadgeLedger()
        #expect(ledger.count("aa") == nil, "a device that never said is left alone")
        let first = ledger.report(token: "aa", chats: [("x", at(0)), ("y", at(5))], now: at(10))
        #expect(first.isEmpty)
        #expect(ledger.count("aa") == 2)
        #expect(ledger.count("aa", adding: "x") == 2)
        #expect(ledger.count("aa", adding: "z") == 3)
        let early = ledger.read("aa", ["y"], now: at(1))
        #expect(!early, "a read from before the news does not count it down")
        let read = ledger.read("aa", ["x", "other"], now: at(20))
        #expect(read)
        #expect(ledger.count("aa") == 1)
        #expect(ledger.cleared("aa") == ["x"])
        let stillShown = ledger.report(token: "aa", chats: [("x", at(0)), ("y", at(5))], now: at(30))
        #expect(stillShown == ["x"], "a chat still shown for news from before the read is answered back")
        #expect(ledger.count("aa") == 1)
        #expect(ledger.cleared("aa") == ["x"], "kept until a report comes without it")
        let heard = ledger.report(token: "aa", chats: [("y", at(5))], now: at(40))
        #expect(heard.isEmpty)
        #expect(ledger.cleared("aa").isEmpty)
        let readAgain = ledger.read("aa", ["y"], now: at(50))
        #expect(readAgain)
        let newsAfter = ledger.report(token: "aa", chats: [("y", at(60))], now: at(61))
        #expect(newsAfter.isEmpty, "news after the read")
        #expect(ledger.count("aa") == 1)
    }

    @Test("Only the newest read chats are kept to name, and stale ones age out")
    func clearedIsBounded() {
        var ledger = BadgeLedger()
        let many = (0..<50).map { (id: "c\($0)", since: at(0)) }
        _ = ledger.report(token: "aa", chats: many, now: at(1))
        for (index, chat) in many.enumerated() {
            let read = ledger.read("aa", [chat.id], now: at(Double(10 + index)))
            #expect(read)
        }
        #expect(ledger.cleared("aa").count == BadgeLedger.clearedKept)
        #expect(ledger.cleared("aa").first == "c49")
        _ = ledger.report(token: "aa", chats: [("c49", at(0))], now: at(BadgeLedger.clearedMaxAge + 100))
        #expect(ledger.count("aa") == 1, "a read older than the age limit no longer answers a chat back")
    }

    @Test("An alert wears the count it makes; a read is a badge push only for a device that said")
    func pushes() async throws {
        let recorder = PushRecorder()
        let pusher = await pusher(recorder)
        #expect(await pusher.reportStanding(token: "aa", chats: [("other", Date())]) == [])
        await finish(pusher, "s1")
        let alert = try #require(await recorder.last(to: "aa"))
        #expect(alert.type == "alert")
        #expect(alert.badge == 2)
        #expect(alert.withdraw == nil)
        #expect((alert.aps["alert"] as? [String: Any])?["title"] as? String == "Fix the queue")
        #expect(await recorder.last(to: "bb")?.badge == nil, "a device that never said keeps its own count")

        await recorder.clear()
        await pusher.withdraw(["s1"])
        let read = try #require(await recorder.last(to: "aa"))
        #expect(read.type == "alert")
        #expect(read.priority == "10")
        #expect(read.collapseID == "badge")
        #expect(read.badge == 1)
        #expect(read.aps["content-available"] as? Int == 1)
        #expect(read.aps["alert"] == nil && read.aps["sound"] == nil, "nothing shows, nothing sounds")
        #expect(read.withdraw == ["s1"])
        let plain = try #require(await recorder.last(to: "bb"))
        #expect(plain.type == "background")
        #expect(plain.badge == nil)
        #expect(plain.withdraw == ["s1"])

        await recorder.clear()
        await pusher.withdraw(["s1"])
        #expect(await recorder.all().isEmpty, "a chat read twice is taken down once")

        await pusher.withdraw(["other"])
        let local = try #require(await recorder.last(to: "aa"))
        #expect(local.badge == 0, "a chat the device counted for its own notice comes off too")
        #expect(local.withdraw == ["other", "s1"])
        #expect(await recorder.all().count == 1, "the device the server never alerted hears nothing")
    }

    @Test("A read the device has not heard rides the next alert, until the device reports without it")
    func readRidesTheNextAlert() async throws {
        let recorder = PushRecorder()
        let pusher = await pusher(recorder)
        _ = await pusher.reportStanding(token: "aa", chats: [])
        await finish(pusher, "s1")
        await pusher.withdraw(["s1"])
        await finish(pusher, "s2")
        #expect(await recorder.last(to: "aa")?.withdraw == ["s1"])
        #expect(await recorder.last(to: "aa")?.badge == 1)
        let answer = await pusher.reportStanding(
            token: "aa", chats: [("s1", Date().addingTimeInterval(-60)), ("s2", Date())])
        #expect(answer == ["s1"], "the device still shows it: answered back")
        #expect(await pusher.badgeCount(for: "aa") == 1)
        #expect(await pusher.reportStanding(token: "aa", chats: [("s2", Date())]) == [])
        await finish(pusher, "s3")
        #expect(await recorder.last(to: "aa")?.withdraw == nil)
        #expect(await recorder.last(to: "aa")?.badge == 2)
        #expect(await pusher.reportStanding(token: "zz", chats: []) == nil, "an unknown device")
    }

    @Test("What the icon counts survives a restart, and leaves with its device")
    func persists() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("devices.json")
        let first = await pusher(PushRecorder(), url: url)
        _ = await first.reportStanding(token: "aa", chats: [("x", Date().addingTimeInterval(-5))])
        await finish(first, "s1")
        #expect(FileManager.default.fileExists(atPath: DevicePusher.badgesURL(url).path))

        let recorder = PushRecorder()
        let second = DevicePusher(client: recorder, devicesURL: url)
        #expect(await second.badgeCount(for: "aa") == 2)
        await second.withdraw(["s1"])
        #expect(await recorder.last(to: "aa")?.badge == 1, "a restart no longer forgets what was alerted")
        await second.unregister(token: "aa")
        #expect(await second.badgeCount(for: "aa") == nil)
        #expect(!FileManager.default.fileExists(atPath: DevicePusher.badgesURL(url).path))
    }
}
