import Foundation

/// The lead's side of peer work, one per bridge: every run a conversation here started, wherever
/// it runs, kept in a ledger per conversation, followed to its end, checked when the roster has a
/// checker, and handed back to the lead, by a tool when it asks and by a turn of its own when it
/// is idle. The tools a lead model calls arrive here from its tool server (``PeersMCP``).
actor PeerDesk {
    private let store: SessionStore
    private let host: PeerHost
    private let folder: URL
    private let machine: String
    private var ledgers: [String: [PeerRun]] = [:]
    private var followers: [String: Task<Void, Never>] = [:]
    private var wakes: [String: Task<Void, Never>] = [:]
    private var stoppedByPerson: Set<String> = []
    private var publisher: (@Sendable (String, [SubagentSummary]) async -> Void)?

    static let ledgerLimit = 200
    static let awayLimit: TimeInterval = 600
    static let idleLimit: TimeInterval = 3600
    static let patchLife: TimeInterval = 30 * 86_400
    static let wakeDelay: Duration = .seconds(20)
    /// How long the last answer of a chat waits for its conversation before it wakes it: long
    /// enough for a `peer_wait` to take it, short enough that two chats seem to talk.
    static let answerDelay: Duration = .seconds(3)
    /// How long a question may wait its turn behind what a chat is doing.
    static let turnLimit: TimeInterval = 12 * 3600
    static let answerLimit = 16_000

    init(store: SessionStore, host: PeerHost, stateDirectory: URL, machine: String) {
        self.store = store
        self.host = host
        folder = stateDirectory.appendingPathComponent("peers").appendingPathComponent("lead")
        self.machine = machine
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasSuffix(".json") {
            let session = String(file.dropLast(5))
            if let data = try? Data(contentsOf: folder.appendingPathComponent(file)),
                let runs = try? JSONCoding.decoder.decode([PeerRun].self, from: data)
            {
                ledgers[session] = runs
            }
        }
    }

    func onCards(_ publish: @escaping @Sendable (String, [SubagentSummary]) async -> Void) {
        publisher = publish
    }

    /// Picks up every run that was live when the bridge last stopped, and clears the changes that
    /// settled more than thirty days ago.
    func resume() async {
        let cutoff = Date().addingTimeInterval(-Self.patchLife)
        for (session, runs) in ledgers {
            for run in runs where run.patchBytes != nil && (run.settledAt ?? Date()) < cutoff {
                try? FileManager.default.removeItem(at: patchURL(session, run.id))
                update(session, run.id) { $0.patchBytes = nil }
            }
            for run in runs where !run.state.isSettled && run.speaks == true {
                await resumeGuest(session, run)
            }
            for run in runs where !run.state.isSettled && run.report?.id != nil {
                follow(session, run.id)
            }
            if runs.contains(where: { $0.state.isSettled && !$0.delivered }) { scheduleWake(session) }
        }
    }


    private func persist(_ session: String) {
        var runs = ledgers[session] ?? []
        if runs.count > Self.ledgerLimit {
            let settled = runs.enumerated().filter { $0.element.state.isSettled }.map(\.offset)
            let drop = Set(settled.prefix(runs.count - Self.ledgerLimit))
            for index in drop { try? FileManager.default.removeItem(at: patchURL(session, runs[index].id)) }
            runs = runs.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
            ledgers[session] = runs
        }
        guard let data = try? JSONCoding.encoder.encode(runs) else { return }
        try? data.write(to: folder.appendingPathComponent("\(session).json"), options: .atomic)
    }

    private func patchURL(_ session: String, _ run: String) -> URL {
        folder.appendingPathComponent(session).appendingPathComponent(Self.fileName(run) + ".patch")
    }

    private func baseURL(_ session: String, _ run: String) -> URL {
        folder.appendingPathComponent(session).appendingPathComponent(Self.fileName(run) + ".base.json")
    }

    static func fileName(_ run: String) -> String { run.replacingOccurrences(of: "#", with: "-") }

    private func run(_ session: String, _ id: String) -> PeerRun? {
        ledgers[session]?.first { $0.id == id }
    }

    private func update(_ session: String, _ id: String, _ change: (inout PeerRun) -> Void) {
        guard let index = ledgers[session]?.firstIndex(where: { $0.id == id }) else { return }
        change(&ledgers[session]![index])
        persist(session)
        let summaries = cards(session)
        if let publisher { Task { await publisher(session, summaries) } }
    }

    func runs(of session: String) -> [PeerRun] { ledgers[session] ?? [] }

    /// Every run of a conversation as the cards a client draws, riding as subagents.
    func cards(_ session: String) -> [SubagentSummary] {
        (ledgers[session] ?? []).map { run in
            let report = run.report
            var summary = SubagentSummary(
                id: "peer:" + run.id, title: run.name, agentType: "peer", toolUseID: nil,
                updatedAt: report?.settledAt ?? Date(), active: !run.state.isSettled,
                completed: run.state == .done)
            summary.startedAt = run.startedAt
            summary.currentTool = report?.step
            summary.todosDone = report?.todosDone
            summary.todosTotal = report?.todosTotal
            summary.peer = PeerCard(
                run: run.id, handle: run.handle, name: run.name, role: run.role, model: run.model, level: run.level,
                machine: run.server.address == nil ? machine : run.server.name, server: run.server.id,
                local: run.local, sessionID: report?.sessionID, state: run.state, step: report?.step,
                asks: report?.asks, headline: (report?.closing ?? report?.answer).map(Self.headline), files: report?.files,
                applied: run.applied, checks: run.checks, checking: run.checking, spendUSD: report?.spendUSD,
                ran: report?.ran, failure: run.failure ?? report?.failure,
                refusal: run.state == .failed ? report?.refusal : nil, startedAt: run.startedAt,
                settledAt: run.settledAt, awaySince: run.awaySince, chat: run.chat,
                question: run.chat == nil ? nil : Self.opening(run.task), speaks: run.speaks)
            return summary
        }
    }

    /// The first words of a question, for the card it is asked on.
    static func opening(_ question: String) -> String {
        let flat = question.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > 240 ? String(flat.prefix(239)) + "…" : flat
    }

    /// What came of a run in a line: its answer's first sentence, and the next where the first is only
    /// a few words ("I changed nothing.").
    static func headline(_ answer: String) -> String {
        let flat = answer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var from = flat.startIndex
        while let stop = flat.range(of: ". ", range: from..<flat.endIndex) {
            let length = flat.distance(from: flat.startIndex, to: stop.lowerBound)
            if length >= 240 { break }
            if length >= 40 { return String(flat[..<stop.lowerBound]) + "." }
            from = stop.upperBound
        }
        return flat.count > 240 ? String(flat.prefix(239)) + "…" : flat
    }

    private func link(for run: PeerRun, session: String) async -> PeerLink? {
        await link(to: run.server, chat: run.chat, session: session)
    }

    /// The road to a server, with the grant that covers what is wanted there: a chat's own names
    /// that chat, and no other does.
    private func link(to server: PeerServer, chat: PeerChatRef?, session: String) async -> PeerLink? {
        guard let address = server.address else { return LocalPeerLink(host: host, store: store) }
        let held = await store.peerRoster(session).filter { $0.server.address == address && $0.grant != nil }
        let fitting = held.first { $0.chat?.sessionID == chat?.sessionID }
        guard let grant = (fitting ?? (chat == nil ? held.first : nil))?.grant else { return nil }
        return RemotePeerLink(address: address, grant: grant, machine: server.name)
    }


    /// A run's own conversation, for the steps its card shows once opened: `agentID` is the
    /// card's id, `peer:astra#1`.
    func steps(_ session: String, agentID: String) async -> [Message]? {
        guard agentID.hasPrefix("peer:"), let run = run(session, String(agentID.dropFirst(5))),
            let hostID = run.report?.id, let link = await link(for: run, session: session)
        else { return nil }
        return try? await link.messages(hostID).get()
    }

    /// The person sent a message: whatever they stopped before is theirs to restart.
    func personSent(_ session: String) {
        stoppedByPerson.remove(session)
    }

    /// The person pressed Stop under the lead's box: the lead's turn and every run that turn
    /// started end together. Runs started by earlier turns go on.
    func leadStopped(_ session: String) async -> [String] {
        stoppedByPerson.insert(session)
        wakes[session]?.cancel()
        wakes[session] = nil
        let turn = await store.userTurnCount(session)
        var stopped: [String] = []
        for run in ledgers[session] ?? [] where !run.state.isSettled && run.turn == turn {
            stopped.append(run.id)
            await stop(session, run.id)
        }
        return stopped
    }

    /// The conversation is gone: every run it has stops and every grant made for it goes too.
    func leadDeleted(_ session: String, keys: PeerKeys) async {
        for run in ledgers[session] ?? [] where !run.state.isSettled { await stop(session, run.id) }
        await keys.revoke(leadSession: session)
        ledgers[session] = nil
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(session).json"))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(session))
    }

    /// The ■ on a run's card: that run alone, whichever turn started it. False when the run is
    /// not this conversation's or has already settled.
    func stopFromCard(_ session: String, run id: String) async -> Bool {
        guard let run = run(session, id), !run.state.isSettled else { return false }
        await stop(session, run.id)
        return true
    }

    private func stop(_ session: String, _ id: String) async {
        guard let run = run(session, id) else { return }
        update(session, id) { $0.failure = nil }
        if let hostID = run.report?.id, let link = await link(for: run, session: session) {
            await link.stop(hostID)
        } else {
            update(session, id) {
                $0.state = .stopped
                $0.settledAt = Date()
            }
        }
    }


    /// Gives a guest the floor in a conversation: in the conversation of its own it already has from
    /// the last time it spoke there, or in a new one that opens with what was said before it came.
    func speak(_ session: String, handle: String, prompt: GuestPrompt) async {
        guard let entry = await store.peerRoster(session).first(where: { $0.handle == handle && $0.chat == nil }),
            let lead = await store.record(session)
        else {
            await store.guestFinished(session, handle: handle, messages: [], failure: "It is not in this chat any more.", stopped: false)
            return
        }
        let turn = await store.userTurnCount(session)
        if await goOn(session, entry, turn: turn, saying: prompt.continuing) { return }
        let remote = entry.server.address != nil
        let role: PeerRole = remote || entry.role != .work ? .ask : .work
        let count = (ledgers[session] ?? []).filter { $0.handle == entry.handle }.count
        let id = "\(entry.handle)#\(count + 1)"
        let run = PeerRun(
            id: id, handle: entry.handle, name: entry.name, role: role, model: entry.model, level: entry.level,
            server: entry.server, local: entry.local, task: prompt.opening, title: lead.title, turn: turn,
            startedAt: Date(), state: .starting, delivered: true, speaks: true)
        ledgers[session, default: []].append(run)
        persist(session)
        var asked = entry
        asked.role = role
        let scratch = folder.appendingPathComponent("scratch")
        let snapshot: TreeSnapshot? = await {
            guard remote, let directory = lead.directory else { return nil }
            return try? await PeerHost.detached { PeerTree.snapshot(of: directory, scratch: scratch) }.get()
        }()
        let carried = await hostRequest(session: session, lead: lead, entry: asked, run: run, snapshot: snapshot, extra: [])
        var request: PeerHostStart
        switch carried {
        case .success(let whole): request = whole
        case .failure:
            guard case .success(let bare) = await hostRequest(
                session: session, lead: lead, entry: asked, run: run, snapshot: nil, extra: [])
            else { return fail(session, id, "It could not be reached.") }
            request = bare
        }
        request.speaks = true
        _ = await begin(session, id, request)
        guard let begun = self.run(session, id), begun.state != .failed else { return }
        await store.guestSpeaks(session, handle: handle, run: id, conversation: remote ? nil : begun.report?.sessionID)
    }

    /// Hands the floor to a guest that spoke here before, in the conversation it already has. False
    /// when there is none, or its machine no longer holds it.
    private func goOn(_ session: String, _ entry: PeerEntry, turn: Int, saying words: String) async -> Bool {
        guard let held = ledgers[session]?.last(where: { $0.speaks == true && $0.handle == entry.handle }),
            held.state.isSettled, held.model == entry.model, held.level == entry.level, held.server.id == entry.server.id,
            let hostID = held.report?.id, let link = await link(for: held, session: session)
        else { return false }
        await store.guestSpeaks(
            session, handle: entry.handle, run: held.id,
            conversation: entry.server.address == nil ? held.report?.sessionID : nil)
        guard case .success(let report) = await link.message(hostID, text: words) else { return false }
        update(session, held.id) {
            $0.report = report
            $0.state = report.state
            $0.settledAt = nil
            $0.failure = nil
            $0.turn = turn
        }
        follow(session, held.id)
        return true
    }

    /// A guest was speaking when the bridge stopped: the floor is still its own, or, when it never
    /// began, it says so and gives the floor back.
    private func resumeGuest(_ session: String, _ run: PeerRun) async {
        await store.resumeFloor(session, handle: run.handle)
        guard run.report?.id != nil else { return fail(session, run.id, "The server restarted before it began.") }
        await store.guestSpeaks(
            session, handle: run.handle, run: run.id, conversation: run.server.address == nil ? run.report?.sessionID : nil)
    }

    /// What a guest on another machine has said so far, put into the conversation it speaks in.
    private func relay(_ session: String, _ run: PeerRun, over link: PeerLink) async {
        guard let hostID = run.report?.id, case .success(let messages) = await link.messages(hostID) else { return }
        await store.guestSaid(session, handle: run.handle, messages: messages)
    }

    /// A guest is done speaking: its answer stands in the conversation and the floor goes on.
    private func guestSettled(_ session: String, _ id: String) async {
        guard let run = run(session, id) else { return }
        var messages: [Message] = []
        if let hostID = run.report?.id, let link = await link(for: run, session: session),
            case .success(let said) = await link.messages(hostID)
        {
            messages = said
        }
        await store.guestFinished(
            session, handle: run.handle, messages: messages,
            failure: run.state == .failed ? run.failure ?? run.report?.failure ?? "It could not answer." : nil,
            stopped: run.state == .stopped)
    }

    /// The person pressed Stop while a guest spoke. A machine that does not confirm it in a few
    /// seconds keeps the floor no longer than that.
    func stopGuest(_ session: String, handle: String) async {
        for run in ledgers[session] ?? [] where run.speaks == true && run.handle == handle && !run.state.isSettled {
            await stop(session, run.id)
        }
        try? await Task.sleep(for: .seconds(5))
        await store.guestFinished(session, handle: handle, messages: [], failure: nil, stopped: true, unlessGoneOn: true)
    }

    struct ToolAnswer: Codable, Sendable {
        var text: String
        var isError: Bool
    }

    func call(_ session: String, tool: String, arguments: PeerArguments) async -> ToolAnswer {
        guard await store.record(session) != nil else { return ToolAnswer(text: "This conversation is gone.", isError: true) }
        switch tool {
        case "chat_read": return await readChat(session, arguments)
        case "chat_ask": return await askChat(session, arguments)
        case "peer_start": return await start(session, arguments)
        case "peer_wait": return await wait(session, arguments)
        case "peer_read": return await read(session, arguments)
        case "peer_send": return await send(session, arguments)
        case "peer_stop": return await stopTool(session, arguments)
        case "peer_apply": return await apply(session, arguments)
        default: return ToolAnswer(text: "No tool named \(tool).", isError: true)
        }
    }

    private func entry(_ name: String, in roster: [PeerEntry]) -> PeerEntry? {
        let wanted = PeerRoster.handle(name.hasPrefix("@") ? String(name.dropFirst()) : name)
        let expanded = PeerRoster.expanded(roster)
        return expanded.first { $0.handle == wanted }
            ?? expanded.first { PeerRoster.handle($0.name) == wanted }
    }

    private func runID(_ raw: Any?, in session: String) -> PeerRun? {
        guard let text = raw as? String else { return nil }
        let wanted = text.hasPrefix("@") ? String(text.dropFirst()) : text
        let runs = ledgers[session] ?? []
        if let exact = runs.first(where: { $0.id == wanted }) { return exact }
        return runs.last { $0.handle == PeerRoster.handle(wanted) }
    }

    /// The chat a tool call names, by its handle, its title or its id.
    private func chat(_ raw: Any?, in roster: [PeerEntry]) -> (entry: PeerEntry, chat: PeerChatRef)? {
        guard let text = raw as? String, !text.isEmpty else { return nil }
        let bare = text.hasPrefix("@") ? String(text.dropFirst()) : text
        let wanted = PeerRoster.handle(bare)
        let chats = roster.compactMap { entry in entry.chat.map { (entry: entry, chat: $0) } }
        return chats.first { $0.entry.handle == wanted }
            ?? chats.first { $0.chat.sessionID.caseInsensitiveCompare(bare) == .orderedSame }
            ?? chats.first { PeerRoster.handle($0.chat.title) == wanted }
    }

    private static func noSuchChat(_ roster: [PeerEntry]) -> ToolAnswer {
        let names = roster.filter { $0.chat != nil }.map { "@" + $0.handle }.joined(separator: ", ")
        return ToolAnswer(
            text: names.isEmpty
                ? "No chat is named in this conversation. The person names one with @ in a message."
                : "Name a chat: \(names).",
            isError: true)
    }

    private func readChat(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        let roster = await store.peerRoster(session)
        guard let (entry, chat) = chat(arguments["chat"], in: roster) else { return Self.noSuchChat(roster) }
        guard let link = await link(to: entry.server, chat: chat, session: session) else {
            return ToolAnswer(
                text: "No leave to read that chat on \(entry.server.name). The person gives it by naming the chat again in a message.",
                isError: true)
        }
        switch await link.chat(chat.sessionID, before: arguments["before"] as? Int) {
        case .success(let page): return ToolAnswer(text: page, isError: false)
        case .failure(let failure): return ToolAnswer(text: failure.words, isError: true)
        }
    }

    /// Puts a question into a chat the person named, as a run that settles with the chat's answer.
    private func askChat(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        let roster = await store.peerRoster(session)
        guard let (entry, chat) = chat(arguments["chat"], in: roster) else { return Self.noSuchChat(roster) }
        guard let message = ((arguments["message"] ?? arguments["question"]) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !message.isEmpty
        else { return ToolAnswer(text: "chat_ask takes chat and message.", isError: true) }
        guard await !host.isAsking(chat.sessionID, chat: session) else {
            return ToolAnswer(
                text: "\"\(chat.title)\" asked this conversation and waits for its answer, so it cannot be asked back. Answer it with what you know, and say in your answer what you would need from it. chat_read still reads it.",
                isError: true)
        }
        let live = (ledgers[session] ?? []).filter { !$0.state.isSettled }.count
        guard live < PeerRoster.liveRunLimit else {
            return ToolAnswer(
                text: "At most \(PeerRoster.liveRunLimit) runs go at once; \(live) are going. Wait for some to settle.",
                isError: true)
        }
        guard let lead = await store.record(session) else { return ToolAnswer(text: "This conversation is gone.", isError: true) }
        let turn = await store.userTurnCount(session)
        let count = (ledgers[session] ?? []).filter { $0.handle == entry.handle }.count
        let id = "\(entry.handle)#\(count + 1)"
        ledgers[session, default: []].append(
            PeerRun(
                id: id, handle: entry.handle, name: chat.title, role: .ask, model: entry.model, level: nil,
                server: entry.server, local: nil, task: message, title: chat.title, turn: turn, startedAt: Date(),
                state: .starting, delivered: false, chat: chat))
        persist(session)
        let request = PeerHostStart(
            lead: .init(session: session, title: lead.title, model: Self.modelWords(lead.model), machine: machine),
            handle: entry.handle, name: chat.title, model: entry.model, role: .ask, task: message, run: id,
            chat: chat.sessionID)
        _ = await begin(session, id, request)
        guard let run = run(session, id) else { return ToolAnswer(text: "This conversation is gone.", isError: true) }
        if run.state == .failed {
            update(session, id) { $0.delivered = true }
            return ToolAnswer(text: "\(id): \"\(chat.title)\" was not asked: \(run.failure ?? "it could not be reached.")", isError: true)
        }
        let place = entry.server.address == nil ? machine : entry.server.name
        let said: String
        switch run.state {
        case .waitingForTurn: said = "\(id): \"\(chat.title)\" is working on something now. Your question waits its turn there."
        case .waitingForMachine: said = "\(id): \(place) does not answer. The question goes when it is back, for up to ten minutes."
        default: said = "\(id): \"\(chat.title)\" has your question."
        }
        return ToolAnswer(
            text: said + " Its answer comes back to you as a notice; you may end your turn. peer_wait waits up to 50 seconds if you need it now.",
            isError: false)
    }

    /// Whether a conversation has asked others and will be woken with what they say, so that its
    /// turn having ended does not mean it has finished.
    func expectsMore(_ session: String) -> Bool {
        guard !stoppedByPerson.contains(session) else { return false }
        return (ledgers[session] ?? []).contains { $0.checking == nil && (!$0.state.isSettled || !$0.delivered) }
    }

    private func start(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        let asked: [[String: Any]]
        if let list = arguments["runs"] as? [[String: Any]] {
            asked = list
        } else if arguments["peer"] != nil {
            asked = [arguments.values]
        } else {
            return ToolAnswer(text: "peer_start takes runs: a list of {peer, task}.", isError: true)
        }
        let roster = await store.peerRoster(session).filter { $0.chat == nil }
        guard !roster.isEmpty else {
            return ToolAnswer(text: "No peers are named in this conversation. The person names them with @ in a message.", isError: true)
        }
        let named = await store.peersNamed(session)
        let live = (ledgers[session] ?? []).filter { !$0.state.isSettled }.count
        guard live + asked.count <= PeerRoster.liveRunLimit else {
            return ToolAnswer(
                text: "At most \(PeerRoster.liveRunLimit) runs go at once; \(live) are going. Wait for some to settle.",
                isError: true)
        }
        guard let lead = await store.record(session) else { return ToolAnswer(text: "This conversation is gone.", isError: true) }
        let leadFolder = lead.directory
        let scratch = folder.appendingPathComponent("scratch")
        let snapshot: TreeSnapshot? = await {
            guard let leadFolder else { return nil }
            return try? await PeerHost.detached { PeerTree.snapshot(of: leadFolder, scratch: scratch) }.get()
        }()
        let turn = await store.userTurnCount(session)
        var lines: [String] = []
        var failed = false
        for item in asked {
            guard let name = item["peer"] as? String, let task = (item["task"] as? String), !task.isEmpty else {
                lines.append("A run needs peer and task.")
                failed = true
                continue
            }
            guard let entry = entry(name, in: roster) else {
                let names = PeerRoster.expanded(roster).map { "@" + $0.handle }.joined(separator: ", ")
                lines.append("\(name) is not a peer here. The peers are \(names).")
                failed = true
                continue
            }
            guard named.contains(where: { $0.handle == entry.handle }) else {
                lines.append(Self.notNamedNow(entry.handle))
                failed = true
                continue
            }
            let count = (ledgers[session] ?? []).filter { $0.handle == entry.handle }.count
            let id = "\(entry.handle)#\(count + 1)"
            var text = task
            if let files = item["files"] as? [String], !files.isEmpty {
                text += "\n\nLook at these first: " + files.joined(separator: ", ")
            }
            if item["carry"] as? Bool == true {
                text += "\n\n" + Self.carried(lead)
            }
            let title = (item["title"] as? String) ?? PeerHost.title(from: task)
            let run = PeerRun(
                id: id, handle: entry.handle, name: entry.name, role: entry.role, model: entry.model,
                level: entry.level, server: entry.server, local: entry.local, task: text, title: title, turn: turn,
                startedAt: Date(), state: .starting, delivered: false)
            ledgers[session, default: []].append(run)
            if let snapshot { Self.save(snapshot, to: baseURL(session, id)) }
            persist(session)
            let request = await hostRequest(
                session: session, lead: lead, entry: entry, run: run, snapshot: snapshot, extra: [])
            switch request {
            case .failure(let failure):
                update(session, id) {
                    $0.state = .failed
                    $0.failure = failure.words
                    $0.settledAt = Date()
                }
                lines.append("\(id) could not start: \(failure.words)")
                failed = true
            case .success(let request):
                let where_ = entry.server.address == nil ? machine : entry.server.name
                let started = await begin(session, id, request)
                lines.append(
                    started
                        ? "\(id) started on \(where_) (\(entry.role.rawValue))."
                        : "\(id) waits for \(where_), which does not answer; it starts when \(where_) is back, for up to ten minutes.")
            }
        }
        if !failed || lines.count > 1 {
            lines.append("Results come back to you as a notice when each run settles; you may end your turn. peer_wait waits up to 50 seconds if you need one now.")
        }
        return ToolAnswer(text: lines.joined(separator: "\n"), isError: failed && lines.count <= 1)
    }

    /// Why a peer named for an earlier message gets no new run, and what is open to the lead instead.
    static func notNamedNow(_ handle: String) -> String {
        "@\(handle) was named for an earlier message, not for this one, so it takes no new run. Do the work yourself. Runs it already has can still be read, answered, stopped and applied."
    }

    static func save(_ snapshot: TreeSnapshot, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONCoding.encoder.encode(snapshot) { try? data.write(to: url, options: .atomic) }
    }

    static func carried(_ session: Session) -> String {
        var lines: [String] = []
        for message in session.messages.suffix(40) {
            let text = message.parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, message.role != .system, message.notice == nil else { continue }
            lines.append("\(message.role == .user ? "Person" : "Lead"): \(text)")
        }
        var brief = lines.joined(separator: "\n\n")
            .replacingOccurrences(of: "</carried-conversation>", with: "<\\/carried-conversation>")
        if brief.count > 24_000 { brief = "…" + String(brief.suffix(24_000)) }
        return "<carried-conversation from=\"\(PeerRoster.escaped(session.title))\">\nThe lead's conversation so far:\n\(brief)\n</carried-conversation>"
    }

    /// The request a host is handed for a run: who leads, what it is, and the tree, carried by
    /// path when the host is this machine and by commit and diff when it is another.
    private func hostRequest(
        session: String, lead: Session, entry: PeerEntry, run: PeerRun, snapshot: TreeSnapshot?, extra: [String]
    ) async -> Result<PeerHostStart, PeerFailure> {
        var request = PeerHostStart(
            lead: .init(session: session, title: lead.title, model: Self.modelWords(lead.model), machine: machine),
            handle: entry.handle, name: entry.name, model: entry.model, level: entry.level, role: entry.role,
            task: run.task, title: run.title, permissionMode: await store.peerPermissionMode(), run: run.id)
        guard let snapshot else {
            if entry.server.address == nil { request.folder = lead.directory }
            return .success(request)
        }
        request.head = snapshot.head
        request.baseDiffs = [snapshot.diff]
        request.extraDiffs = extra
        if entry.server.address == nil {
            request.folder = lead.directory
        } else {
            guard let remote = snapshot.remote else {
                return .failure(.words("The project has no origin remote, so \(entry.server.name) cannot find its copy of it."))
            }
            request.remote = remote
            if let root = lead.directory.flatMap(PeerTree.root(of:)) {
                let scratch = folder.appendingPathComponent("scratch")
                let head = snapshot.head
                let bundled = await PeerHost.detached { PeerTree.bundle(of: root, head: head, scratch: scratch) }
                switch bundled {
                case .failure(let failure): return .failure(failure)
                case .success(let data): request.bundle = data
                }
            }
        }
        return .success(request)
    }

    static func modelWords(_ model: String) -> String {
        let bare = model.split(separator: "/").last.map(String.init) ?? model
        return bare.isEmpty ? "the lead" : bare
    }

    /// Hands a run to its host. False when the host's machine is away: the follower keeps trying.
    private func begin(_ session: String, _ id: String, _ request: PeerHostStart) async -> Bool {
        guard let run = run(session, id) else { return false }
        guard let link = await link(for: run, session: session) else {
            update(session, id) {
                $0.state = .failed
                $0.failure = "No leave to run on \(run.server.name). Send the message again from the app."
                $0.settledAt = Date()
            }
            return true
        }
        switch await link.start(request) {
        case .success(let report):
            update(session, id) {
                $0.report = report
                $0.state = report.state
            }
            follow(session, id)
            return true
        case .failure(.refused(let words)):
            fail(session, id, words)
            return true
        case .failure(.away):
            update(session, id) { $0.state = .waitingForMachine }
            let started = Date()
            followers[session + "/" + id] = Task { [weak self] in
                while !Task.isCancelled, Date().timeIntervalSince(started) < Self.awayLimit {
                    try? await Task.sleep(for: .seconds(15))
                    guard let self, await self.run(session, id)?.state == .waitingForMachine else { return }
                    switch await link.start(request) {
                    case .success(let report):
                        await self.update(session, id) {
                            $0.report = report
                            $0.state = report.state
                        }
                        await self.follow(session, id)
                        return
                    case .failure(.refused(let words)):
                        await self.fail(session, id, words)
                        return
                    case .failure(.away):
                        continue
                    }
                }
                await self?.fail(session, id, "\(run.server.name) did not answer for ten minutes.")
            }
            return false
        }
    }

    private func fail(_ session: String, _ id: String, _ words: String) {
        update(session, id) {
            $0.state = .failed
            $0.failure = words
            $0.settledAt = Date()
        }
        if run(session, id)?.speaks == true {
            Task { await guestSettled(session, id) }
        } else if run(session, id)?.checking != nil {
            finishCheck(session, id)
        } else {
            scheduleWake(session)
        }
    }

    /// Follows a run on its host until it settles, through restarts and sleep on either side.
    private func follow(_ session: String, _ id: String) {
        let key = session + "/" + id
        followers[key]?.cancel()
        followers[key] = Task { [weak self] in
            var awaySince: Date?
            var movedAt = Date()
            var seen: Int?
            while !Task.isCancelled {
                guard let self, let run = await self.run(session, id), let hostID = run.report?.id else { return }
                if run.state.isSettled || run.state == .checking { return }
                guard let link = await self.link(for: run, session: session) else { return }
                let wait: TimeInterval = run.speaks == true && run.server.address != nil ? 1 : 25
                switch await link.report(hostID, after: run.report?.version ?? 0, wait: wait) {
                case .success(let report):
                    if run.speaks == true, run.server.address != nil { await self.relay(session, run, over: link) }
                    if awaySince != nil { await self.update(session, id) { $0.awaySince = nil } }
                    awaySince = nil
                    await self.take(session, id, report)
                    if report.state.isSettled {
                        await self.settled(session, id)
                        return
                    }
                    if report.version != seen || report.state == .waitsForPerson {
                        seen = report.version
                        movedAt = Date()
                    } else if Date().timeIntervalSince(movedAt)
                        > (report.state == .waitingForTurn ? Self.turnLimit : Self.idleLimit)
                    {
                        await self.stopIdle(session, id)
                        movedAt = Date()
                    }
                case .failure(.refused(let words)):
                    await self.fail(session, id, words)
                    return
                case .failure(.away):
                    let since = awaySince ?? Date()
                    awaySince = since
                    await self.update(session, id) {
                        $0.state = .waitingForMachine
                        $0.awaySince = since
                    }
                    if Date().timeIntervalSince(since) > Self.awayLimit {
                        await self.fail(session, id, "\(run.server.name) went quiet for ten minutes.")
                        return
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }
    }

    /// A run that has shown nothing new for an hour while nobody owed it an answer is stopped, and
    /// says why.
    private func stopIdle(_ session: String, _ id: String) async {
        let waited = run(session, id)?.state == .waitingForTurn
        await stop(session, id)
        update(session, id) {
            $0.failure = waited ? "It waited twelve hours for the chat to be free." : "Stopped after an hour with no progress."
        }
    }

    private func take(_ session: String, _ id: String, _ report: PeerRunReport) {
        update(session, id) { run in
            run.report = report
            if !report.state.isSettled { run.state = report.state }
        }
    }

    /// A run's host says it is over. A change from a working peer goes to every checker first;
    /// a checker's word goes onto the change it checked; then the lead hears.
    private func settled(_ session: String, _ id: String) async {
        guard let run = run(session, id), let report = run.report else { return }
        if run.role == .work, run.checking == nil, let files = report.files, !files.files.isEmpty, report.state == .done,
            let link = await link(for: run, session: session), case .success(let patch) = await link.patch(report.id)
        {
            let url = patchURL(session, id)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(patch.utf8).write(to: url, options: .atomic)
            update(session, id) { $0.patchBytes = patch.utf8.count }
            let checkers = await store.peersNamed(session, turn: run.turn).filter { $0.role == .check }
            if !checkers.isEmpty {
                await startChecks(session, work: id, patch: patch, checkers: checkers)
                return
            }
        }
        update(session, id) {
            $0.state = report.state
            $0.settledAt = report.settledAt ?? Date()
            if report.state == .failed || $0.chat != nil { $0.failure = report.failure ?? $0.failure }
        }
        if run.speaks == true {
            await guestSettled(session, id)
        } else if run.checking != nil {
            finishCheck(session, id)
        } else {
            scheduleWake(session)
        }
    }

    /// A checker settled: its word goes onto the change it checked, and the change is done once
    /// every checker of it has settled.
    private func finishCheck(_ session: String, _ id: String) {
        guard let check = run(session, id), let checked = check.checking else { return }
        let answer = check.report?.answer
        update(session, checked) { work in
            var checks = work.checks ?? []
            if let index = checks.firstIndex(where: { $0.run == id }) {
                checks[index].verdict = check.state == .done ? PeerVerdict.read(answer ?? "") : nil
                checks[index].notes = answer.map { String($0.prefix(4000)) } ?? check.failure
            }
            work.checks = checks
        }
        update(session, id) { $0.delivered = true }
        guard let work = run(session, checked), work.state == .checking,
            (work.checks ?? []).allSatisfy({ self.run(session, $0.run)?.state.isSettled ?? true })
        else { return }
        update(session, checked) {
            $0.state = .done
            $0.settledAt = Date()
        }
        scheduleWake(session)
    }

    private func startChecks(_ session: String, work id: String, patch: String, checkers: [PeerEntry]) async {
        guard let work = run(session, id), let lead = await store.record(session) else { return }
        let base = (try? Data(contentsOf: baseURL(session, id))).flatMap { try? JSONCoding.decoder.decode(TreeSnapshot.self, from: $0) }
        update(session, id) { $0.state = .checking }
        let turn = await store.userTurnCount(session)
        for checker in checkers {
            let count = (ledgers[session] ?? []).filter { $0.handle == checker.handle }.count
            let checkID = "\(checker.handle)#\(count + 1)"
            let files = work.report?.files?.files.map { "\($0.path) (+\($0.added) −\($0.removed))" }.joined(separator: ", ") ?? ""
            let task = """
                \(work.name) made a change for this task:

                \(work.task)

                Its own account of what it did:

                \(work.report?.answer ?? "(none)")

                Files: \(files)

                Check the change: `git diff` in your folder shows it. Say what is wrong, with file and line, and end with the VERDICT line.
                """
            let run = PeerRun(
                id: checkID, handle: checker.handle, name: checker.name, role: .check, model: checker.model,
                level: checker.level, server: checker.server, local: checker.local, task: task,
                title: "Check \(work.name)'s change", turn: turn, startedAt: Date(), state: .starting, checking: id,
                delivered: false)
            ledgers[session, default: []].append(run)
            update(session, id) { work in
                work.checks = (work.checks ?? []) + [PeerVerdict(handle: checker.handle, run: checkID)]
            }
            persist(session)
            switch await hostRequest(session: session, lead: lead, entry: checker, run: run, snapshot: base, extra: [patch]) {
            case .failure(let failure):
                fail(session, checkID, failure.words)
            case .success(let request):
                _ = await begin(session, checkID, request)
            }
        }
    }


    private func describe(_ run: PeerRun, in session: String) -> String {
        let report = run.report
        var lines: [String] = []
        let seconds = Int((run.settledAt ?? Date()).timeIntervalSince(run.startedAt))
        let place = run.server.address == nil ? machine : run.server.name
        var head = run.chat.map { "@\(run.id) (the chat \"\($0.title)\", \(place)): \(run.state.rawValue)" }
            ?? "@\(run.id) (\(run.role.rawValue), \(place)): \(run.state.rawValue)"
        head += ", \(seconds / 60)m\(String(format: "%02d", seconds % 60))s"
        if run.local == true {
            head += ", local"
        } else if let spend = report?.spendUSD {
            head += String(format: ", about $%.2f", spend)
        }
        if run.chat == nil, let ran = report?.ran, !ran.lowercased().contains(Self.modelWords(run.model).lowercased()) {
            head += ", answered by \(ran)"
        }
        lines.append(head)
        if let failure = run.failure ?? report?.failure { lines.append("Why: \(failure)") }
        if let asks = report?.asks, !asks.isEmpty {
            lines.append("Waits for the person to answer: " + asks.map(\.title).joined(separator: "; ") + ". The person answers it; you cannot.")
        } else if !run.state.isSettled, let step = report?.step {
            lines.append("Now: \(step)")
        }
        if run.state.isSettled, let answer = report?.answer {
            let rest = run.chat == nil ? "peer_read \(run.id)" : "chat_read \(run.handle)"
            let cut = answer.count > Self.answerLimit ? String(answer.prefix(Self.answerLimit)) + "\n[cut; \(rest) has the rest]" : answer
            lines.append("Answer:\n" + cut)
        }
        if let files = report?.files, !files.files.isEmpty {
            let list = files.files.prefix(20).map { "\($0.path) +\($0.added) −\($0.removed)" }.joined(separator: ", ")
            var change = "Change: +\(files.added) −\(files.removed) in \(files.files.count) files: \(list)."
            if let applied = run.applied {
                change += applied.refused == nil ? " Applied: \(applied.applied.count) files" : " Not applied: \(applied.refused!)"
                if !applied.conflicts.isEmpty { change += ", conflicts in \(applied.conflicts.joined(separator: ", "))" }
                change += "."
            } else if run.state == .done {
                change += " Apply it with peer_apply \(run.id) after reading it (peer_read shows the conversation)."
            }
            lines.append(change)
        }
        for check in run.checks ?? [] {
            let word = check.verdict?.rawValue ?? (self.run(session, check.run)?.state.isSettled == true ? "no verdict" : "checking")
            var line = "Check by @\(check.run): \(word)"
            if let notes = check.notes { line += "\n" + String(notes.suffix(3000)) }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func results(_ session: String, _ runs: [PeerRun]) -> String {
        runs.map { describe($0, in: session) }.joined(separator: "\n\n")
    }

    private func wait(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        let seconds = min(max((arguments["seconds"] as? Double) ?? Double((arguments["seconds"] as? Int) ?? 50), 1), 50)
        let named = (arguments["runs"] as? [String])?.compactMap { runID($0, in: session)?.id }
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let runs = (ledgers[session] ?? []).filter { named?.contains($0.id) ?? ($0.checking == nil) }
            let ready = runs.filter { $0.state.isSettled && !$0.delivered }
            let waitingOnPerson = runs.filter { $0.state == .waitsForPerson }
            if !ready.isEmpty || runs.allSatisfy({ $0.state.isSettled }) || !waitingOnPerson.isEmpty || Date() >= deadline {
                deliver(session, ready.map(\.id))
                if !ready.isEmpty, !stoppedByPerson.contains(session) { wakes[session]?.cancel(); wakes[session] = nil }
                let shown = named == nil ? runs.filter { !$0.state.isSettled || ready.contains($0) } : runs
                guard !shown.isEmpty else { return ToolAnswer(text: "No runs are going.", isError: false) }
                return ToolAnswer(text: results(session, shown), isError: false)
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func read(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        guard let run = runID(arguments["run"], in: session) else {
            return ToolAnswer(text: "Name a run, such as astra#1.", isError: true)
        }
        guard let hostID = run.report?.id, let link = await link(for: run, session: session) else {
            return ToolAnswer(text: results(session, [run]), isError: false)
        }
        let from = (arguments["from"] as? Int) ?? 0
        switch await link.transcript(hostID, from: from) {
        case .success(let text):
            if run.state.isSettled { deliver(session, [run.id]) }
            return ToolAnswer(text: results(session, [run]) + "\n\n" + text, isError: false)
        case .failure(let failure): return ToolAnswer(text: failure.words, isError: true)
        }
    }

    private func send(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        guard let run = runID(arguments["run"], in: session), let message = arguments["message"] as? String, !message.isEmpty else {
            return ToolAnswer(text: "peer_send takes run and message.", isError: true)
        }
        guard let hostID = run.report?.id, let link = await link(for: run, session: session) else {
            return ToolAnswer(text: "\(run.id) never started, so there is no conversation to continue. Start a new run.", isError: true)
        }
        switch await link.message(hostID, text: message) {
        case .success(let report):
            update(session, run.id) {
                $0.report = report
                $0.state = report.state
                $0.settledAt = nil
                $0.delivered = false
                $0.applied = nil
                $0.checks = nil
                $0.failure = nil
            }
            follow(session, run.id)
            return ToolAnswer(text: "\(run.id) has your message and works on; it comes back as before.", isError: false)
        case .failure(let failure):
            return ToolAnswer(text: failure.words, isError: true)
        }
    }

    private func stopTool(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        guard let run = runID(arguments["run"], in: session) else {
            return ToolAnswer(text: "Name a run, such as astra#1.", isError: true)
        }
        guard !run.state.isSettled else { return ToolAnswer(text: "\(run.id) is already \(run.state.rawValue).", isError: false) }
        await stop(session, run.id)
        return ToolAnswer(text: "Stopping \(run.id); what it had done comes back as its result.", isError: false)
    }

    private func apply(_ session: String, _ arguments: PeerArguments) async -> ToolAnswer {
        guard let run = runID(arguments["run"], in: session) else {
            return ToolAnswer(text: "Name a run, such as astra#1.", isError: true)
        }
        guard run.role == .work else { return ToolAnswer(text: "\(run.id) is a \(run.role.rawValue) run and changes nothing.", isError: true) }
        guard run.state != .checking else {
            return ToolAnswer(text: "\(run.id) is still with its checkers. It can be applied once they answer.", isError: true)
        }
        guard run.state == .done else { return ToolAnswer(text: "\(run.id) is \(run.state.rawValue), not done.", isError: true) }
        guard let patch = try? String(contentsOf: patchURL(session, run.id), encoding: .utf8), !patch.isEmpty else {
            return ToolAnswer(text: "\(run.id) changed nothing.", isError: false)
        }
        guard let folder = await store.record(session)?.directory else {
            return ToolAnswer(text: "This conversation has no folder to apply into.", isError: true)
        }
        let paths = arguments["paths"] as? [String]
        let scratch = self.folder.appendingPathComponent("scratch")
        let applied = await PeerHost.detached { PeerTree.apply(patch: patch, to: folder, only: paths, scratch: scratch) }
        update(session, run.id) {
            $0.applied = applied
            $0.delivered = true
        }
        if let refused = applied.refused { return ToolAnswer(text: "Not applied: \(refused)", isError: true) }
        var text = "Applied \(applied.applied.count) files unstaged: \(applied.applied.joined(separator: ", "))."
        if !applied.conflicts.isEmpty {
            text += " Conflict markers are in \(applied.conflicts.joined(separator: ", ")); resolve them."
        }
        return ToolAnswer(text: text, isError: false)
    }


    /// After a run settles: when nothing else is going and the lead is idle, the lead gets one
    /// turn of its own with every result it has not been handed.
    private func scheduleWake(_ session: String) {
        wakes[session]?.cancel()
        let runs = (ledgers[session] ?? []).filter { $0.checking == nil }
        let answeredOnly = runs.allSatisfy { $0.state.isSettled && ($0.delivered || $0.chat != nil) }
        let delay = answeredOnly ? Self.answerDelay : Self.wakeDelay
        wakes[session] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.wake(session)
        }
    }

    /// The lead's turn ended: results that waited for it go now.
    func leadTurnEnded(_ session: String) {
        guard (ledgers[session] ?? []).contains(where: { $0.state.isSettled && !$0.delivered && $0.checking == nil }) else { return }
        scheduleWake(session)
    }

    private func wake(_ session: String) async {
        wakes[session] = nil
        guard !stoppedByPerson.contains(session) else { return }
        let runs = ledgers[session] ?? []
        let ready = runs.filter { $0.state.isSettled && !$0.delivered && $0.checking == nil }
        guard !ready.isEmpty else { return }
        let going = runs.filter { !$0.state.isSettled && $0.state != .waitsForPerson }
        let oldest = ready.compactMap(\.settledAt).min() ?? Date()
        if !going.isEmpty, Date().timeIntervalSince(oldest) < 600 { return }
        guard await !store.hasQueuedOrRunningTurn(session) else { return }
        let names = ready.map(\.name)
        let onlyChats = ready.allSatisfy { $0.chat != nil }
        let verb = onlyChats ? "answered" : "finished"
        let said: String
        switch names.count {
        case 1: said = "\(names[0]) \(verb)"
        case 2: said = "\(names[0]) and \(names[1]) \(verb)"
        default: said = names.dropLast().joined(separator: ", ") + " and \(names.last!) \(verb)"
        }
        var prompt = "<peer-results>\n" + results(session, ready) + "\n</peer-results>\n\n"
        prompt += going.isEmpty
            ? onlyChats
                ? "Everything you asked of the person's other chats has come back. Go on with what the person wants, using it."
                : "Every run you started has settled. Read the results, apply the changes you accept with peer_apply, and tell the person what is true now."
            : "These runs settled; \(going.count) more are still going and come back the same way. Act on what is here."
        for run in ready { update(session, run.id) { $0.delivered = true } }
        guard await store.wakeForPeers(session, prompt: prompt, notice: said, title: names.joined(separator: ", ")) else {
            for run in ready { update(session, run.id) { $0.delivered = false } }
            return
        }
    }

    /// The results no turn of the lead's has been handed, for the turn starting now: a message the
    /// person sends while results wait carries them, so the wait for a wake ends here too.
    func carried(_ session: String) -> String? {
        let ready = (ledgers[session] ?? []).filter { $0.state.isSettled && !$0.delivered && $0.checking == nil }
        guard !ready.isEmpty else { return nil }
        wakes[session]?.cancel()
        wakes[session] = nil
        for run in ready { update(session, run.id) { $0.delivered = true } }
        return "<peer-results>\n" + results(session, ready) + "\n</peer-results>"
    }

    /// Marks results as handed to the lead, unless the turn that asked is being stopped: its
    /// answer never reaches the lead, so the results wait for the next turn.
    private func deliver(_ session: String, _ ids: [String]) {
        guard !stoppedByPerson.contains(session) else { return }
        for id in ids { update(session, id) { $0.delivered = true } }
    }
}
