import Foundation
import Testing

@testable import tailscode_server

private actor CadenceRecorder: LiveActivityTransport {
    struct Sent: Sendable {
        let body: Data
        let token: String
        let priority: String
        var at = Date()

        var aps: [String: Any] {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            return object?["aps"] as? [String: Any] ?? [:]
        }
        var state: [String: Any] { aps["content-state"] as? [String: Any] ?? [:] }
        var detail: String? { state["detail"] as? String }
    }

    private var sent: [Sent] = []

    func pushLiveActivity(
        body: Data, token: String, environment: String, priority: String
    ) async -> (status: Int, reason: String?) {
        sent.append(Sent(body: body, token: token, priority: priority))
        return (200, nil)
    }

    func all() -> [Sent] { sent }
    func to(_ token: String) -> [Sent] { sent.filter { $0.token == token } }
}

/// What a busy turn tells the pusher: a tool starting, the agent writing, the tool finishing,
/// over and over, every second of it.
private enum BusyTurn {
    static func events(at second: Int) -> BridgeEvent {
        let id = "t\(second / 3)"
        let names = ["Read", "Bash", "Edit", "Grep"]
        switch second % 3 {
        case 0:
            return .toolUpserted(
                messageID: "m", ToolCall(id: id, name: names[(second / 3) % 4], input: "", status: .running))
        case 1:
            return .partTextDelta(messageID: "m", delta: "words")
        default:
            return .toolUpserted(
                messageID: "m", ToolCall(id: id, name: names[(second / 3) % 4], input: "", status: .completed))
        }
    }
}

