import Foundation
import Testing

@testable import tailscode_server

private actor BoardRecorder: LiveActivityTransport {
    struct Sent: Sendable {
        let body: Data
        let token: String
        let priority: String

        var aps: [String: Any] {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            return object?["aps"] as? [String: Any] ?? [:]
        }
        var event: String? { aps["event"] as? String }
        var state: [String: Any] { aps["content-state"] as? [String: Any] ?? [:] }
        var rows: [[String: Any]] { state["rows"] as? [[String: Any]] ?? [] }
        var ids: [String] { rows.compactMap { $0["id"] as? String } }

        func card(_ id: String) -> [String: Any]? {
            rows.first { $0["id"] as? String == id }?["card"] as? [String: Any]
        }
    }

    private var sent: [Sent] = []
    private var answers: [String: (Int, String?)] = [:]

    func pushLiveActivity(
        body: Data, token: String, environment: String, priority: String
    ) async -> (status: Int, reason: String?) {
        sent.append(Sent(body: body, token: token, priority: priority))
        return answers[token] ?? (200, nil)
    }

    func answer(_ token: String, _ status: Int, _ reason: String?) { answers[token] = (status, reason) }
    func all() -> [Sent] { sent }
    func to(_ token: String) -> [Sent] { sent.filter { $0.token == token } }
}

