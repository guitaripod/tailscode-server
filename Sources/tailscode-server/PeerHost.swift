import Foundation

/// Who asked for a conversation, when a lead model on some bridge did. Added to, never renamed.
struct AskedBy: Codable, Sendable, Equatable {
    var machine: String
    var sessionID: String
    var title: String
    var model: String
    var run: String
}

/// The runs other conversations ask of this bridge, wherever their lead runs. Each is an ordinary
/// conversation here, started in a copy of the lead's project made for it, followed until its turns
/// end, and reduced then to what the lead needs: the answer, the change as a patch, and what it
/// cost. The copy goes as soon as the run settles; a message to a settled run makes it again.
actor PeerHost {
    struct HostRun: Codable, Sendable {
        var id: String
        var leadSession: String
        var leadRun: String
        var sessionID: String
        var role: PeerRole
        var root: String?
        var worktree: String?
        var head: String?
        var baseDiffs: [String]
        var base: String?
        var directory: String
        var state: PeerRunState
        var answer: String?
        /// What it said after its last step, where the answer also holds what it said on the way.
        var closing: String? = nil
        var files: PatchFiles?
        var failure: String?
        var refusal: ModelRefusal? = nil
        var startedAt: Date
        var settledAt: Date?
        var stopRequested: Bool
        var version: Int
        /// The run is a question to a conversation that was already here, which other runs and the
        /// person use too, so its session id names more than this run.
        var chat: Bool? = nil

        /// The question's place in the queue of the chat it is asked in.
        var item: String { "ask-" + id }
    }

    private let store: SessionStore
    private let folder: URL
    private let home: String
    private var runs: [String: HostRun] = [:]
    private var bySession: [String: String] = [:]
    private var last: [String: PeerRunReport] = [:]
    private var checkouts: [String: (root: String?, at: Date)] = [:]
    private var modelCheck: (@Sendable (String) async -> (runs: Bool?, agent: String))?
    private var machine = "this machine"
    private var door: ConversationDoor?
    private var waitsOnOthers: (@Sendable (String) async -> Bool)?
    private var quietSince: [String: Date] = [:]

    static let settledKeep: TimeInterval = 7 * 24 * 3600
    /// How long a chat must have been idle before a question in it counts as answered when nobody
    /// said its turn ended.
    static let quietGrace: TimeInterval = 3

    /// A run's approvals wait on its card in the lead's chat for the person, never answered here on
    /// their behalf.
    static let features = [SessionStore.clientFeaturePermissions]

    init(store: SessionStore, stateDirectory: URL, home: String) {
        self.store = store
        folder = stateDirectory.appendingPathComponent("peers")
        self.home = home
        try? FileManager.default.createDirectory(
            at: folder.appendingPathComponent("patches"), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: folder.appendingPathComponent("host-runs.json")),
            let saved = try? JSONCoding.decoder.decode([HostRun].self, from: data)
        {
            let cutoff = Date().addingTimeInterval(-Self.settledKeep)
            for run in saved {
                guard (run.settledAt ?? Date()) > cutoff else {
                    try? FileManager.default.removeItem(
                        at: folder.appendingPathComponent("patches").appendingPathComponent("\(run.id).patch"))
                    continue
                }
                runs[run.id] = run
                if run.chat != true { bySession[run.sessionID] = run.id }
            }
        }
    }

    private func persist() {
        let list = runs.values.sorted { $0.startedAt < $1.startedAt }
        guard let data = try? JSONCoding.encoder.encode(list) else { return }
        try? data.write(to: folder.appendingPathComponent("host-runs.json"), options: .atomic)
    }

    private func patchURL(_ id: String) -> URL {
        folder.appendingPathComponent("patches").appendingPathComponent("\(id).patch")
    }

    func runID(forSession session: String) -> String? { bySession[session] }

    func owns(_ id: String, lead: String) -> Bool { runs[id]?.leadSession == lead }

    /// How a start learns whether this machine's agent runs the model it names, and the agent's
    /// name, so a model it does not run is refused at once instead of the agent's default
    /// answering in its place.
    func attach(machine: String, models: @escaping @Sendable (String) async -> (runs: Bool?, agent: String)) {
        self.machine = machine
        modelCheck = models
    }

    /// How questions reach the conversations already here, and how the host learns that a chat it
    /// asked has itself asked others and will speak again when they answer.
    func attach(door: ConversationDoor, waitsOnOthers: @escaping @Sendable (String) async -> Bool) {
        self.door = door
        self.waitsOnOthers = waitsOnOthers
    }

    /// Starts a run: finds or is handed the project, makes the copy, opens the conversation and
    /// sends the task.
    func start(_ request: PeerHostStart) async -> Result<PeerRunReport, PeerFailure> {
        if let chat = request.chat { return await ask(request, chat: chat) }
        if let check = await modelCheck?(request.model), check.runs == false {
            let model = SessionStore.agentModel(inModel: request.model) ?? request.model
            return .failure(.words(ModelRefusal.unknownModel(model, agent: check.agent, machine: machine).words))
        }
        let id = UUID().uuidString.lowercased()
        let scratch = folder.appendingPathComponent("scratch")
        var root: String?
        if let given = request.folder {
            root = PeerTree.root(of: given)
        } else if let remote = request.remote {
            root = await checkout(for: remote)
        }
        var directory: String
        var worktree: String?
        var base: String?
        if let root, let head = request.head {
            let path = folder.appendingPathComponent("runs").appendingPathComponent(id).path
            let prepared = await Self.detached {
                PeerTree.prepare(
                    root: root, path: path, head: head, bundle: request.bundle,
                    baseDiffs: request.baseDiffs ?? [], extraDiffs: request.extraDiffs ?? [], scratch: scratch)
            }
            switch prepared {
            case .failure(let failure): return .failure(failure)
            case .success(let tree):
                base = tree
                worktree = path
                directory = path
            }
        } else if let given = request.folder, FileManager.default.fileExists(atPath: given) {
            directory = given
        } else {
            let empty = folder.appendingPathComponent("runs").appendingPathComponent(id)
            try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            worktree = empty.path
            directory = empty.path
        }
        let title = request.title.flatMap { $0.isEmpty ? nil : $0 } ?? Self.title(from: request.task)
        let sessionID = await store.createPeerSession(
            title: title, directory: directory, model: request.model, effort: request.level,
            askedBy: AskedBy(
                machine: request.lead.machine, sessionID: request.lead.session, title: request.lead.title,
                model: request.lead.model, run: request.run),
            readOnly: request.role != .work, permissionMode: request.permissionMode)
        let run = HostRun(
            id: id, leadSession: request.lead.session, leadRun: request.run, sessionID: sessionID,
            role: request.role, root: root, worktree: worktree, head: request.head,
            baseDiffs: request.baseDiffs ?? [], base: base, directory: directory, state: .working,
            startedAt: Date(), stopRequested: false, version: 1)
        runs[id] = run
        bySession[sessionID] = id
        persist()
        let text = request.speaks == true
            ? request.task
            : Self.header(request, folder: directory, carried: worktree != nil && base != nil) + "\n\n" + request.task
        switch await store.send(
            sessionID, request: SendRequest(text: text, model: request.model, effort: request.level),
            features: Self.features)
        {
        case .unknownSession:
            return .failure(.words("The run's conversation could not be opened."))
        default:
            break
        }
        return .success(await report(id) ?? Self.placeholder(run))
    }

    /// Puts a question into a conversation that is already here, as its next turn, or behind the one
    /// it is on. The person's own state in it is never spent on another chat's question: one that
    /// waits on their answer, that they stopped with messages waiting, or that they wound back and
    /// have not gone on from says so instead.
    private func ask(_ request: PeerHostStart, chat: String) async -> Result<PeerRunReport, PeerFailure> {
        guard chat != request.lead.session else { return .failure(.words("A chat cannot ask itself.")) }
        guard let door, await door.adopt(chat), let session = await store.open(chat) else {
            return .failure(.words("That chat is not on \(machine) any more."))
        }
        guard await !door.isAtWorkElsewhere(chat) else {
            return .failure(.words("Somebody is working in that chat at a terminal on \(machine) right now, so a question cannot reach it. chat_read still reads it."))
        }
        let queue = await store.queueSnapshot(chat)
        guard !queue.paused || queue.queue.isEmpty else {
            return .failure(.words("The person stopped that chat and has messages waiting in it, so a question would start it again. chat_read still reads it."))
        }
        guard session.revert == nil else {
            return .failure(.words("The person has wound that chat back and not gone on from there, so a question would settle it for them. chat_read still reads it."))
        }
        if await !store.isWorking(chat), let last = session.messages.last(where: { $0.role == .assistant }),
            session.messages.last?.id == last.id, let question = PeerChatAsk.question(in: last)
        {
            return .failure(.words("That chat waits for the person to answer a question: \(question.text) chat_read still reads it."))
        }
        let run = HostRun(
            id: UUID().uuidString.lowercased(), leadSession: request.lead.session, leadRun: request.run,
            sessionID: chat, role: .ask, baseDiffs: [], directory: session.directory ?? home, state: .working,
            startedAt: Date(), stopRequested: false, version: 1, chat: true)
        runs[run.id] = run
        persist()
        let text = PeerChatAsk.header(request) + "\n\n" + request.task
        guard case .accepted = await store.enqueue(chat, request: EnqueueRequest(id: run.item, text: text)) else {
            runs[run.id] = nil
            persist()
            return .failure(.words("The question could not be put into that chat."))
        }
        return .success(await report(run.id) ?? Self.placeholder(run))
    }

    /// Whether the conversation `asker` waits for an answer from `chat` here, so `chat` asking it
    /// back would have each wait for the other.
    func isAsking(_ asker: String, chat: String) -> Bool {
        runs.values.contains {
            $0.chat == true && !$0.state.isSettled && $0.leadSession == asker && $0.sessionID == chat
        }
    }

    /// A page of a conversation here for another conversation's agent. Nil when it is not here.
    func chatPage(_ chat: String, before: Int?) async -> String? {
        guard let door, let session = await door.read(chat) else { return nil }
        let live = await store.liveTurnMessage(chat)
        let elsewhere = await door.isAtWorkElsewhere(chat)
        let working = await store.isWorking(chat)
        let asks = await store.heldPermissions(chat)
        let question = working ? nil : session.messages.last.flatMap(PeerChatAsk.question(in:))?.text
        let standing = PeerChatPage.Standing(
            working: working || elsewhere, step: live.flatMap { PeerProgress.read($0).step },
            waitsFor: asks.first?.title ?? question)
        let machine = self.machine
        return await Self.detached {
            PeerChatPage.text(session, machine: machine, standing: standing, before: before)
        }
    }

    private func place(of run: HostRun) async -> PeerChatAsk.Place {
        let queued = await store.queueSnapshot(run.sessionID).queue.contains { $0.id == run.item }
        let messages = queued ? [] : await store.open(run.sessionID) == nil ? [] : await store.moment(of: run.sessionID)?.messages ?? []
        return PeerChatAsk.place(queued: queued, messages: messages, run: run.leadRun, lead: run.leadSession)
    }

    /// Nothing more is coming in the conversation by itself: no turn, no background work, no queue
    /// about to go on, and nothing it asked of others that will wake it.
    private func isQuiet(_ session: String) async -> Bool {
        if await store.isWorking(session) { return false }
        return await waitsOnOthers?(session) != true
    }

    /// The report of a question to a chat, read from the chat: where it waits, what is being done
    /// for it, what the person is asked over it. Settles it once its answer is whole, for the
    /// endings no turn reports: a queue somebody emptied, a chat somebody deleted, one the person
    /// went on with.
    private func chatReport(_ id: String) async -> PeerRunReport? {
        guard let run = runs[id] else { return nil }
        let place = await place(of: run)
        if !run.state.isSettled { await settleIfAnswered(id, place: place) }
        guard let run = runs[id] else { return nil }
        var reading = PeerRunReport(
            id: run.id, version: run.version, state: run.state, sessionID: run.sessionID,
            folder: run.directory, startedAt: run.startedAt, settledAt: run.settledAt)
        reading.answer = run.answer
        reading.failure = run.failure
        reading.refusal = run.refusal
        guard case .answered(let span, let closed) = place else {
            if !run.state.isSettled { reading.state = .waitingForTurn }
            return reading
        }
        let costs = span.compactMap(\.costUSD)
        reading.spendUSD = costs.isEmpty ? nil : costs.reduce(0, +)
        let tokens = span.compactMap(\.usage).map(\.total).reduce(0, +)
        reading.tokens = tokens > 0 ? tokens : nil
        reading.ran = span.last(where: { $0.model != nil })?.model
        guard !run.state.isSettled, !closed else { return reading }
        let held = await store.heldPermissions(run.sessionID).map { PeerAsk(id: $0.id, title: $0.title, tool: $0.tool) }
        let asked = await store.isWorking(run.sessionID) ? nil : span.last.flatMap(PeerChatAsk.question(in:))
        let asks = held + (asked.map { [PeerAsk(id: $0.id, title: $0.text, tool: nil, question: true)] } ?? [])
        reading.state = asks.isEmpty ? .working : .waitsForPerson
        reading.asks = asks.isEmpty ? nil : asks
        if let live = await store.liveTurnMessage(run.sessionID) {
            let progress = PeerProgress.read(live)
            reading.step = progress.step
            reading.todosDone = progress.done
            reading.todosTotal = progress.total
        }
        return reading
    }

    private func settleIfAnswered(_ id: String, place: PeerChatAsk.Place) async {
        switch place {
        case .waiting:
            quietSince[id] = nil
        case .gone:
            await settleAsk(id, span: [], failure: nil, stopped: true, words: "The question was taken out of the chat before it was answered.")
        case .answered(let span, let closed):
            guard let run = runs[id] else { return }
            if closed, !PeerChatAsk.answer(in: span).isEmpty {
                await settleAsk(id, span: span, failure: nil, stopped: false, words: nil)
                return
            }
            let over = closed ? true : await isQuiet(run.sessionID)
            guard over, span.last.flatMap(PeerChatAsk.question(in:)) == nil,
                await store.record(run.sessionID)?.interruption == nil
            else {
                quietSince[id] = nil
                return
            }
            let since = quietSince[id] ?? Date()
            quietSince[id] = since
            if Date().timeIntervalSince(since) >= Self.quietGrace {
                await settleAsk(id, span: span, failure: nil, stopped: false, words: nil)
            }
        }
    }

    /// A turn ended in a conversation questions were put into. The one it answered settles with how
    /// it ended, and one that is still waiting, or whose turn has only begun, goes on.
    private func askedTurnEnded(_ sessionID: String, note: TurnEndNote) async {
        for run in runs.values where run.chat == true && run.sessionID == sessionID && !run.state.isSettled {
            guard case .answered(let span, let closed) = await place(of: run) else { continue }
            let untold = PeerChatAsk.answer(in: span).isEmpty
            if !closed {
                guard await isQuiet(sessionID), span.last.flatMap(PeerChatAsk.question(in:)) == nil else { continue }
            }
            let ours = !closed || untold
            await settleAsk(
                run.id, span: span, failure: ours ? note.failure : nil, stopped: ours && note.stopped,
                words: ours && note.stopped && !run.stopRequested ? "The person stopped it there." : nil)
        }
    }

    private func settleAsk(_ id: String, span: [Message], failure: String?, stopped: Bool, words: String?) async {
        guard var run = runs[id], !run.state.isSettled else { return }
        let answer = PeerChatAsk.answer(in: span)
        run.answer = answer.isEmpty ? nil : answer
        if run.stopRequested || stopped {
            run.state = .stopped
            run.failure = words
        } else if let failure {
            run.state = .failed
            run.refusal = await refusal(failure, session: run.sessionID)
            run.failure = run.refusal?.words ?? (failure.isEmpty ? "The turn ended in an error." : failure)
        } else if let refused = PeerAnswer.providerFailure(answer) {
            run.state = .failed
            run.refusal = await refusal(refused, session: run.sessionID)
            run.failure = run.refusal?.words ?? refused
        } else if answer.isEmpty {
            run.state = .failed
            run.failure = "The chat ended its turn without an answer."
        } else {
            run.state = .done
        }
        guard runs[id]?.state.isSettled == false else { return }
        run.settledAt = Date()
        run.version = (runs[id]?.version ?? run.version) + 1
        runs[id] = run
        quietSince[id] = nil
        persist()
        if run.stopRequested { _ = await store.resumeQueue(run.sessionID) }
    }

    /// Takes a question back: out of the chat's queue while it waits, or by ending the turn that
    /// answers it. A turn the person started there is never touched, and what they have waiting
    /// behind it goes on once the question's turn has ended.
    private func withdraw(_ run: HostRun) async {
        _ = await store.cancelQueued(run.sessionID, itemID: run.item)
        if case .answered(let span, let closed) = await place(of: run) {
            if !closed, await store.hasQueuedOrRunningTurn(run.sessionID) {
                _ = await store.abortTurn(run.sessionID)
                return
            }
            await settleAsk(run.id, span: span, failure: nil, stopped: true, words: nil)
        } else {
            await settleAsk(run.id, span: [], failure: nil, stopped: true, words: nil)
        }
    }

    static func title(from task: String) -> String {
        let line = task.split(separator: "\n").first.map(String.init) ?? task
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 40 ? String(trimmed.prefix(39)) + "…" : trimmed
    }

    /// The words the peer reads above its task. The tag is folded by every installed app, added to
    /// and never renamed.
    static func header(_ request: PeerHostStart, folder: String, carried: Bool) -> String {
        let lead = PeerRoster.escaped(request.lead.model)
        var lines = [
            "<peer-task lead=\"\(lead)\" chat=\"\(PeerRoster.escaped(request.lead.title))\" machine=\"\(PeerRoster.escaped(request.lead.machine))\" role=\"\(request.role.rawValue)\" run=\"\(PeerRoster.escaped(request.run))\">"
        ]
        var body = "You are working for another model, \(lead), which leads the chat \"\(request.lead.title)\" on \(request.lead.machine) and hands you this task."
        switch request.role {
        case .work:
            body += carried
                ? " Your folder, \(folder), is a copy of the lead's project made for this task, uncommitted changes included. What you change in it goes back to the lead as a patch: change files only there, and do not commit."
                : " Your folder is \(folder). Do not commit."
            body += " When you are done, say in a few sentences what you changed and what is true now."
        case .ask:
            body += " Your folder is \(folder). Do not change any file: read, run what you need to, and answer."
        case .check:
            body += " You are checking a change another model made. In your folder, \(folder), `git diff` shows exactly that change on top of the lead's tree. Do not change any file. Read the change, run what proves or disproves it where you can, and say what is wrong, with file and line. End your answer with one line, exactly one of: VERDICT: pass, VERDICT: concerns, VERDICT: fail."
        }
        lines.append(body)
        lines.append("</peer-task>")
        return lines.joined(separator: "\n")
    }

    static func placeholder(_ run: HostRun) -> PeerRunReport {
        PeerRunReport(
            id: run.id, version: run.version, state: run.state, sessionID: run.sessionID, folder: run.directory,
            startedAt: run.startedAt)
    }

    /// The run as it stands, read from its conversation now. The version moves whenever anything a
    /// reader would draw differs from the last reading.
    func report(_ id: String) async -> PeerRunReport? {
        guard let held = runs[id] else { return nil }
        if held.chat == true {
            guard let reading = await chatReport(id) else { return nil }
            return versioned(reading)
        }
        let run = held
        let session = await store.open(run.sessionID)
        let live = await store.liveTurnMessage(run.sessionID)
        let asks = run.state.isSettled ? [] : await store.heldPermissions(run.sessionID)
        var reading = PeerRunReport(
            id: run.id, version: run.version, state: run.state, sessionID: run.sessionID,
            folder: run.directory, startedAt: run.startedAt, settledAt: run.settledAt)
        if !run.state.isSettled {
            reading.state = asks.isEmpty ? .working : .waitsForPerson
            reading.asks = asks.isEmpty ? nil : asks.map { PeerAsk(id: $0.id, title: $0.title, tool: $0.tool) }
            if let live {
                let progress = PeerProgress.read(live)
                reading.step = progress.step
                reading.todosDone = progress.done
                reading.todosTotal = progress.total
            }
        }
        if let session {
            let spent = session.messages.filter { $0.role == .assistant && $0.createdAt >= run.startedAt }
            let cost = spent.compactMap(\.costUSD).reduce(0, +)
            reading.spendUSD = spent.contains { $0.costUSD != nil } ? cost : nil
            let tokens = spent.compactMap(\.usage).map(\.total).reduce(0, +)
            reading.tokens = tokens > 0 ? tokens : nil
            reading.ran = spent.last(where: { $0.model != nil })?.model
        }
        reading.answer = run.answer
        reading.closing = run.closing
        reading.files = run.files
        reading.failure = run.failure
        reading.refusal = run.refusal
        return versioned(reading)
    }

    /// The reading under the run's version, which moves when the reading differs from the last.
    private func versioned(_ reading: PeerRunReport) -> PeerRunReport {
        let id = reading.id
        var kept = reading
        kept.version = 0
        if let previous = last[id], previous != kept { runs[id]?.version += 1 }
        last[id] = kept
        var answered = reading
        answered.version = runs[id]?.version ?? reading.version
        return answered
    }

    /// The report once it has moved past `after`, or as it stands when `wait` runs out.
    func report(_ id: String, after: Int, wait: TimeInterval) async -> PeerRunReport? {
        let deadline = Date().addingTimeInterval(min(max(wait, 0), 55))
        while true {
            guard let reading = await report(id) else { return nil }
            if reading.version > after || Date() >= deadline { return reading }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// The run's conversation as text, thirty messages a page from `from`: what was said, and each
    /// tool call as one line. Reasoning stays out.
    func transcript(_ id: String, from: Int) async -> String? {
        guard let run = runs[id], let session = await store.open(run.sessionID) else { return nil }
        let messages = run.chat == true ? await messages(id) ?? [] : session.messages
        let start = min(max(from, 0), messages.count)
        let end = min(start + 30, messages.count)
        var lines = ["Messages \(start + 1)–\(end) of \(messages.count) in \(run.leadRun)'s conversation."]
        for index in start..<end {
            let message = messages[index]
            let who = message.role == .user ? (index == 0 ? "Task" : "Said to it") : "It"
            var parts: [String] = []
            for part in message.parts {
                switch part {
                case .text(let text) where !text.isEmpty: parts.append(text)
                case .tool(let call): parts.append("[\(PeerProgress.describe(call))]")
                default: continue
                }
            }
            guard !parts.isEmpty else { continue }
            lines.append("\(who): " + parts.joined(separator: "\n"))
        }
        if end < messages.count { lines.append("More from \(end).") }
        return lines.joined(separator: "\n\n")
    }

    /// The run's conversation as a client draws it, for the steps on the lead's card. The turn
    /// still streaming rides at the end, as it does on the conversation itself, so a step shows
    /// the moment the peer takes it rather than when its turn is saved.
    func messages(_ id: String) async -> [Message]? {
        guard let run = runs[id], await store.open(run.sessionID) != nil else { return nil }
        let messages = await store.moment(of: run.sessionID)?.messages
        guard run.chat == true, let messages else { return messages }
        guard case .answered(let span, _) = PeerChatAsk.place(
            queued: false, messages: messages, run: run.leadRun, lead: run.leadSession),
            let asked = messages.last(where: { PeerChatAsk.isTheQuestion($0, run: run.leadRun, lead: run.leadSession) })
        else { return [] }
        return [asked] + span
    }

    func patch(_ id: String) -> String? {
        guard runs[id] != nil, let data = try? Data(contentsOf: patchURL(id)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The lead's next word to a run, in the same conversation. A settled run gets its copy back
    /// first, standing where it was left.
    func message(_ id: String, text: String) async -> Result<PeerRunReport, PeerFailure> {
        guard var run = runs[id] else { return .failure(.words("No such run here.")) }
        guard run.chat != true else { return .failure(.words("That was a question to a chat. Ask it the next one with chat_ask.")) }
        if run.state.isSettled, let root = run.root, let head = run.head, let path = run.worktree,
            !FileManager.default.fileExists(atPath: path)
        {
            let previous = patch(id).map { [$0] } ?? []
            let scratch = folder.appendingPathComponent("scratch")
            let baseDiffs = run.baseDiffs
            let prepared = await Self.detached {
                PeerTree.prepare(
                    root: root, path: path, head: head, bundle: nil, baseDiffs: baseDiffs, extraDiffs: previous,
                    scratch: scratch)
            }
            switch prepared {
            case .failure(let failure): return .failure(failure)
            case .success(let base): run.base = base
            }
        }
        if run.root == nil, let path = run.worktree {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        run.state = .working
        run.answer = nil
        run.closing = nil
        run.failure = nil
        run.settledAt = nil
        run.stopRequested = false
        run.version += 1
        runs[id] = run
        persist()
        _ = await store.send(run.sessionID, request: SendRequest(text: text), features: Self.features)
        return .success(await report(id) ?? Self.placeholder(run))
    }

    func stop(_ id: String) async {
        guard var run = runs[id], !run.state.isSettled else { return }
        run.stopRequested = true
        runs[id] = run
        guard run.chat != true else { return await withdraw(run) }
        _ = await store.abortTurn(run.sessionID)
        if await !store.hasQueuedOrRunningTurn(run.sessionID) {
            await settle(id, answer: nil, failure: nil)
        }
    }

    /// A turn ended in some conversation. When it is a run's and nothing more is coming, the run
    /// settles.
    func turnEnded(_ sessionID: String, note: TurnEndNote) async {
        let asked = runs.values.contains { $0.chat == true && $0.sessionID == sessionID && !$0.state.isSettled }
        let own = bySession[sessionID].flatMap { runs[$0] }.map { !$0.state.isSettled } ?? false
        guard asked || own else { return }
        try? await Task.sleep(for: .milliseconds(300))
        if asked { await askedTurnEnded(sessionID, note: note) }
        guard let id = bySession[sessionID], let run = runs[id], !run.state.isSettled else { return }
        guard await !store.hasQueuedOrRunningTurn(sessionID), await store.backgroundWork(for: sessionID) == nil
        else { return }
        await settle(id, answer: note.answer, failure: note.failure)
    }

    /// The words a run ended on. Its answer is everything it said in the turn, and that opens with
    /// what it was about to look at next, which is no news once it has finished.
    private func closing(of run: HostRun) async -> String? {
        guard let session = await store.open(run.sessionID) else { return nil }
        let words = PeerChatAsk.answer(in: session.messages.filter { $0.createdAt >= run.startedAt })
        return words.isEmpty ? nil : words
    }

    private func settle(_ id: String, answer: String?, failure: String?) async {
        guard var run = runs[id], !run.state.isSettled else { return }
        var files: PatchFiles?
        if run.role == .work, let path = run.worktree, let base = run.base {
            let captured = await Self.detached { PeerTree.capture(path: path, base: base) }
            if let captured {
                try? Data(captured.patch.utf8).write(to: patchURL(id), options: .atomic)
                files = captured.files
            }
        }
        if let path = run.worktree {
            if let root = run.root, run.base != nil {
                await Self.detached { PeerTree.remove(worktree: path, root: root) }
            } else if path.hasPrefix(folder.path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        var text = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty, let session = await store.open(run.sessionID) {
            text = session.messages.last(where: { $0.role == .assistant }).map(SessionStore.plainText) ?? ""
        }
        run.answer = text.isEmpty ? nil : text
        run.closing = await closing(of: run)
        run.files = files
        if run.stopRequested {
            run.state = .stopped
        } else if let failure {
            run.state = .failed
            run.refusal = await refusal(failure, session: run.sessionID)
            run.failure = run.refusal?.words ?? (failure.isEmpty ? "The run ended in an error." : failure)
        } else if (files?.files.isEmpty ?? true), let refused = PeerAnswer.providerFailure(text) {
            run.state = .failed
            run.refusal = await refusal(refused, session: run.sessionID)
            run.failure = run.refusal?.words ?? refused
        } else {
            run.state = .done
        }
        run.settledAt = Date()
        run.version += 1
        runs[id] = run
        persist()
    }

    /// The provider's refusal a failed run's words carry, read against the run's own model.
    private func refusal(_ failure: String, session: String) async -> ModelRefusal? {
        let record = await store.record(session)
        let model = record.flatMap { SessionStore.agentModel(inModel: $0.model) }
        let agent = record?.agentName ?? record?.agent ?? "The agent"
        return ModelRefusal.read(failure, model: model, agent: agent)
    }

    /// The checkout of the repository named by `remote` on this machine: in a folder a
    /// conversation here has used, or under the home folder's `Dev`, or the home folder itself.
    func checkout(for remote: String) async -> String? {
        let wanted = PeerTree.normalizedRemote(remote)
        if let cached = checkouts[wanted], Date().timeIntervalSince(cached.at) < 600 { return cached.root }
        let used = await store.knownDirectories()
        let home = self.home
        let found = await Self.detached { Self.search(wanted: wanted, used: used, home: home) }
        checkouts[wanted] = (found, Date())
        return found
    }

    static func search(wanted: String, used: [String], home: String) -> String? {
        var seen: Set<String> = []
        func matches(_ folder: String) -> String? {
            guard FileManager.default.fileExists(atPath: folder + "/.git") else { return nil }
            guard seen.insert(folder).inserted else { return nil }
            let origin = PeerGit.run(["remote", "get-url", "origin"], in: folder, timeout: 5)
            guard origin.succeeded, PeerTree.normalizedRemote(origin.trimmed) == wanted else { return nil }
            return folder
        }
        for folder in used {
            if let root = PeerTree.root(of: folder), let hit = matches(root) { return hit }
        }
        let skip: Set<String> = ["Library", "node_modules", ".Trash", "Applications", "Pictures", "Music", "Movies"]
        func children(_ folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                .filter { !$0.hasPrefix(".") && !skip.contains($0) }
                .map { folder + "/" + $0 }
                .filter { var isDir: ObjCBool = false; return FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue }
        }
        var layer = [home + "/Dev", home + "/dev", home + "/src", home + "/code"].filter { FileManager.default.fileExists(atPath: $0) }
        for _ in 0..<3 {
            var next: [String] = []
            for folder in layer {
                if let hit = matches(folder) { return hit }
                next += children(folder)
            }
            layer = next
        }
        for folder in children(home) {
            if let hit = matches(folder) { return hit }
        }
        return nil
    }

    static func detached<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }
}

/// What a live turn is doing, in words, from its newest tool call.
enum PeerProgress {
    static func read(_ message: Message) -> (step: String?, done: Int?, total: Int?) {
        var step: String?
        var done: Int?
        var total: Int?
        for part in message.parts.reversed() {
            guard case .tool(let call) = part else { continue }
            if step == nil { step = describe(call) }
            if total == nil, call.name == "TodoWrite" || call.name == "todowrite" {
                let todos = todoCounts(call.input)
                done = todos.done
                total = todos.total
            }
            if step != nil, total != nil { break }
        }
        return (step, done, total)
    }

    static func describe(_ call: ToolCall) -> String {
        let input = (try? JSONSerialization.jsonObject(with: Data(call.input.utf8))) as? [String: Any] ?? [:]
        let path = (input["file_path"] as? String) ?? (input["path"] as? String) ?? (input["filePath"] as? String)
        let name = path.map { ($0 as NSString).lastPathComponent }
        switch call.name.lowercased() {
        case "read", "view": return "Reading \(name ?? "a file")"
        case "edit", "multiedit", "write", "notebookedit", "apply_patch", "patch": return "Editing \(name ?? "files")"
        case "bash", "shell", "exec", "execute":
            let command = (input["command"] as? String) ?? ""
            let first = command.split(separator: "\n").first.map(String.init) ?? command
            return first.isEmpty ? "Running a command" : "Running \(first.prefix(60))"
        case "grep", "glob", "search", "find": return "Searching"
        case "webfetch", "websearch": return "Reading the web"
        case "todowrite": return "Planning"
        case "task", "agent": return "Running a subagent"
        default: return call.name
        }
    }

    static func todoCounts(_ input: String) -> (done: Int?, total: Int?) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(input.utf8))) as? [String: Any],
            let todos = object["todos"] as? [[String: Any]], !todos.isEmpty
        else { return (nil, nil) }
        let done = todos.filter { ($0["status"] as? String) == "completed" }.count
        return (done, todos.count)
    }
}
