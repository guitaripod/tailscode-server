import Foundation
import Testing

@testable import tailscode_server

private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var moment: Date
    init(_ moment: Date) { self.moment = moment }
    var now: Date { lock.withLock { moment } }
    func set(_ value: Date) { lock.withLock { moment = value } }
    func pass(_ seconds: TimeInterval) { lock.withLock { moment = moment.addingTimeInterval(seconds) } }
}

private actor Floor: HorizonFloor {
    struct Begun: Sendable {
        var number: Int
        var prompt: String
    }

    private(set) var begun: [Begun] = []
    private(set) var hushed: [String] = []
    private var working: Set<String> = []
    private var answers: [String: String] = [:]
    var refuses = false

    func begin(_ horizon: Horizon, number: Int, display: String, prompt: String) async -> String? {
        guard !refuses else { return nil }
        begun.append(Begun(number: number, prompt: prompt))
        working.insert("s\(number)")
        return "s\(number)"
    }

    func refuse(_ value: Bool) { refuses = value }
    func isWorking(_ sessionID: String) async -> Bool { working.contains(sessionID) }
    func answer(_ sessionID: String) async -> String? { answers[sessionID] }
    func hush(_ sessionID: String) async { hushed.append(sessionID) }
    func finish(_ sessionID: String, saying text: String?) {
        working.remove(sessionID)
        answers[sessionID] = text
    }
}

private actor Told {
    private(set) var rounds: [(state: String, round: HorizonRound, body: String)] = []
    func hear(_ horizon: Horizon, _ round: HorizonRound) {
        rounds.append((horizon.state, round, HorizonPush.words(horizon, round: round).body))
    }
}

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double? = 4
    private var count = 0
    var reads: Int { lock.withLock { count } }
    func says(_ next: Double?) { lock.withLock { value = next } }
    func read() -> HorizonTrialResult {
        lock.withLock {
            count += 1
            return HorizonTrialResult(value: value, failure: value == nil ? "The store did not answer." : nil, seconds: 0)
        }
    }
}

private struct Bench {
    let root: URL
    let clock: Clock
    let floor = Floor()
    let told = Told()
    let meter = Meter()
    let store: HorizonStore

    init(_ moment: String = "2027-01-02T08:30:00Z", root: URL? = nil) async throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("horizon-tests-\(UUID().uuidString)")
        let clock = Clock(at(moment))
        let meter = self.meter
        self.clock = clock
        store = HorizonStore(root: self.root, floor: floor, now: { clock.now }, run: { _, _ in meter.read() })
        let told = self.told
        await store.observeReports { await told.hear($0, $1) }
    }

    func clean() { try? FileManager.default.removeItem(at: root) }

    func draft(wake: Bool = true, by: String? = "2027-04-02T07:00:00Z", measure: Bool = true) -> HorizonDraft {
        HorizonDraft(
            name: "More downloads", goal: "Get back to 12 first downloads a day.", charter: "Ask before money is spent.",
            measure: measure ? HorizonMeasure(command: "count", label: "first downloads a day") : nil,
            target: measure ? 12 : nil, by: by.map(at), rule: ScheduleRule(kind: "daily", hour: 9, minute: 30),
            timeZone: "UTC", wake: wake)
    }

    /// Ticks until `condition` holds of the horizon, since rounds begin in a task of their own.
    func until(_ id: String, _ condition: @Sendable (HorizonView) -> Bool) async throws -> HorizonView {
        for _ in 0..<200 {
            await store.tick()
            if let view = await store.get(id), condition(view) { return view }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(await store.get(id))
    }

    func end(_ session: String, _ text: String) async {
        await floor.finish(session, saying: text)
        await store.turnEnded(session, TurnEndNote(answer: text, failure: nil, stopped: false, quiet: false))
    }
}

private let report = """
    All done. Here is what happened.

    ## Report
    **Headline:** The new name is live and brought 9 downloads yesterday.
    - Did: Put the new name in the store in 12 languages.
    - Did: Took the old words out.
    - Learned: Names with a plain word are found first.
    - Next: Judge the name on 9 January.
    - Ask: Raise the price? | Keep it | Raise it
    """

@Suite("Horizon report")
struct HorizonReportTests {
    @Test("Every line of a report is read, bold and bullets or not")
    func reads() throws {
        let read = try #require(HorizonReport.read(report))
        #expect(read.headline == "The new name is live and brought 9 downloads yesterday.")
        #expect(read.did == ["Put the new name in the store in 12 languages.", "Took the old words out."])
        #expect(read.learned == ["Names with a plain word are found first."])
        #expect(read.next == "Judge the name on 9 January.")
        #expect(read.asks == [.init(text: "Raise the price?", choices: ["Keep it", "Raise it"])])
        #expect(!read.reached && !read.isQuiet)
    }