@Suite("One board follows every chat of a machine")
struct LiveActivityBoardTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func pusher(_ recorder: BoardRecorder) -> LiveActivityPusher {
        LiveActivityPusher(transport: recorder, startDelay: 3600, boardGather: 0)
    }

    private func row(
        _ device: String = "phone", token: String = "board", endAlert: String? = nil,
        title: String = "t", at offset: TimeInterval = 0
    ) -> LiveActivityRegistration {
        var registration = LiveActivityRegistration(
            token: token, environment: "production", startedAt: start.addingTimeInterval(offset),
            title: title, endAlert: endAlert, deviceID: device)
        registration.board = true
        return registration
    }

    private func starter(_ device: String = "phone", limit: Int? = nil) -> LiveActivityStarter {
        LiveActivityStarter(
            token: "start-\(device)", deviceID: device, profileID: "profile-1",
            profileName: "studio", follows: true, cardLimit: limit, board: true)
    }

    private func running(_ id: String, _ name: String = "Bash") -> BridgeEvent {
        .toolUpserted(messageID: "m", ToolCall(id: id, name: name, input: "", status: .running))
    }

    @Test("A row's news pushes the whole board to the board's token, every row on it")
    func wholeBoard() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(title: "Fix the queue"), sessionID: "a", turnOpen: true)
        await pusher.register(row(title: "Landing page"), sessionID: "b", turnOpen: true)
        await pusher.noteEvent(running("t1"), sessionID: "a", now: start.addingTimeInterval(5))
        await pusher.settled()
        let sent = await recorder.all()
        #expect(sent.count == 1)
        let push = try #require(sent.first)
        #expect(push.token == "board")
        #expect(push.event == "update")
        #expect(Set(push.ids) == ["a", "b"])
        #expect(push.card("a")?["detail"] as? String == "tool")
        #expect(push.card("a")?["title"] as? String == "Fix the queue")
        #expect(push.card("b")?["detail"] as? String == "thinking")
    }

    @Test("A row handed over after it ended here leaves the board, and the rows at work stay")
    func turnlessRowLeaves() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "read", turnOpen: true)
        await pusher.register(row(), sessionID: "working", turnOpen: true)
        let ended = Date()
        await pusher.endTurn(sessionID: "read", toolCount: 1, ending: .finished, now: ended)
        await pusher.seen(sessionID: "read", now: ended)
        await pusher.register(row(), sessionID: "read", turnOpen: false)
        await pusher.sweepTurnless(
            now: Date(), inFlight: { ["working"] }, atWorkElsewhere: { _ in false })
        #expect(await pusher.card("read") != nil)
        await pusher.sweepTurnless(
            now: Date().addingTimeInterval(61), inFlight: { ["working"] }, atWorkElsewhere: { _ in false })
        await pusher.settled()
        #expect(await pusher.card("read") == nil)
        #expect(await pusher.card("working") != nil)
        #expect(try #require(await recorder.all().last).ids == ["working"])
    }

    @Test("The last row with no turn behind it takes the board with it")
    func turnlessBoardEnds() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "read", turnOpen: false)
        await pusher.sweepTurnless(
            now: Date().addingTimeInterval(61), inFlight: { [] }, atWorkElsewhere: { _ in false })
        await pusher.settled()
        #expect(try #require(await recorder.all().last).event == "end")
    }

    @Test("A chat at work in a terminal, or whose turn has begun, keeps its row")
    func rowsWithWorkStay() async {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "terminal", turnOpen: false)
        await pusher.register(row(), sessionID: "begun", turnOpen: false)
        await pusher.sweepTurnless(
            now: Date().addingTimeInterval(3600), inFlight: { ["begun"] },
            atWorkElsewhere: { $0 == "terminal" })
        await pusher.settled()
        #expect(await pusher.card("terminal") != nil)
        #expect(await pusher.card("begun") != nil)
        #expect(await recorder.all().isEmpty)
    }

    @Test("Rows are ranked as the app weighs them, a turn waiting on the person first")
    func ranked() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "working", turnOpen: true)
        await pusher.register(row(), sessionID: "asking", turnOpen: true)
        await pusher.noteEvent(running("t1"), sessionID: "working", now: start.addingTimeInterval(5))
        await pusher.noteEvent(
            running("q1", "AskUserQuestion"), sessionID: "asking", now: start.addingTimeInterval(6))
        await pusher.settled()
        let last = try #require(await recorder.all().last)
        #expect(last.ids == ["asking", "working"])
    }

    @Test("Work that is over opens the island on the board, naming the row it is about, and keeps the row")
    func endingAlerts() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(endAlert: "silent", title: "Fix the queue"), sessionID: "a", turnOpen: true)
        await pusher.register(row(), sessionID: "b", turnOpen: true)
        await pusher.endTurn(
            sessionID: "a", toolCount: 2, ending: .finished, now: start.addingTimeInterval(60))
        await pusher.settled()
        #expect(try #require(await recorder.all().last).aps["alert"] == nil)
        await pusher.workSettled(
            sessionID: "a", failed: false, length: 60, now: start.addingTimeInterval(70))
        await pusher.settled()
        let push = try #require(await recorder.all().last)
        #expect(push.state["news"] as? String == "a")
        let alert = try #require(push.aps["alert"] as? [String: Any])
        #expect(alert["title"] as? String == "Fix the queue")
        #expect(alert["sound"] as? String == LiveActivityPusher.silentSound)
        #expect(push.card("a")?["endedAt"] != nil)
        #expect(Set(push.ids) == ["a", "b"])
    }

    @Test("A row read elsewhere leaves the board, and the board ends with its last row")
    func readRowsLeave() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "a", turnOpen: true)
        await pusher.register(row(), sessionID: "b", turnOpen: true)
        await pusher.endTurn(sessionID: "a", toolCount: 0, ending: .finished, now: start.addingTimeInterval(10))
        await pusher.endTurn(sessionID: "b", toolCount: 0, ending: .finished, now: start.addingTimeInterval(11))
        await pusher.settled()
        await pusher.seen(sessionID: "a", now: start.addingTimeInterval(20))
        await pusher.settled()
        let afterOne = try #require(await recorder.all().last)
        #expect(afterOne.event == "update")
        #expect(afterOne.ids == ["b"])
        await pusher.seen(sessionID: "b", now: start.addingTimeInterval(30))
        await pusher.settled()
        let afterBoth = try #require(await recorder.all().last)
        #expect(afterBoth.event == "end")
        #expect(afterBoth.aps["dismissal-date"] != nil)
    }

    @Test("A board of one carries the whole brief; beside others a row keeps only its pulse and clock")
    func briefCut() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "a", turnOpen: true)
        await pusher.noteEvent(running("t1", "Read"), sessionID: "a", now: start.addingTimeInterval(5))
        await pusher.settled()
        let alone = try #require(await recorder.all().last?.card("a")?["brief"] as? [String: Any])
        #expect(alone["steps"] != nil)
        await pusher.register(row(), sessionID: "b", turnOpen: true)
        await pusher.noteEvent(running("t2", "Grep"), sessionID: "a", now: start.addingTimeInterval(20))
        await pusher.flushProgress(now: start.addingTimeInterval(35))
        await pusher.settled()
        let beside = await recorder.all().last?.card("a")?["brief"] as? [String: Any] ?? [:]
        #expect(beside["steps"] == nil)
        #expect(Set(beside.keys).isSubset(of: LiveActivityPusher.rowBriefKeys))
    }

    @Test("Past six rows the board says how many more it holds, and never outgrows what APNs takes")
    func capped() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        for index in 0..<9 {
            await pusher.register(
                row(title: String(repeating: "A long chat title that goes on ", count: 3), at: Double(index)),
                sessionID: "s\(index)", turnOpen: true)
        }
        await pusher.noteEvent(running("t1"), sessionID: "s0", now: start.addingTimeInterval(30))
        await pusher.settled()
        let push = try #require(await recorder.all().last)
        #expect(push.rows.count <= LiveActivityPusher.boardRowLimit)
        let hidden = push.state["hidden"] as? [String] ?? []
        #expect(push.rows.count + hidden.count == 9)
        #expect(Set(push.ids + hidden).count == 9)
        #expect(push.body.count <= LiveActivityPusher.payloadLimit)
    }

    @Test("A turn started elsewhere starts a board once it asks, and every turn at work joins it")
    func startsBoard() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.registerStarter(starter())
        await pusher.noteEvent(.status("running"), sessionID: "a", now: start, title: "Fix the queue")
        await pusher.startCards("a", turn: start, now: start.addingTimeInterval(4))
        await pusher.noteEvent(.status("running"), sessionID: "b", now: start.addingTimeInterval(5), title: "Docs")
        await pusher.startCards("b", turn: start.addingTimeInterval(5), now: start.addingTimeInterval(9))
        await pusher.settled()
        #expect(await recorder.to("start-phone").isEmpty, "work going on lights nobody's phone")
        await pusher.noteEvent(running("q", "AskUserQuestion"), sessionID: "a", now: start.addingTimeInterval(10))
        await pusher.startCards("a", turn: start, now: start.addingTimeInterval(14))
        await pusher.noteEvent(
            running("q", "AskUserQuestion"), sessionID: "b", now: start.addingTimeInterval(15))
        await pusher.startCards("b", turn: start.addingTimeInterval(5), now: start.addingTimeInterval(19))
        await pusher.settled()
        let starts = await recorder.to("start-phone")
        #expect(starts.count == 1, "the second question waits for the board being started")
        let first = try #require(starts.first)
        #expect(first.event == "start")
        #expect(first.aps["attributes-type"] as? String == "BoardActivityAttributes")
        let attributes = try #require(first.aps["attributes"] as? [String: Any])
        #expect(attributes["profileID"] as? String == "profile-1")
        #expect(attributes["serverName"] as? String == "studio")
        #expect(first.aps["input-push-token"] as? Int == 1)
        #expect(first.ids == ["a"])
        var taken = row(at: 0)
        taken.token = "board-1"
        await pusher.register(taken, sessionID: "a", turnOpen: true)
        await pusher.settled()
        let joined = try #require(await recorder.to("board-1").last)
        #expect(Set(joined.ids) == ["a", "b"])
    }

    @Test("A device that holds a board gets a row on it rather than another board, within its limit")
    func joinsStanding() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.registerStarter(starter(limit: 2))
        await pusher.register(row(), sessionID: "a", turnOpen: true)
        await pusher.noteEvent(.status("running"), sessionID: "b", now: start, title: "Docs")
        await pusher.startCards("b", turn: start, now: start.addingTimeInterval(4))
        await pusher.noteEvent(.status("running"), sessionID: "c", now: start, title: "Third")
        await pusher.startCards("c", turn: start, now: start.addingTimeInterval(4))
        await pusher.settled()
        #expect(await recorder.to("start-phone").isEmpty)
        let push = try #require(await recorder.to("board").last)
        #expect(Set(push.ids) == ["a", "b"], "the limit counts the board's live rows")
    }

    @Test("A new board token moves every row to it, and a dead one drops the board")
    func tokens() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row(), sessionID: "a", turnOpen: true)
        await pusher.register(row(), sessionID: "b", turnOpen: true)
        await pusher.register(row(token: "board-2"), sessionID: "a", turnOpen: true)
        #expect(await pusher.card("b")?.registrations.first?.token == "board-2")
        await recorder.answer("board-2", 410, "Unregistered")
        await pusher.endTurn(sessionID: "a", toolCount: 0, ending: .finished, now: start.addingTimeInterval(10))
        await pusher.settled()
        #expect(await pusher.card("a") == nil)
        #expect(await pusher.card("b")?.registrations.isEmpty == true)
    }

    @Test("A card and a board on two devices are each pushed their own way")
    func mixed() async throws {
        let recorder = BoardRecorder()
        let pusher = pusher(recorder)
        await pusher.register(row("phone"), sessionID: "a", turnOpen: true)
        await pusher.register(
            LiveActivityRegistration(
                token: "tablet-card", environment: "production", startedAt: start, title: "t",
                deviceID: "tablet"),
            sessionID: "a", turnOpen: true)
        await pusher.noteEvent(running("t1"), sessionID: "a", now: start.addingTimeInterval(5))
        await pusher.settled()
        let board = try #require(await recorder.to("board").last)
        #expect(board.ids == ["a"])
        let card = try #require(await recorder.to("tablet-card").last)
        #expect(card.state["detail"] as? String == "tool")
        #expect(card.rows.isEmpty)
    }
}
