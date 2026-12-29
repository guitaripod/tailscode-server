import Foundation
import Testing

@testable import tailscode_server

private actor NewsRecorder: LiveActivityTransport {
    private var bodies: [Data] = []

    func pushLiveActivity(
        body: Data, token: String, environment: String, priority: String
    ) async -> (status: Int, reason: String?) {
        bodies.append(body)
        return (200, nil)
    }

    func count() -> Int { bodies.count }

    /// The words of every push that lights the phone, in order.
    func alerts() -> [String] {
        bodies.compactMap { body in
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let alert = (object?["aps"] as? [String: Any])?["alert"] as? [String: Any]
            return (alert?["body"] as? [String: Any])?["loc-key"] as? String
        }
    }
}

@Suite("A Live Activity lights the phone only when the work is over or the agent asks")
struct LiveActivityNewsTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func pusher(
        _ recorder: NewsRecorder, rules: DeviceRules? = nil, board: Bool = false
    ) async -> LiveActivityPusher {
        let pusher = LiveActivityPusher(
            transport: recorder, startDelay: 3600, boardGather: 0, progressGap: 0)
        if let rules { await pusher.noteDeskRules(deviceID: "phone", rules: rules) }
        await pusher.register(
            LiveActivityRegistration(
                token: "card", environment: "production", startedAt: start, title: "Fix the queue",
                endAlert: "silent", deviceID: "phone", board: board ? true : nil),
            sessionID: "s", turnOpen: true)
        return pusher
    }

    private func tool(_ id: String, _ name: String = "Bash", _ status: ToolStatus = .running) -> BridgeEvent {
        .toolUpserted(messageID: "m", ToolCall(id: id, name: name, input: "{}", status: status))
    }

    @Test("Turns that hand over to one another alert once, when the last of the work has settled", arguments: [false, true])
    func oneAlertForOneStretch(board: Bool) async {
        let recorder = NewsRecorder()
        let pusher = await pusher(recorder, board: board)
        for turn in 0..<4 {
            let began = Double(turn) * 100
            await pusher.noteEvent(.status("running"), sessionID: "s", now: at(began + 1))
            await pusher.noteEvent(tool("t\(turn)"), sessionID: "s", now: at(began + 10))
            await pusher.noteEvent(tool("t\(turn)", "Bash", .completed), sessionID: "s", now: at(began + 40))
            await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .finished, now: at(began + 60))
            await pusher.settled()
        }
        #expect(await recorder.count() > 4)
        #expect(await recorder.alerts().isEmpty)
        await pusher.workSettled(sessionID: "s", failed: false, length: 360, now: at(370))
        await pusher.settled()
        #expect(await recorder.alerts() == ["Done"])
    }

    @Test("A question and a request for leave alert at once, and answering them does not", arguments: [false, true])
    func asksAlert(board: Bool) async {
        let recorder = NewsRecorder()
        let pusher = await pusher(recorder, board: board)
        let ask = PermissionAsk(
            id: "p", title: "rm -rf build", tool: "Bash", toolCallID: nil, offers: ["once"], askedAt: start)
        await pusher.noteEvent(.permissions([ask]), sessionID: "s", now: at(5))
        await pusher.settled()
        #expect(await recorder.alerts() == ["Needs you"])
        await pusher.noteEvent(.permissions([]), sessionID: "s", now: at(9))
        await pusher.noteEvent(tool("q", "AskUserQuestion"), sessionID: "s", now: at(20))
        await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .question, now: at(21))
        await pusher.settled()
        #expect(await recorder.alerts() == ["Needs you", "Waiting for your answer"])
        await pusher.noteEvent(.status("running"), sessionID: "s", now: at(60))
        await pusher.settled()
        #expect(await recorder.alerts().count == 2)
    }

    @Test("The device's own rules decide which endings its card alerts")
    func followsRules() async {
        let cases: [(DeviceRules, [String])] = [
            (DeviceRules(finish: .settled), ["Done"]),
            (DeviceRules(finish: .everyTurn), ["Done"]),
            (DeviceRules(finish: .settled, minimumWork: 600), []),
            (DeviceRules(finish: .failures), []),
            (DeviceRules(finish: .never), []),
            (DeviceRules(finish: .settled, muted: ["s"]), []),
        ]
        for (rules, expected) in cases {
            let recorder = NewsRecorder()
            let pusher = await pusher(recorder, rules: rules)
            await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .finished, now: at(60))
            await pusher.settled()
            #expect(await recorder.alerts() == (rules.hearsEveryTurn ? expected : []))
            await pusher.workSettled(sessionID: "s", failed: false, length: 60, now: at(70))
            await pusher.settled()
            #expect(await recorder.alerts() == expected, "\(rules)")
        }
        let recorder = NewsRecorder()
        let quiet = await pusher(recorder, rules: DeviceRules(finish: .settled, needsYou: false))
        await quiet.endTurn(sessionID: "s", toolCount: 1, ending: .question, now: at(60))
        await quiet.settled()
        #expect(await recorder.alerts().isEmpty)
    }

    @Test("A turn nothing more will be said about alerts as it closes")
    func lastWord() async {
        let recorder = NewsRecorder()
        let pusher = await pusher(recorder)
        await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .finished, last: true, now: at(60))
        await pusher.settled()
        #expect(await recorder.alerts() == ["Done"])
    }

    @Test("A card read before the work settled, or at work again, hears nothing of it")
    func nothingToSettle() async {
        let recorder = NewsRecorder()
        let pusher = await pusher(recorder)
        await pusher.workSettled(sessionID: "s", failed: false, length: 60, now: at(10))
        await pusher.endTurn(sessionID: "s", toolCount: 1, ending: .finished, now: at(60))
        await pusher.seen(sessionID: "s", now: at(65))
        await pusher.workSettled(sessionID: "s", failed: false, length: 60, now: at(70))
        await pusher.settled()
        #expect(await recorder.alerts().isEmpty)
    }

    @Test("What a device asked to hear survives a restart, and a record from before the rules loads")
    func rulesPersist() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("live-activities.json")
        try Data(#"{"phone":{"quiet":true,"awayAfter":120}}"#.utf8)
            .write(to: LiveActivityPusher.deskRulesURL(file))
        let first = LiveActivityPusher(transport: NewsRecorder(), activitiesURL: file)
        #expect(await first.rules(of: "phone") == .standard)
        await first.noteDeskRules(deviceID: "phone", rules: DeviceRules(finish: .failures))
        let second = LiveActivityPusher(transport: NewsRecorder(), activitiesURL: file)
        #expect(await second.rules(of: "phone").finish == .failures)
    }

    @Test("In a real conversation a turn's end is silent and the card speaks once, when the work is over")
    func realTurns() async throws {
        let recorder = NewsRecorder()
        let pusher = LiveActivityPusher(transport: recorder, startDelay: 3600, progressGap: 0)
        let machine = try await ScriptedAgentMachine(pusher: pusher)
        let id = await machine.begin()
        await pusher.register(
            LiveActivityRegistration(
                token: "card", environment: "production", startedAt: Date(), title: "t",
                endAlert: "silent", deviceID: "phone"),
            sessionID: id, turnOpen: false)
        for _ in 0..<2 {
            await machine.say("LATE INPUT", in: id)
            try await machine.settled(id)
            try await Task.sleep(for: .seconds(1))
            await eventually { await pusher.card(id)?.isSettled == true }
            await pusher.settled()
            #expect(await pusher.card(id)?.isSettled == true)
            #expect(await recorder.alerts().isEmpty)
        }
        await eventually { await !recorder.alerts().isEmpty }
        #expect(await recorder.alerts() == ["Done"])
        await machine.say("ASK COLOUR", in: id)
        try await machine.settled(id)
        await eventually { await recorder.alerts().count > 1 }
        await pusher.settled()
        #expect(await recorder.alerts() == ["Done", "Waiting for your answer"])
        await machine.cleanUp()
    }

    /// Waits for what a busy machine is slow to get to, and leaves it to the test to say it is missing.
    private func eventually(_ condition: () async -> Bool) async {
        let limit = ContinuousClock.now + .seconds(WorkSettle.grace + 30)
        while await !condition(), ContinuousClock.now < limit {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}
