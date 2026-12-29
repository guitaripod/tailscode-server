import Foundation
import Testing

@testable import tailscode_server

private actor DownloadRecorder: LiveActivityTransport {
    struct Sent: Sendable {
        let body: Data
        let priority: String

        var aps: [String: Any] {
            ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["aps"] as? [String: Any] ?? [:]
        }
        var state: [String: Any] { aps["content-state"] as? [String: Any] ?? [:] }
        var items: [[String: Any]] { state["items"] as? [[String: Any]] ?? [] }
    }

    private var sent: [Sent] = []
    private let answer: (status: Int, reason: String?)

    init(answer: (status: Int, reason: String?) = (200, nil)) { self.answer = answer }

    func pushLiveActivity(
        body: Data, token: String, environment: String, priority: String
    ) async -> (status: Int, reason: String?) {
        sent.append(Sent(body: body, priority: priority))
        return answer
    }

    func all() -> [Sent] { sent }
}

@Suite("A sleeping phone's downloads are told how far they have come by the server that sends them")
struct DownloadCardsTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let total = 1_000_000_000

    private func registration(received: Int = 100_000_000, rate: Double = 10_000_000) -> DownloadCardRegistration {
        let state: [String: Any] = [
            "items": [
                ["id": "film", "name": "film.mp4", "received": received, "total": total, "rate": rate, "phase": "running", "at": 0],
                ["id": "other", "name": "notes.pdf", "received": 5, "total": 10, "rate": 1, "phase": "paused", "at": 0],
            ],
            "more": 2, "art": "1.jpg",
        ]
        return DownloadCardRegistration(
            token: "abcdef", environment: "development",
            files: [.init(id: "film", total: total, received: received)],
            state: try! JSONSerialization.data(withJSONObject: state))
    }

    /// Sends `rate` bytes a second in one range for `seconds`, with the card looked at every two.
    private func serve(
        _ served: ServedBytes, _ cards: DownloadCards, from first: Int, to last: Int, rate: Int, already: Int = 0
    ) async {
        for second in stride(from: first, through: last, by: 2) {
            let now = start.addingTimeInterval(TimeInterval(second))
            served.note("film", from: 0, sent: already + rate * (second - first), now: now)
            await cards.look(now: now)
        }
    }

    @Test("a steady download is pushed only to say it is still right")
    func steady() async {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(), now: start)
        await serve(served, cards, from: 0, to: 60, rate: 10_000_000)
        let sent = await recorder.all()
        #expect(sent.count == 1)
        #expect(sent.first?.priority == "5")
        let film = sent.first?.items.first
        #expect(film?["phase"] as? String == "running")
        #expect((film?["received"] as? Int).map { $0 > 500_000_000 && $0 < 600_000_000 } == true)
    }

    @Test("a push gives back the phone's own state with only this server's keys changed")
    func keepsTheRest() async throws {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(), now: start)
        await serve(served, cards, from: 0, to: 14, rate: 40_000_000)
        let push = try #require(await recorder.all().first)
        #expect(push.state["more"] as? Int == 2)
        #expect(push.state["art"] as? String == "1.jpg")
        #expect(push.items.count == 2)
        #expect(push.items[0]["name"] as? String == "film.mp4")
        #expect(push.items[1]["phase"] as? String == "paused")
        #expect(push.items[1]["received"] as? Int == 5)
        #expect(push.aps["event"] as? String == "update")
        #expect(push.aps["stale-date"] as? Int ?? 0 > push.aps["timestamp"] as? Int ?? 0)
    }

    @Test("a speed that changed is told, and never more often than the gap")
    func changedSpeed() async {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(rate: 1_000_000), now: start)
        await serve(served, cards, from: 0, to: 20, rate: 30_000_000)
        let sent = await recorder.all()
        #expect(!sent.isEmpty && sent.count <= 2)
    }

    @Test("bytes that stop are said to be waiting, once")
    func stalls() async {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(), now: start)
        await serve(served, cards, from: 0, to: 6, rate: 10_000_000)
        for second in stride(from: 8, through: 120, by: 2) {
            await cards.look(now: start.addingTimeInterval(TimeInterval(second)))
        }
        let waiting = await recorder.all().filter { $0.items.first?["phase"] as? String == "waiting" }
        #expect(waiting.count == 1)
        #expect(waiting.first?.items.first?["rate"] as? Double == 0)
    }

    @Test("the last byte is told at once, and the card is the phone's again")
    func finishes() async {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(received: 990_000_000), now: start)
        served.note("film", from: 0, sent: 10_000_000, now: start.addingTimeInterval(1))
        await cards.look(now: start.addingTimeInterval(2))
        let sent = await recorder.all()
        #expect(sent.count == 1)
        #expect(sent.first?.priority == "10")
        #expect(sent.first?.items.first?["phase"] as? String == "finishing")
        #expect(sent.first?.items.first?["received"] as? Int == total)
        #expect(await cards.count == 0)
    }

    @Test("a piece sent again moves nothing until it is past where it had got to")
    func retriedPiece() {
        let served = ServedBytes()
        served.note("film", from: 0, sent: 50)
        served.note("film", from: 100, sent: 100)
        #expect(served.reading("film")?.bytes == 150)
        served.note("film", from: 0, sent: 10)
        #expect(served.reading("film")?.bytes == 150)
        served.note("film", from: 0, sent: 60)
        #expect(served.reading("film")?.bytes == 160)
    }

    @Test("bytes sent before the card was handed over are not counted twice")
    func countsFromTheHandOver() async {
        let recorder = DownloadRecorder()
        let served = ServedBytes()
        served.note("film", from: 0, sent: 100_000_000, now: start)
        let cards = DownloadCards(transport: recorder, served: served)
        await cards.register(registration(), now: start)
        await serve(served, cards, from: 0, to: 60, rate: 10_000_000, already: 100_000_000)
        let received = await recorder.all().last?.items.first?["received"] as? Int ?? 0
        #expect(received > 500_000_000 && received < 710_000_000)
    }

    @Test("a dead token and a download nothing moves on are both let go")
    func letsGo() async {
        let dead = DownloadCards(transport: DownloadRecorder(answer: (410, "Unregistered")), served: ServedBytes())
        await dead.register(registration(), now: start)
        await dead.look(now: start.addingTimeInterval(20))
        #expect(await dead.count == 0)
        let still = DownloadCards(transport: DownloadRecorder(), served: ServedBytes())
        await still.register(registration(), now: start)
        await still.look(now: start.addingTimeInterval(DownloadCards.lapse + 1))
        #expect(await still.count == 0)
    }

    @Test("a server that cannot push follows nothing and says so")
    func cannotPush() async {
        let cards = DownloadCards(transport: nil, served: ServedBytes())
        await cards.register(registration(), now: start)
        #expect(await cards.count == 0)
        #expect(await cards.delivers == false)
    }

    @Test("the counts of old downloads are bounded")
    func boundedCounts() {
        let served = ServedBytes()
        for index in 0..<(ServedBytes.capacity + 20) {
            served.note("d\(index)", from: 0, sent: 1, now: start.addingTimeInterval(TimeInterval(index)))
        }
        #expect(served.count == ServedBytes.capacity)
        served.note("late", from: 0, sent: 1, now: start.addingTimeInterval(ServedBytes.lifetime * 2))
        #expect(served.count == 1)
    }

    @Test("a hand-over that names no card, no files or no items is refused")
    func refusesNonsense() throws {
        func body(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let files = [["id": "film", "total": 10, "received": 1] as [String: Any]]
        let state: [String: Any] = ["items": [["id": "film"]]]
        #expect(DownloadCardRegistration(body: try body(["token": "ab12", "files": files, "state": state])) != nil)
        #expect(DownloadCardRegistration(body: try body(["token": "not hex", "files": files, "state": state])) == nil)
        #expect(DownloadCardRegistration(body: try body(["token": "ab12", "files": [[String: Any]](), "state": state])) == nil)
        #expect(DownloadCardRegistration(body: try body(["token": "ab12", "files": files, "state": ["more": 1]])) == nil)
    }

    @Test("a file's version changes with its bytes and stays while they do")
    func versions() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("version-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data("one".utf8).write(to: URL(fileURLWithPath: path))
        let first = try #require(FileVersion.of(path))
        #expect(FileVersion.of(path) == first)
        try Data("two".utf8).write(to: URL(fileURLWithPath: path))
        #expect(FileVersion.of(path) != first)
        #expect(FileVersion.of(path + ".gone") == nil)
    }
}
