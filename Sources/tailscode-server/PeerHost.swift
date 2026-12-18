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
        var files: PatchFiles?
        var failure: String?
        var refusal: ModelRefusal? = nil
        var startedAt: Date
        var settledAt: Date?
        var stopRequested: Bool
        var version: Int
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

    static let settledKeep: TimeInterval = 7 * 24 * 3600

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
                bySession[run.sessionID] = run.id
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

    /// Starts a run: finds or is handed the project, makes the copy, opens the conversation and
    /// sends the task.
    func start(_ request: PeerHostStart) async -> Result<PeerRunReport, PeerFailure> {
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
        let text = Self.header(request, folder: directory, carried: worktree != nil && base != nil) + "\n\n" + request.task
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
        guard var run = runs[id] else { return nil }
        let session = await store.record(run.sessionID)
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
        reading.files = run.files
        reading.failure = run.failure
        reading.refusal = run.refusal
        var unversioned = reading
        unversioned.version = 0
        var previous = last[id]
        previous?.version = 0
        if previous != unversioned {
            if previous != nil {
                run.version += 1
                runs[id] = run
            }
            var kept = reading
            kept.version = 0
            last[id] = kept
        }
        reading.version = run.version
        return reading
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
        guard let run = runs[id], let session = await store.record(run.sessionID) else { return nil }
        let messages = session.messages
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
        guard let run = runs[id], let session = await store.record(run.sessionID) else { return nil }
        guard let live = await store.liveTurnMessage(run.sessionID) else { return session.messages }
        return session.messages + [live]
    }

    func patch(_ id: String) -> String? {
        guard runs[id] != nil, let data = try? Data(contentsOf: patchURL(id)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The lead's next word to a run, in the same conversation. A settled run gets its copy back
    /// first, standing where it was left.
    func message(_ id: String, text: String) async -> Result<PeerRunReport, PeerFailure> {
        guard var run = runs[id] else { return .failure(.words("No such run here.")) }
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
        run.state = .working
        run.answer = nil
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
        _ = await store.abortTurn(run.sessionID)
        if await !store.hasQueuedOrRunningTurn(run.sessionID) {
            await settle(id, answer: nil, failure: nil)
        }
    }

    /// A turn ended in some conversation. When it is a run's and nothing more is coming, the run
    /// settles.
    func turnEnded(_ sessionID: String, note: TurnEndNote) async {
        guard let id = bySession[sessionID], let run = runs[id], !run.state.isSettled else { return }
        try? await Task.sleep(for: .milliseconds(300))
        guard await !store.hasQueuedOrRunningTurn(sessionID), await store.backgroundWork(for: sessionID) == nil
        else { return }
        await settle(id, answer: note.answer, failure: note.failure)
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
        if text.isEmpty, let session = await store.record(run.sessionID) {
            text = session.messages.last(where: { $0.role == .assistant }).map(SessionStore.plainText) ?? ""
        }
        run.answer = text.isEmpty ? nil : text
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
