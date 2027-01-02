import Foundation

/// Where a horizon's rounds run: the session store in the bridge, a script in a test.
protocol HorizonFloor: Sendable {
    /// Begins a round's conversation and returns its id. `display` is what the conversation shows
    /// as asked; `prompt` is the whole brief the agent is handed.
    func begin(_ horizon: Horizon, number: Int, display: String, prompt: String) async -> String?
    func isWorking(_ sessionID: String) async -> Bool
    /// The last words of the agent in the conversation.
    func answer(_ sessionID: String) async -> String?
    /// The conversation is a round at work: its endings are the horizon's to tell, not its own.
    func hush(_ sessionID: String) async
}

/// The horizons this machine keeps: each one's definition, readings, rounds and notebook, under
/// `<state>/horizons/<id>/`, and the clock that wakes their rounds.
///
/// A round is over when its conversation is: nothing running, nothing waiting to go on by itself.
/// That is asked of the floor rather than remembered, so a round that was at work when the bridge
/// went down is picked up where it is when the bridge is back.
actor HorizonStore {
    private let root: URL
    private let floor: any HorizonFloor
    private let now: @Sendable () -> Date
    private let run: @Sendable (HorizonMeasure, String?) async -> HorizonTrialResult
    private var horizons: [String: Horizon] = [:]
    private var rounds: [String: [HorizonRound]] = [:]
    private var readings: [String: [HorizonReading]] = [:]
    private var starting: Set<String> = []
    private var measuring: Set<String> = []
    /// Rounds whose conversation was still at the last look, by conversation. A second look that
    /// finds it still is what ends the round.
    private var still: [String: Date] = [:]
    private var endings: [String: TurnEndNote] = [:]
    /// When each measure was last read or failed to be.
    private var tried: [String: Date] = [:]
    private var onChange: (@Sendable () -> Void)?
    private var tell: (@Sendable (Horizon, HorizonRound) async -> Void)?

    static let limit = 30
    static let goalLimit = 4_000
    static let charterLimit = 12_000
    static let roundsKept = 500
    static let roundsServed = 12
    static let readingsKept = 1_200
    static let readingsServed = 400
    static let asksKept = 60
    static let stillFor: TimeInterval = 15
    static let longestRound: TimeInterval = 12 * 3_600
    static let wakeGrace: TimeInterval = 45
    /// How long a measure that failed is left alone.
    static let retryAfter: TimeInterval = 30 * 60
    static let awakeHours = 8..<22
    /// Rounds that failed one after another before the horizon pauses itself.
    static let failuresBeforePause = 4

    init(
        root: URL, floor: any HorizonFloor, now: @escaping @Sendable () -> Date = { Date() },
        run: (@Sendable (HorizonMeasure, String?) async -> HorizonTrialResult)? = nil
    ) {
        self.root = root
        self.floor = floor
        self.now = now
        self.run = run ?? { await HorizonMeter.read($0, fallback: $1) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        for id in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !id.hasPrefix(".") {
            let folder = root.appendingPathComponent(id)
            guard let horizon: Horizon = Self.load(folder.appendingPathComponent("horizon.json")) else { continue }
            horizons[id] = horizon
            rounds[id] = Self.load(folder.appendingPathComponent("rounds.json")) ?? []
            readings[id] = Self.load(folder.appendingPathComponent("readings.json")) ?? []
        }
    }

    func observe(_ change: @escaping @Sendable () -> Void) { onChange = change }
    func observeReports(_ tell: @escaping @Sendable (Horizon, HorizonRound) async -> Void) { self.tell = tell }

    func start() {
        Task { [weak self] in
            await self?.quietenRunning()
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func quietenRunning() async {
        for round in rounds.values.flatMap({ $0 }) where round.outcome == "running" {
            if let session = round.sessionID { await floor.hush(session) }
        }
    }

    // MARK: Reading

    func list() -> [HorizonView] { horizons.values.sorted { $0.createdAt < $1.createdAt }.map(view) }
    func get(_ id: String) -> HorizonView? { horizons[id].map(view) }
    func allRounds(_ id: String) throws -> [HorizonRound] {
        guard horizons[id] != nil else { throw HorizonError.unknown }
        return rounds[id] ?? []
    }

    func notebook(_ id: String) throws -> HorizonNotebook {
        guard horizons[id] != nil else { throw HorizonError.unknown }
        let url = notebookURL(id)
        return HorizonNotebook(
            path: url.path, text: (try? String(contentsOf: url, encoding: .utf8)) ?? "", updatedAt: Self.modified(url))
    }

    private func view(_ horizon: Horizon) -> HorizonView {
        let all = rounds[horizon.id] ?? []
        let closed = horizon.asks.filter { !$0.isOpen }.sorted { ($0.answeredAt ?? .distantPast) > ($1.answeredAt ?? .distantPast) }
        return HorizonView(
            id: horizon.id, name: horizon.name, hue: horizon.hue, goal: horizon.goal, charter: horizon.charter,
            directory: horizon.directory, model: horizon.model, effort: horizon.effort, measure: horizon.measure,
            start: horizon.start, target: horizon.target, by: horizon.by, rule: horizon.rule, timeZone: horizon.timeZone,
            state: horizon.state, stateAt: horizon.stateAt, next: horizon.wakeAt ?? horizon.next,
            createdAt: horizon.createdAt, updatedAt: horizon.updatedAt, asks: horizon.openAsks + closed.prefix(6),
            notes: horizon.notes.filter { $0.readIn == nil }, measureFailure: horizon.measureFailure,
            measuring: measuring.contains(horizon.id) ? true : nil,
            readings: Array((readings[horizon.id] ?? []).suffix(Self.readingsServed)),
            rounds: Array(all.prefix(Self.roundsServed)), roundCount: all.first?.number ?? 0,
            running: all.first { $0.outcome == "running" }, notebookPath: notebookURL(horizon.id).path,
            notebookAt: Self.modified(notebookURL(horizon.id)))
    }

    // MARK: Making and changing

    func create(_ draft: HorizonDraft) async throws -> HorizonView {
        guard horizons.count < Self.limit else {
            throw HorizonError.invalid("This machine keeps at most \(Self.limit) horizons.")
        }
        let moment = now()
        let goal = draft.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = draft.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? Self.name(from: goal)
        var horizon = Horizon(
            id: UUID().uuidString, name: "", hue: ExpertStore.hue(for: name), goal: "", charter: "",
            rule: draft.rule ?? ScheduleRule(kind: "daily", hour: 9, minute: 0), timeZone: TimeZone.current.identifier,
            state: "active", stateAt: moment, createdAt: moment, updatedAt: moment, asks: [], notes: [])
        try apply(
            HorizonPatch(
                name: name, hue: draft.hue, goal: goal, charter: draft.charter ?? "", directory: draft.directory,
                model: draft.model, effort: draft.effort, measure: draft.measure, target: draft.target, by: draft.by,
                rule: horizon.rule, timeZone: draft.timeZone),
            to: &horizon)
        horizon.start = draft.start
        horizon.next = horizon.rule.next(after: moment, calendar: Self.calendar(horizon))
        if draft.wake != false { (horizon.wakeAt, horizon.wakeCause) = (moment, "person") }
        horizons[horizon.id] = horizon
        rounds[horizon.id] = []
        readings[horizon.id] = (draft.readings ?? []).filter(\.value.isFinite).sorted { $0.at < $1.at }.suffix(Self.readingsKept)
        try save(horizon.id)
        if let notebook = draft.notebook?.nilIfEmpty {
            try notebook.write(to: notebookURL(horizon.id), atomically: true, encoding: .utf8)
        }
        changed()
        if horizon.measure != nil {
            let id = horizon.id
            Task { await self.takeMeasure(id) }
        }
        return view(horizon)
    }

    func update(_ id: String, _ patch: HorizonPatch) throws -> HorizonView {
        guard var horizon = horizons[id] else { throw HorizonError.unknown }
        let before = horizon
        try apply(patch, to: &horizon)
        let moment = now()
        if let state = patch.state, state != horizon.state {
            guard Horizon.states.contains(state) else { throw HorizonError.invalid("A horizon cannot be \(state).") }
            (horizon.state, horizon.stateAt) = (state, moment)
            if state != "active" { (horizon.wakeAt, horizon.wakeCause) = (nil, nil) }
        }
        if horizon.state == "active", before.state != "active" || before.rule != horizon.rule || before.timeZone != horizon.timeZone {
            horizon.next = horizon.rule.next(after: moment, calendar: Self.calendar(horizon))
        }
        if horizon.state != "active" { horizon.next = nil }
        horizon.updatedAt = moment
        horizons[id] = horizon
        try save(id)
        changed()
        if horizon.measure != nil, horizon.measure != before.measure || horizon.start == nil {
            Task { await self.takeMeasure(id) }
        }
        return view(horizon)
    }

    /// Checks and applies what create and update share.
    private func apply(_ patch: HorizonPatch, to horizon: inout Horizon) throws {
        if let name = patch.name?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !name.isEmpty, name.count <= 60 else {
                throw HorizonError.invalid("A horizon needs a name of at most 60 characters.")
            }
            horizon.name = name
        }
        if let hue = patch.hue, Expert.hues.contains(hue) { horizon.hue = hue }
        if let goal = patch.goal?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !goal.isEmpty, goal.count <= Self.goalLimit else {
                throw HorizonError.invalid("A horizon needs a goal of at most \(Self.goalLimit) characters.")
            }
            horizon.goal = goal
        }
        if let charter = patch.charter?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard charter.count <= Self.charterLimit else {
                throw HorizonError.invalid("The rules are at most \(Self.charterLimit) characters.")
            }
            horizon.charter = charter
        }
        if let directory = patch.directory {
            horizon.directory = try directory.nilIfEmpty.map(Self.folder)
        }
        if let model = patch.model { horizon.model = model.nilIfEmpty }
        if let effort = patch.effort { horizon.effort = effort.nilIfEmpty }
        if let measure = patch.measure { horizon.measure = try Self.checked(measure) }
        if let target = patch.target {
            guard target.isFinite else { throw HorizonError.invalid("The target is a number.") }
            horizon.target = target
        }
        if let by = patch.by { horizon.by = by }
        if let rule = patch.rule {
            if let problem = rule.problem() { throw HorizonError.invalid(problem) }
            guard rule.isRepeating else { throw HorizonError.invalid("A horizon wakes again and again, not once.") }
            horizon.rule = rule
        }
        if let zone = patch.timeZone.flatMap(TimeZone.init(identifier:)) { horizon.timeZone = zone.identifier }
        for field in patch.clear ?? [] {
            switch field {
            case "measure": (horizon.measure, horizon.start, horizon.target, horizon.measureFailure) = (nil, nil, nil, nil)
            case "target": horizon.target = nil
            case "by": horizon.by = nil
            case "readings": (horizon.start, readings[horizon.id]) = (nil, [])
            default: throw HorizonError.invalid("\(field) cannot be taken away.")
            }
        }
    }

    func delete(_ id: String) -> Bool {
        guard horizons.removeValue(forKey: id) != nil else { return false }
        (rounds[id], readings[id]) = (nil, nil)
        let gone = root.appendingPathComponent(".deleted")
        try? FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(
            at: folder(id), to: gone.appendingPathComponent("\(id)-\(Int(now().timeIntervalSince1970))"))
        changed()
        return true
    }

    // MARK: What the person says

    func wake(_ id: String) throws -> HorizonView {
        guard var horizon = horizons[id] else { throw HorizonError.unknown }
        guard running(id) == nil, !starting.contains(id) else { throw HorizonError.busy }
        if horizon.state != "active" {
            (horizon.state, horizon.stateAt) = ("active", now())
            horizon.next = horizon.rule.next(after: now(), calendar: Self.calendar(horizon))
        }
        (horizon.wakeAt, horizon.wakeCause) = (now(), "person")
        return try keep(horizon)
    }

    func note(_ id: String, _ word: HorizonWord) throws -> HorizonView {
        guard var horizon = horizons[id] else { throw HorizonError.unknown }
        let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.goalLimit else {
            throw HorizonError.invalid("Say something of at most \(Self.goalLimit) characters.")
        }
        horizon.notes.append(HorizonNote(id: UUID().uuidString, text: text, at: now(), readIn: nil))
        if word.wake == true, horizon.state == "active" { (horizon.wakeAt, horizon.wakeCause) = (now(), "person") }
        return try keep(horizon)
    }

    func takeBack(_ id: String, note: String) throws -> HorizonView {
        guard var horizon = horizons[id] else { throw HorizonError.unknown }
        horizon.notes.removeAll { $0.id == note && $0.readIn == nil }
        return try keep(horizon)
    }

    /// Answers what the horizon asked. The last open question answered wakes a round for it, a
    /// moment later so an answer can still be changed.
    func answer(_ id: String, ask: String, _ given: HorizonAnswer) throws -> HorizonView {
        guard var horizon = horizons[id] else { throw HorizonError.unknown }
        guard let index = horizon.asks.firstIndex(where: { $0.id == ask }) else {
            throw HorizonError.invalid("It no longer asks that.")
        }
        guard horizon.asks[index].readIn == nil else {
            throw HorizonError.invalid("A round has already gone on with the answer. Tell it the change instead.")
        }
        let text = given.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.goalLimit else { throw HorizonError.invalid("An answer needs words.") }
        horizon.asks[index].answer = text
        horizon.asks[index].answeredAt = now()
        if horizon.state == "active", given.wake ?? horizon.openAsks.isEmpty {
            (horizon.wakeAt, horizon.wakeCause) = (now().addingTimeInterval(Self.wakeGrace), "answer")
        }
        return try keep(horizon)
    }

    // MARK: The measure

    func tryMeasure(_ trial: HorizonTrial) async throws -> HorizonTrialResult {
        let measure = try Self.checked(trial.measure)
        return await run(measure, try trial.directory?.nilIfEmpty.map(Self.folder))
    }

    /// Reads the measure now and keeps the number as today's. Nil where there is none to read or
    /// one is being read already.
    @discardableResult
    func takeMeasure(_ id: String) async -> Double? {
        guard let horizon = horizons[id], let measure = horizon.measure, measuring.insert(id).inserted else { return nil }
        tried[id] = now()
        changed()
        let result = await run(measure, horizon.directory)
        measuring.remove(id)
        guard var current = horizons[id], current.measure == measure else { return nil }
        current.measureFailure = result.failure
        if let value = result.value {
            let reading = HorizonReading(at: now(), value: value)
            readings[id] = Self.keeping(reading, in: readings[id] ?? [], calendar: Self.calendar(current))
            if current.start == nil { current.start = value }
        }
        horizons[id] = current
        try? save(id)
        changed()
        return result.value
    }

    /// One reading a day: the latest of a day stands for it.
    static func keeping(_ reading: HorizonReading, in all: [HorizonReading], calendar: Calendar) -> [HorizonReading] {
        var kept = all
        if let last = kept.last, calendar.isDate(last.at, inSameDayAs: reading.at) { kept.removeLast() }
        kept.append(reading)
        return Array(kept.suffix(readingsKept))
    }

    // MARK: The clock

    func tick() async {
        for id in horizons.keys.sorted() {
            await settleIfStill(id)
            await wakeIfDue(id)
            await sayWhatWaited(id)
        }
    }

    private func wakeIfDue(_ id: String) async {
        guard let horizon = horizons[id], horizon.state == "active", running(id) == nil, !starting.contains(id) else { return }
        let moment = now()
        if let wakeAt = horizon.wakeAt, wakeAt <= moment {
            begin(id, cause: horizon.wakeCause ?? "person")
        } else if let by = horizon.by, by <= moment {
            begin(id, cause: "date")
        } else if let next = horizon.next, next <= moment {
            begin(id, cause: "clock")
        } else if horizon.measure != nil, !measuring.contains(id), needsReading(horizon, at: moment) {
            Task { await self.readForTheDay(id) }
        }
    }

    /// A number is read once a day at the hour the horizon wakes, so the line has every day on it
    /// even where rounds are a week apart.
    private func needsReading(_ horizon: Horizon, at moment: Date) -> Bool {
        let calendar = Self.calendar(horizon)
        let hour = horizon.rule.kind == "hours" ? 9 : horizon.rule.hour ?? 9
        guard calendar.component(.hour, from: moment) >= hour else { return false }
        if let last = tried[horizon.id], moment.timeIntervalSince(last) < Self.retryAfter { return false }
        guard let last = readings[horizon.id]?.last else { return true }
        return !calendar.isDate(last.at, inSameDayAs: moment)
    }

    /// Reads today's number, and wakes a round to check it where it meets the target. Once a week at
    /// most, so a target that does not hold is not checked every day.
    private func readForTheDay(_ id: String) async {
        guard let value = await takeMeasure(id), var horizon = horizons[id], let target = horizon.target,
            horizon.measure?.meets(target, with: value) == true, horizon.state == "active", horizon.wakeAt == nil,
            rounds[id]?.contains(where: { $0.cause == "target" && now().timeIntervalSince($0.startedAt) < 7 * 86_400 }) != true
        else { return }
        (horizon.wakeAt, horizon.wakeCause) = (now(), "target")
        _ = try? keep(horizon)
    }

    private func begin(_ id: String, cause: String) {
        starting.insert(id)
        Task {
            await self.startRound(id, cause: cause)
            self.starting.remove(id)
            self.changed()
        }
    }

    /// Reads the measure, writes the brief and begins the round's conversation.
    func startRound(_ id: String, cause: String) async {
        let value = await takeMeasure(id) ?? readings[id]?.last?.value
        guard var horizon = horizons[id], running(id) == nil else { return }
        let moment = now()
        let number = (rounds[id]?.first?.number ?? 0) + 1
        let notes = horizon.notes.filter { $0.readIn == nil }
        let answers = horizon.asks.filter { !$0.isOpen && $0.readIn == nil }
        let prompt = HorizonBrief.text(
            HorizonBrief.Inputs(
                horizon: horizon, number: number, cause: cause, readings: readings[id] ?? [], rounds: rounds[id] ?? [],
                notes: notes, answers: answers, notebookPath: notebookURL(id).path,
                notebook: (try? String(contentsOf: notebookURL(id), encoding: .utf8)) ?? "", now: moment))
        for index in horizon.notes.indices where horizon.notes[index].readIn == nil { horizon.notes[index].readIn = number }
        for index in horizon.asks.indices where !horizon.asks[index].isOpen && horizon.asks[index].readIn == nil {
            horizon.asks[index].readIn = number
        }
        horizon.notes = Array(horizon.notes.suffix(Self.asksKept))
        horizon.asks = horizon.openAsks + horizon.asks.filter { !$0.isOpen }.suffix(Self.asksKept)
        (horizon.wakeAt, horizon.wakeCause) = (nil, nil)
        horizon.next = horizon.rule.next(after: moment, calendar: Self.calendar(horizon))
        let round = HorizonRound(number: number, cause: cause, startedAt: moment, outcome: "running", value: value)
        horizons[id] = horizon
        rounds[id] = Array(([round] + (rounds[id] ?? [])).prefix(Self.roundsKept))
        try? save(id)
        let session = await floor.begin(
            horizon, number: number, display: "Round \(number) of \(horizon.name)", prompt: prompt)
        guard let session else {
            await settle(id, number: number, report: nil, answer: "", failure: Self.unseated)
            return
        }
        guard let index = rounds[id]?.firstIndex(where: { $0.number == number }) else { return }
        rounds[id]?[index].sessionID = session
        try? save(id)
        changed()
    }

    private static let unseated = "The round's conversation could not be made."

    // MARK: How a round ends

    /// A turn ended somewhere on this machine. One that carries a report ends its round at once;
    /// any other waits to see whether the conversation goes on by itself.
    func turnEnded(_ sessionID: String, _ note: TurnEndNote) async {
        guard let (id, number) = owner(of: sessionID) else { return }
        endings[sessionID] = note
        if note.failure == nil, !note.stopped, let report = HorizonReport.read(note.answer) {
            await settle(id, number: number, report: report, answer: note.answer, failure: nil)
        }
    }

    private func settleIfStill(_ id: String) async {
        guard let round = running(id) else { return }
        guard let session = round.sessionID else {
            if !starting.contains(id) {
                await settle(id, number: round.number, report: nil, answer: "", failure: Self.unseated)
            }
            return
        }
        let moment = now()
        if await floor.isWorking(session) {
            still[session] = nil
            guard moment.timeIntervalSince(round.startedAt) > Self.longestRound else { return }
            await settle(id, number: round.number, report: nil, answer: "", failure: "It was still at work after 12 hours.")
            return
        }
        guard let since = still[session] else {
            still[session] = moment
            return
        }
        guard moment.timeIntervalSince(since) >= Self.stillFor else { return }
        let ending = endings[session]
        let said = await floor.answer(session)
        let answer = ending?.answer.nilIfEmpty ?? said ?? ""
        let report = HorizonReport.read(answer)
        var failure: String?
        if report == nil {
            if ending?.stopped == true { failure = "It was stopped." }
            if let why = ending?.failure { failure = why.nilIfEmpty ?? "The agent stopped with an error." }
            if failure == nil, answer.isEmpty { failure = "It ended without a word." }
        }
        await settle(id, number: round.number, report: report, answer: answer, failure: failure)
    }

    private func settle(
        _ id: String, number: Int, report: HorizonReport?, answer: String, failure: String?
    ) async {
        guard var horizon = horizons[id], let index = rounds[id]?.firstIndex(where: { $0.number == number }),
            var round = rounds[id]?[index], round.outcome == "running"
        else { return }
        let moment = now()
        round.endedAt = moment
        if let report {
            round.outcome = report.isQuiet ? "quiet" : "reported"
            round.headline = report.isQuiet ? nil : report.headline
            round.did = report.did.isEmpty ? nil : report.did
            round.learned = report.learned.isEmpty ? nil : report.learned
            round.next = report.next
            take(report, into: &horizon, round: round.number, at: moment)
        } else if let failure {
            (round.outcome, round.failure) = ("failed", String(failure.prefix(400)))
        } else {
            (round.outcome, round.headline) = ("reported", HorizonReport.fallback(answer))
        }
        close(&horizon, after: round, reached: report?.reached == true, earlier: Array(rounds[id]?.dropFirst(index + 1) ?? []), at: moment)
        if round.outcome != "quiet" || horizon.state != horizons[id]?.state { round.told = false }
        rounds[id]?[index] = round
        horizons[id] = horizon
        if let session = round.sessionID { (still[session], endings[session]) = (nil, nil) }
        try? save(id)
        changed()
        await sayWhatWaited(id)
        if round.outcome == "reported", horizon.state == "active", horizon.measure != nil {
            Task { await self.readForTheDay(id) }
        }
    }

    /// Puts a report's questions beside the open ones, each once, and lets go of those it withdrew.
    private func take(_ report: HorizonReport, into horizon: inout Horizon, round: Int, at moment: Date) {
        horizon.asks.removeAll { $0.isOpen && report.withdrawn.contains($0.id) }
        var highest = horizon.asks.compactMap { Int($0.id.dropFirst()) }.max() ?? 0
        for asked in report.asks where !horizon.openAsks.contains(where: { $0.text == asked.text }) {
            highest += 1
            horizon.asks.append(
                HorizonAsk(id: "q\(highest)", round: round, text: asked.text, choices: asked.choices, askedAt: moment))
        }
    }

    /// What a finished round means for the horizon: the goal is reached, its date has passed, or
    /// rounds keep failing and it stops trying until somebody looks.
    private func close(
        _ horizon: inout Horizon, after round: HorizonRound, reached: Bool, earlier: [HorizonRound], at moment: Date
    ) {
        guard horizon.state == "active" else { return }
        if reached {
            horizon.state = "reached"
        } else if round.cause == "date" {
            horizon.state = "ended"
        } else if round.outcome == "failed",
            earlier.prefix(Self.failuresBeforePause - 1).filter({ $0.outcome == "failed" }).count == Self.failuresBeforePause - 1
        {
            horizon.state = "paused"
        } else {
            return
        }
        horizon.stateAt = moment
        (horizon.next, horizon.wakeAt, horizon.wakeCause) = (nil, nil, nil)
    }

    /// Tells the devices of rounds they have not heard of, while it is day where the person is.
    private func sayWhatWaited(_ id: String) async {
        guard let horizon = horizons[id], let tell, let index = rounds[id]?.firstIndex(where: { $0.told == false }),
            Self.awakeHours.contains(Self.calendar(horizon).component(.hour, from: now())), let round = rounds[id]?[index]
        else { return }
        for each in rounds[id]?.indices ?? 0..<0 where rounds[id]?[each].told == false { rounds[id]?[each].told = true }
        try? save(id)
        await tell(horizon, round)
    }

    private func running(_ id: String) -> HorizonRound? { rounds[id]?.first { $0.outcome == "running" } }

    private func owner(of sessionID: String) -> (String, Int)? {
        for (id, all) in rounds {
            if let round = all.first(where: { $0.sessionID == sessionID && $0.outcome == "running" }) { return (id, round.number) }
        }
        return nil
    }

    // MARK: Files

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id) }
    private func notebookURL(_ id: String) -> URL { folder(id).appendingPathComponent("notebook.md") }

    private func keep(_ horizon: Horizon) throws -> HorizonView {
        var changedHorizon = horizon
        changedHorizon.updatedAt = now()
        horizons[horizon.id] = changedHorizon
        try save(horizon.id)
        changed()
        return view(changedHorizon)
    }

    private func save(_ id: String) throws {
        guard let horizon = horizons[id] else { return }
        let folder = folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try AgentJSON.encoder.encode(horizon).write(to: folder.appendingPathComponent("horizon.json"), options: .atomic)
        try AgentJSON.encoder.encode(rounds[id] ?? []).write(to: folder.appendingPathComponent("rounds.json"), options: .atomic)
        try AgentJSON.encoder.encode(readings[id] ?? []).write(to: folder.appendingPathComponent("readings.json"), options: .atomic)
    }

    private func changed() { onChange?() }

    private static func load<Value: Decodable>(_ url: URL) -> Value? {
        (try? Data(contentsOf: url)).flatMap { try? AgentJSON.decoder.decode(Value.self, from: $0) }
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func calendar(_ horizon: Horizon) -> Calendar {
        Scheduler.calendar(TimeZone(identifier: horizon.timeZone) ?? .current)
    }

    private static func folder(_ path: String) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HorizonError.invalid("The folder \(path) is not on this machine.")
        }
        return expanded
    }

    private static func checked(_ measure: HorizonMeasure) throws -> HorizonMeasure {
        var kept = measure
        kept.command = measure.command.trimmingCharacters(in: .whitespacesAndNewlines)
        kept.pattern = measure.pattern?.nilIfEmpty
        kept.label = measure.label?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        kept.unit = measure.unit?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard !kept.command.isEmpty else { throw HorizonError.invalid("The measure needs a command that prints a number.") }
        if let pattern = kept.pattern, (try? NSRegularExpression(pattern: pattern)) == nil {
            throw HorizonError.invalid("The measure's pattern is not a regular expression this machine reads.")
        }
        if let timeout = kept.timeout, !(5...3_600).contains(timeout) {
            throw HorizonError.invalid("The measure may run for between 5 seconds and an hour.")
        }
        return kept
    }

    /// A short name out of the goal's first words.
    static func name(from goal: String) -> String {
        let line = goal.split(whereSeparator: \.isNewline).first.map(String.init) ?? goal
        guard line.count > 48 else { return line }
        let words = line.prefix(48).split(separator: " ").dropLast().joined(separator: " ")
        return words.isEmpty ? String(line.prefix(48)) : words
    }
}