@Suite("A Live Activity is pushed when it is news, and its work moving on at most twice a minute")
struct LiveActivityCadenceTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func card(_ token: String = "card", device: String = "phone", board: Bool = false)
        -> LiveActivityRegistration
    {
        var registration = LiveActivityRegistration(
            token: token, environment: "production", startedAt: start, title: "Fix the queue",
            deviceID: device)
        registration.board = board
        return registration
    }

    @Test("A turn changing tool every second for ten minutes is pushed at most once every 30 seconds")
    func busyCard() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600)
        await pusher.register(card(), sessionID: "s", turnOpen: true)
        for second in 0..<600 {
            let now = start.addingTimeInterval(Double(second))
            await pusher.noteEvent(BusyTurn.events(at: second), sessionID: "s", now: now)
            await pusher.flushProgress(now: now)
        }
        await pusher.settled()
        let pushes = await recorder.all()
        #expect(pushes.count <= 600 / Int(LiveActivityPusher.progressGap) + 1)
        #expect(pushes.count >= 600 / Int(LiveActivityPusher.progressGap) - 1)
        #expect(pushes.allSatisfy { $0.priority == "5" })
    }

    @Test("Six busy chats on one board push it at most once every 30 seconds")
    func busyBoard() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600, boardGather: 0)
        let chats = (0..<6).map { "s\($0)" }
        for chat in chats {
            await pusher.register(card("board", board: true), sessionID: chat, turnOpen: true)
        }
        for second in 0..<600 {
            let now = start.addingTimeInterval(Double(second))
            for (index, chat) in chats.enumerated() {
                await pusher.noteEvent(BusyTurn.events(at: second + index), sessionID: chat, now: now)
            }
            await pusher.flushProgress(now: now)
            await pusher.flushBoards(now: now)
        }
        await pusher.settled()
        let pushes = await recorder.to("board")
        #expect(pushes.count <= 600 / Int(LiveActivityPusher.progressGap) + 1)
        #expect(pushes.count >= 600 / Int(LiveActivityPusher.progressGap) - 1)
    }

    @Test("A question mid-burst is pushed at once, and so is its answer")
    func questionCannotWait() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600)
        await pusher.register(card(), sessionID: "s", turnOpen: true)
        await pusher.noteEvent(BusyTurn.events(at: 0), sessionID: "s", now: start)
        await pusher.noteEvent(
            .toolUpserted(messageID: "m", ToolCall(id: "q", name: "AskUserQuestion", input: "", status: .running)),
            sessionID: "s", now: start.addingTimeInterval(2))
        await pusher.noteEvent(
            .toolUpserted(messageID: "m", ToolCall(id: "q", name: "AskUserQuestion", input: "", status: .completed)),
            sessionID: "s", now: start.addingTimeInterval(4))
        await pusher.settled()
        let pushes = await recorder.all()
        #expect(pushes.map(\.detail) == ["tool", "question", "tool"])
        #expect(pushes.map(\.priority) == ["5", "10", "10"])
    }

    @Test("The last of a burst is pushed once the gap has passed, and nothing is pushed before")
    func lastWordSaid() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600)
        await pusher.register(card(), sessionID: "s", turnOpen: true)
        for second in 0..<5 {
            await pusher.noteEvent(
                BusyTurn.events(at: second), sessionID: "s", now: start.addingTimeInterval(Double(second)))
        }
        await pusher.flushProgress(now: start.addingTimeInterval(29))
        await pusher.settled()
        #expect(await recorder.all().count == 1)
        await pusher.flushProgress(now: start.addingTimeInterval(30))
        await pusher.flushProgress(now: start.addingTimeInterval(31))
        await pusher.settled()
        let pushes = await recorder.all()
        #expect(pushes.count == 2)
        #expect(pushes.last?.detail == "writing")
        #expect(pushes.last?.state["toolCount"] as? Int == 2)
    }

    @Test("A turn ending mid-gap settles at once and leaves nothing held behind it")
    func endingClearsHeld() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600)
        await pusher.register(card(), sessionID: "s", turnOpen: true)
        await pusher.noteEvent(BusyTurn.events(at: 0), sessionID: "s", now: start)
        await pusher.noteEvent(BusyTurn.events(at: 1), sessionID: "s", now: start.addingTimeInterval(1))
        await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .finished, now: start.addingTimeInterval(2))
        await pusher.flushProgress(now: start.addingTimeInterval(60))
        await pusher.settled()
        #expect(await recorder.all().map(\.detail) == ["tool", "finished"])
    }

    @Test("Held work leaves by its own clock, for a card and for a board, never inside the gap")
    func clockRuns() async throws {
        let recorder = CadenceRecorder()
        let gap: TimeInterval = 1
        let pusher = LiveActivityPusher(
            transport: recorder, startDelay: 3600, boardGather: 0, progressGap: gap)
        let registered = Date()
        await pusher.register(card(), sessionID: "c", turnOpen: true)
        await pusher.register(card("board", board: true), sessionID: "b1", turnOpen: true)
        await pusher.register(card("board", board: true), sessionID: "b2", turnOpen: true)
        for chat in ["c", "b1"] {
            await pusher.noteEvent(BusyTurn.events(at: 0), sessionID: chat, now: Date())
            await pusher.noteEvent(BusyTurn.events(at: 1), sessionID: chat, now: Date())
        }
        try await eventually {
            let card = await recorder.to("card").count
            let board = await recorder.to("board").count
            return card == 1 && board == 1
        }
        let card = try #require(await recorder.to("card").first)
        #expect(card.detail == "writing")
        #expect(card.at.timeIntervalSince(registered) >= gap, "a card its app drew a moment ago waits out the gap")
        await pusher.noteEvent(BusyTurn.events(at: 0), sessionID: "b2", now: Date())
        try await eventually { await recorder.to("board").count == 2 }
        let board = await recorder.to("board")
        #expect(board[1].at.timeIntervalSince(board[0].at) >= gap * 0.95, "the board waits out its own gap")
        await pusher.settled()
    }

    private func eventually(_ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while await !condition() {
            guard Date() < deadline else {
                Issue.record("the held push never left")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func inFront(_ registration: LiveActivityRegistration, _ front: Bool = true) -> LiveActivityRegistration {
        var registration = registration
        registration.inFront = front ? true : nil
        return registration
    }

    @Test("A board whose app is in front hears of work moving on every five minutes, and every half minute once it leaves")
    func boardInFront() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600, boardGather: 0)
        let chats = ["a", "b"]
        for chat in chats {
            await pusher.register(inFront(card("board", board: true)), sessionID: chat, turnOpen: true)
        }
        func run(_ seconds: Range<Int>) async {
            for second in seconds {
                let now = start.addingTimeInterval(Double(second))
                for (index, chat) in chats.enumerated() {
                    await pusher.noteEvent(BusyTurn.events(at: second + index), sessionID: chat, now: now)
                }
                await pusher.flushProgress(now: now)
                await pusher.flushBoards(now: now)
            }
            await pusher.settled()
        }
        await run(0..<600)
        let seen = await recorder.to("board").count
        #expect(seen <= 600 / Int(LiveActivityPusher.frontGap) + 1)
        await pusher.register(inFront(card("board", board: true), false), sessionID: "a", turnOpen: true)
        await run(600..<900)
        let after = await recorder.to("board").count - seen
        #expect(after >= 300 / Int(LiveActivityPusher.progressGap) - 1)
        #expect(after <= 300 / Int(LiveActivityPusher.progressGap) + 1)
    }

    @Test("A card whose app is in front still hears a question at once, and another device's card is pushed as ever")
    func cardInFront() async {
        let recorder = CadenceRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600)
        await pusher.register(inFront(card("held", device: "phone")), sessionID: "s", turnOpen: true)
        await pusher.register(card("tablet", device: "tablet"), sessionID: "s", turnOpen: true)
        for second in 0..<300 {
            let now = start.addingTimeInterval(Double(second))
            await pusher.noteEvent(BusyTurn.events(at: second), sessionID: "s", now: now)
            await pusher.flushProgress(now: now)
        }
        await pusher.settled()
        #expect(await recorder.to("held").count == 1)
        #expect(await recorder.to("tablet").count >= 9)
        await pusher.noteEvent(
            .toolUpserted(messageID: "m", ToolCall(id: "q", name: "AskUserQuestion", input: "", status: .running)),
            sessionID: "s", now: start.addingTimeInterval(301))
        await pusher.settled()
        #expect(await recorder.to("held").map(\.priority).last == "10")
    }

    @Test("A board is redrawn by itself when a moving row falls quiet, never for a row already quiet")
    func boardStale() {
        func row(_ id: String, moved: TimeInterval?, ended: Bool = false) -> LiveActivityCard {
            var brief = CardBrief()
            brief.stamps = moved.map { [start.addingTimeInterval($0)] } ?? []
            return LiveActivityCard(
                sessionID: id, registrations: [], title: id, startedAt: start,
                detail: ended ? CardDetail.finished.rawValue : CardDetail.thinking.rawValue, tool: nil, toolCount: 0,
                background: 0, failed: false, stopped: false, turnOpen: !ended, endedAt: ended ? start : nil,
                lastPushAt: start, lastEventAt: start, brief: brief)
        }
        let quiet = LiveActivityPusher.quietAfter, ceiling = LiveActivityPusher.staleAfter
        func stale(_ rows: [LiveActivityCard], grace: TimeInterval = 0) -> TimeInterval? {
            LiveActivityPusher.boardStaleDate(rows, now: start, grace: grace)?.timeIntervalSince(start)
        }
        #expect(stale([row("a", moved: -5), row("b", moved: -600)]) == quiet - 5)
        #expect(stale([row("a", moved: -600), row("b", moved: -90)]) == ceiling)
        #expect(stale([row("a", moved: nil)]) == ceiling)
        #expect(stale([row("a", moved: -5)], grace: 270) == quiet - 5 + 270)
        #expect(stale([row("a", moved: -5, ended: true)]) == nil)
    }
}