    @Test("Only the last headline counts, and words with a colon are not lines of it")
    func lastOne() throws {
        let read = try #require(
            HorizonReport.read("Headline: old\nDid: old thing\n\nHeadline: new: with a colon\nNote: not a line\nReached: Yes."))
        #expect(read.headline == "new: with a colon")
        #expect(read.did.isEmpty && read.reached)
        #expect(HorizonReport.read("I did what you asked.") == nil)
        #expect(HorizonReport.read("Headline:") == nil)
    }

    @Test("Nothing new is quiet unless it asks something")
    func quiet() throws {
        #expect(try #require(HorizonReport.read("Headline: NOTHING NEW")).isQuiet)
        #expect(try #require(HorizonReport.read("Headline: Nothing new.\nAsk: Sign in again?")).isQuiet == false)
        #expect(try #require(HorizonReport.read("Headline: NOTHING NEW\nWithdraw: q2, q3")).withdrawn == ["q2", "q3"])
    }

    @Test("An answer without a report still says its first line")
    func fallback() {
        #expect(HorizonReport.fallback("\n## **It works** now\nmore") == "It works** now")
        #expect(HorizonReport.fallback("  \n ") == nil)
    }
}

@Suite("Horizons", .serialized)
struct HorizonStoreTests {
    @Test("A new horizon measures itself, wakes its first round with the whole brief and says what came of it")
    func firstRound() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        let made = try await bench.store.create(bench.draft())
        var view = try await bench.until(made.id) { $0.running?.sessionID != nil }
        #expect(view.start == 4 && view.readings.map(\.value) == [4] && view.running?.value == 4)
        #expect(view.next == at("2027-01-02T09:30:00Z"))
        let prompt = try #require(await bench.floor.begun.first?.prompt)
        for needed in [
            "round 1 of \"More downloads\"", "Get back to 12 first downloads a day.", "Ask before money is spent.",
            "now 4, 4 at the start on 2 Jan, target 12", "Day 1 of 90", view.notebookPath, "Headline:",
        ] {
            #expect(prompt.contains(needed), "\(needed)")
        }
        await bench.end("s1", report)
        view = try #require(await bench.store.get(made.id))
        #expect(view.running == nil && view.rounds.first?.outcome == "reported")
        #expect(view.rounds.first?.headline == "The new name is live and brought 9 downloads yesterday.")
        #expect(view.asks.map(\.id) == ["q1"] && view.asks.first?.choices == ["Keep it", "Raise it"])
        let told = await bench.told.rounds
        #expect(told.map(\.body) == ["The new name is live and brought 9 downloads yesterday.\nRaise the price?"])
    }

    @Test("Answering the last question wakes a round that is told the answer, and it cannot be changed after")
    func answering() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        let id = try await bench.store.create(bench.draft()).id
        _ = try await bench.until(id) { $0.running?.sessionID != nil }
        await bench.end("s1", report)
        _ = try await bench.store.note(id, HorizonWord(text: "Try the word terminal"))
        _ = try await bench.store.answer(id, ask: "q1", HorizonAnswer(answer: "Raise it"))
        _ = try await bench.store.answer(id, ask: "q1", HorizonAnswer(answer: "Keep it"))
        await bench.store.tick()
        #expect(await bench.store.get(id)?.running == nil)
        bench.clock.pass(60)
        let view = try await bench.until(id) { $0.running?.sessionID == "s2" }
        #expect(view.running?.cause == "answer" && view.notes.isEmpty)
        let prompt = try #require(await bench.floor.begun.last?.prompt)
        #expect(prompt.contains("You asked: Raise the price? They answered: Keep it"))
        #expect(prompt.contains("Try the word terminal"))
        #expect(prompt.contains("Round 1, 2 Jan at 4: The new name is live"))
        await #expect(throws: HorizonError.self) {
            try await bench.store.answer(id, ask: "q1", HorizonAnswer(answer: "Raise it"))
        }
    }

    @Test("The clock wakes one round a day, and a machine that was off catches up once")
    func clockwork() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        let id = try await bench.store.create(bench.draft(wake: false)).id
        await bench.store.tick()
        #expect(await bench.floor.begun.isEmpty)
        bench.clock.set(at("2027-01-05T15:00:00Z"))
        let view = try await bench.until(id) { $0.running?.sessionID != nil }
        #expect(view.next == at("2027-01-06T09:30:00Z") && view.running?.cause == "clock")
        await bench.end("s1", "Headline: NOTHING NEW\nNext: Look again tomorrow.")
        await bench.store.tick()
        #expect(await bench.floor.begun.count == 1)
        #expect(await bench.store.get(id)?.rounds.first?.outcome == "quiet")
        #expect(await bench.told.rounds.isEmpty)
    }

    @Test("A round that ends without a report is over only once its conversation is still")
    func stillness() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        let id = try await bench.store.create(bench.draft()).id
        _ = try await bench.until(id) { $0.running?.sessionID != nil }
        await bench.store.turnEnded("s1", TurnEndNote(answer: "The build runs in the background.", failure: nil, stopped: false, quiet: false))
        bench.clock.pass(3_600)
        await bench.store.tick()
        #expect(await bench.store.get(id)?.running != nil)
        await bench.floor.finish("s1", saying: "It is built.")
        await bench.store.turnEnded("s1", TurnEndNote(answer: "It is built.", failure: nil, stopped: false, quiet: false))
        await bench.store.tick()
        #expect(await bench.store.get(id)?.running != nil)
        bench.clock.pass(20)
        await bench.store.tick()
        #expect(await bench.store.get(id)?.rounds.first?.headline == "It is built.")
    }

    @Test("A round at work when the machine went down is picked up where it is")
    func restart() async throws {
        let first = try await Bench()
        defer { first.clean() }
        let id = try await first.store.create(first.draft()).id
        _ = try await first.until(id) { $0.running?.sessionID != nil }
        let second = try await Bench("2027-01-02T08:45:00Z", root: first.root)
        #expect(await second.store.get(id)?.running?.sessionID == "s1")
        await second.floor.finish("s1", saying: "Headline: Back again.")
        await second.store.tick()
        second.clock.pass(20)
        await second.store.tick()
        #expect(await second.store.get(id)?.rounds.first?.headline == "Back again.")
        #expect(await second.told.rounds.count == 1)
    }

    @Test("What happens at night is told in the morning, and only the latest of it")
    func night() async throws {
        let bench = try await Bench("2027-01-02T23:30:00Z")
        defer { bench.clean() }
        let id = try await bench.store.create(bench.draft()).id
        _ = try await bench.until(id) { $0.running?.sessionID != nil }
        await bench.end("s1", "Headline: Found at night.")
        #expect(await bench.told.rounds.isEmpty)
        bench.clock.set(at("2027-01-03T08:00:00Z"))
        await bench.store.tick()
        await bench.store.tick()
        #expect(await bench.told.rounds.map(\.body) == ["Found at night."])
    }

    @Test("The measure is read once a day without a round, and the target wakes one to check it")
    func target() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        var draft = bench.draft(wake: false)
        draft.rule = ScheduleRule(kind: "weekly", hour: 9, minute: 0, weekday: 2)
        let id = try await bench.store.create(draft).id
        _ = try await bench.until(id) { !$0.readings.isEmpty }
        bench.meter.says(12.5)
        bench.clock.set(at("2027-01-03T09:10:00Z"))
        let view = try await bench.until(id) { $0.running?.sessionID != nil }
        #expect(view.readings.map(\.value) == [4, 12.5] && view.running?.cause == "target")
        #expect(await bench.floor.begun.last?.prompt.contains("The measure has met the target") == true)
        await bench.end("s1", "Headline: Twelve a day for a week.\nReached: yes")
        let after = try #require(await bench.store.get(id))
        #expect(after.state == "reached" && after.next == nil)
        #expect(await bench.told.rounds.last?.body == "Goal reached.\nTwelve a day for a week.")
    }

    @Test("A measure that fails says why, is left alone for a while and does not stop the round")
    func failingMeasure() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        bench.meter.says(nil)
        let id = try await bench.store.create(bench.draft()).id
        let view = try await bench.until(id) { $0.running?.sessionID != nil }
        #expect(view.measureFailure == "The store did not answer." && view.readings.isEmpty && view.start == nil)
        #expect(await bench.floor.begun.last?.prompt.contains("It could not be read this time") == true)
        await bench.end("s1", "Headline: NOTHING NEW")
        let reads = bench.meter.reads
        bench.clock.set(at("2027-01-02T08:40:00Z"))
        await bench.store.tick()
        #expect(bench.meter.reads == reads)
    }

    @Test("The last round comes when the date has, and ends the horizon")
    func date() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        let id = try await bench.store.create(bench.draft(wake: false, by: "2027-01-03T07:00:00Z", measure: false)).id
        bench.clock.set(at("2027-01-03T07:01:00Z"))
        let view = try await bench.until(id) { $0.running?.sessionID != nil }
        #expect(view.running?.cause == "date")
        await bench.end("s1", "Headline: Half of it was reached.")
        #expect(await bench.store.get(id)?.state == "ended")
        bench.clock.pass(3 * 86_400)
        await bench.store.tick()
        #expect(await bench.floor.begun.count == 1)
    }

    @Test("Rounds that keep failing pause the horizon, and waking it starts again")
    func failures() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        await bench.floor.refuse(true)
        let id = try await bench.store.create(bench.draft()).id
        for day in 2...6 {
            bench.clock.set(at("2027-01-0\(day)T10:00:00Z"))
            _ = try await bench.until(id) { $0.roundCount >= day - 1 }
        }
        #expect(await bench.store.get(id)?.state == "paused")
        #expect(await bench.store.get(id)?.roundCount == HorizonStore.failuresBeforePause)
        await bench.floor.refuse(false)
        _ = try await bench.store.wake(id)
        let view = try await bench.until(id) { $0.running?.sessionID != nil }
        #expect(view.state == "active" && view.next == at("2027-01-07T09:30:00Z"))
        await #expect(throws: HorizonError.self) { try await bench.store.wake(id) }
    }

    @Test("What cannot be kept is refused in words, and taking the measure away takes its numbers along")
    func checks() async throws {
        let bench = try await Bench()
        defer { bench.clean() }
        await #expect(throws: HorizonError.self) { try await bench.store.create(HorizonDraft(name: "x", goal: "  ")) }
        await #expect(throws: HorizonError.self) {
            try await bench.store.create(HorizonDraft(name: "x", goal: "y", directory: "/no/such/folder"))
        }
        await #expect(throws: HorizonError.self) {
            try await bench.store.create(HorizonDraft(name: "x", goal: "y", rule: ScheduleRule(kind: "once", at: Date())))
        }
        let id = try await bench.store.create(bench.draft(wake: false)).id
        _ = try await bench.until(id) { $0.start != nil }
        let view = try await bench.store.update(id, HorizonPatch(clear: ["measure"]))
        #expect(view.measure == nil && view.target == nil && view.start == nil)
        #expect(try await bench.store.update(id, HorizonPatch(state: "paused")).next == nil)
        #expect(await bench.store.delete(id))
        #expect(await bench.store.get(id) == nil)
        #expect(!(await bench.store.delete(id)))
    }

    @Test("One reading stands for a day, the latest")
    func oneADay() {
        let utc = Scheduler.calendar(TimeZone(identifier: "UTC")!)
        var all: [HorizonReading] = []
        for (moment, value) in [("2027-01-02T07:00:00Z", 1.0), ("2027-01-02T20:00:00Z", 2), ("2027-01-03T01:00:00Z", 3)] {
            all = HorizonStore.keeping(HorizonReading(at: at(moment), value: value), in: all, calendar: utc)
        }
        #expect(all.map(\.value) == [2, 3])
    }
}