/// Reads a horizon's number: runs its command and takes the number out of what it printed.
enum HorizonMeter {
    static func read(_ measure: HorizonMeasure, fallback: String?) async -> HorizonTrialResult {
        let directory = (measure.directory?.nilIfEmpty ?? fallback).map { ($0 as NSString).expandingTildeInPath }
        let result = await CommandRunner.shell(
            measure.command, directory: directory, timeout: TimeInterval(measure.timeout ?? HorizonMeasure.defaultTimeout))
        return verdict(measure, result)
    }

    static func verdict(_ measure: HorizonMeasure, _ result: CommandResult) -> HorizonTrialResult {
        var verdict = HorizonTrialResult(seconds: (result.seconds * 10).rounded() / 10)
        let said = CommandRunner.tail(result.output)
        if result.timedOut {
            verdict.failure = "The command took too long."
        } else if !result.launched || result.exitCode != 0 {
            verdict.failure = said.nilIfEmpty.map { String($0.suffix(300)) } ?? "The command failed."
        } else {
            verdict.value = GuardRunner.value(
                of: GuardMetric(pattern: measure.pattern ?? HorizonMeasure.anyNumber), in: result.output)
            if verdict.value == nil { verdict.failure = "The command printed no number." }
        }
        verdict.output = said.nilIfEmpty
        return verdict
    }
}