@Suite("Horizon drafts and measures")
struct HorizonDraftTests {
    @Test("A drafted horizon keeps the number, the date and the day it wakes")
    func draft() {
        let draft = HorizonAuthor.read(
            [
                "name": "Faster start", "goal": "Opens in half a second.", "measureCommand": "./time.sh",
                "measureLabel": "seconds to open", "lowerIsBetter": true, "target": 0.5, "days": 30, "every": "weekly",
                "rules": "- May change code.",
            ], goal: "make it faster", directory: "/tmp", timeZone: "UTC", now: at("2027-01-02T07:00:00Z"))
        #expect(draft.measure?.command == "./time.sh" && draft.measure?.lowerIsBetter == true && draft.target == 0.5)
        #expect(draft.by == at("2027-02-01T07:00:00Z") && draft.rule?.kind == "weekly" && draft.rule?.problem() == nil)
        let bare = HorizonAuthor.read(["target": 5], goal: "Learn Finnish", directory: nil, timeZone: nil, now: Date())
        #expect(bare.goal == "Learn Finnish" && bare.measure == nil && bare.target == nil)
    }

    @Test("The number is the last one printed, or the one the pattern points at")
    func meter() async {
        let plain = await HorizonMeter.read(HorizonMeasure(command: "echo 'days 7'; echo 'average 4.29'"), fallback: nil)
        #expect(plain.value == 4.29 && plain.failure == nil)
        let named = await HorizonMeter.read(
            HorizonMeasure(command: "echo 'average 4.29 over 7 days'", pattern: #"average ([0-9.]+)"#), fallback: nil)
        #expect(named.value == 4.29)
        let none = await HorizonMeter.read(HorizonMeasure(command: "echo nothing"), fallback: nil)
        #expect(none.value == nil && none.failure == "The command printed no number.")
        let failed = await HorizonMeter.read(HorizonMeasure(command: "echo 'no key 3' >&2; exit 2"), fallback: nil)
        #expect(failed.value == nil && failed.failure == "no key 3")
    }

    @Test("A name is made of the goal's first words when none is given")
    func naming() {
        #expect(HorizonStore.name(from: "Short goal\nmore") == "Short goal")
        #expect(HorizonStore.name(from: String(repeating: "word ", count: 20)).count <= 48)
    }
}
