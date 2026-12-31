import Foundation
import Testing

@testable import tailscode_server

/// A machine with one ACP agent on it: the fixture in `Fixtures/fake-acp-agent.py`, added and
/// proved, run by the store exactly as Hermes or Gemini CLI would be.
private struct AgentMachine {
    let root: URL
    let store: SessionStore
    let agents: AgentService

    init(
        proved: Bool = true, fixture fixtureName: String = "fake-acp-agent.py",
        legacyProbe: Bool = false, agentID: String = "fake", agentName: String = "Fake",
        ownProgram: Bool = false
    ) async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agent-tests-\(UUID().uuidString)", isDirectory: true)
        let agentsDirectory = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(fixtureName)").path
        var ledger = AgentLedger()
        ledger.added = [agentID]
        ledger.custom[agentID] = AgentLedger.CustomAgent(
            name: agentName, command: "python3", args: [fixture])
        if ownProgram {
            let program = root.appendingPathComponent("program")
            try Data("#!/bin/sh\nFAKE_WINDOWS_SWITCH='\(root.path)' exec python3 '\(fixture)' \"$@\"\n".utf8)
                .write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
            ledger.custom[agentID] = AgentLedger.CustomAgent(
                name: agentName, command: program.path, args: ["acp"])
        }
        if proved {
            var probe = AgentLedger.Probe(
                state: "ready", checkedAt: Date(), version: "9.9.9",
                models: [.init(id: "fast", name: "Fast"), .init(id: "deep", name: "Deep")],
                currentModel: "fast", efforts: [.init(id: "low", name: "Low"), .init(id: "high", name: "High")],
                failure: nil, authMethods: [])
            if legacyProbe {
                probe.forksSessions = false
                probe.modes = []
            }
            ledger.probes[agentID] = probe
        }
        ledger.write(to: agentsDirectory.appendingPathComponent("state.json"))
        agents = AgentService(
            home: root.path, stateDirectory: root, environment: [:], fetchRegistry: { nil })
        let runner = ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default")
        store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path,
            agentFollowInterval: 0.05)
        await store.attach(agents: agents)
    }

    func cleanUp() async {
        await store.shutdownProcesses()
        try? FileManager.default.removeItem(at: root)
    }
}

private func until(_ limit: Duration, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
}

private func text(of message: Message) -> String {
    message.parts.compactMap { part -> String? in
        if case .text(let value) = part { return value }
        return nil
    }.joined()
}

private func tools(of message: Message) -> [ToolCall] {
    message.parts.compactMap { part -> ToolCall? in
        if case .tool(let call) = part { return call }
        return nil
    }
}

@Suite("ACP agent turns", .serialized)
struct AgentTurnTests {

    @Test("A turn with an agent streams through the same store a Claude turn does")
    func agentTurn() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        let outcome = await machine.store.send(
            session.id, request: SendRequest(text: "hello there", model: "fake/deep", effort: "high"))
        #expect(outcome == .started)
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let stored = try #require(await machine.store.get(session.id))
        #expect(stored.agent == "fake")
        #expect(stored.agentName == "Fake")
        #expect(stored.agentSessionID == "fake-1")
        #expect(stored.title == "Fake titled chat")
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(text(of: answer).contains("model=deep effort=high you said: hello there"))
        let calls = tools(of: answer)
        let shell = try #require(calls.first { $0.name == "Bash" })
        #expect(shell.input.contains("uname -s"))
        #expect(shell.status == .completed)
        #expect(shell.output == "Linux")
        #expect(calls.contains { $0.name == "TodoWrite" && $0.input.contains("Answer") })
        #expect(
            answer.parts.contains { part in
                if case .reasoning(let value) = part { return value.contains("thinking") }
                return false
            })

        _ = await machine.store.send(session.id, request: SendRequest(text: "again", model: "fake/deep"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let again = try #require(await machine.store.get(session.id))
        #expect(again.agentSessionID == "fake-1")
        let last = try #require(again.messages.last { $0.role == .assistant })
        #expect(text(of: last).contains("you said: again"))
        await machine.cleanUp()
    }

    @Test("An agent's title arrives after its turn closed")
    func lateAgentTitle() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(
            session.id, request: SendRequest(text: "LATE TITLE please", model: "fake/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        try await until(.seconds(30)) {
            await machine.store.get(session.id)?.title == "Named after the turn"
        }
        let stored = try #require(await machine.store.get(session.id))
        #expect(stored.title == "Named after the turn")
        #expect(stored.agentTitled == true)
        #expect(stored.chapters?.last?.namedBy == .agent)
        await machine.cleanUp()
    }

    @Test("A DeepSeek Harness conversation wears the title its own harness wrote")
    func deepseekTitle() async throws {
        let machine = try await AgentMachine(
            agentID: AgentRecipes.deepseekHarness, agentName: "DeepSeek Harness")
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(
            session.id,
            request: SendRequest(text: "NO TITLE please", model: "deepseek-harness/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let cache = machine.root
            .appendingPathComponent(".dsh/storages/session_projcache/sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let snapshot: [String: Any] = [
            "record": [
                "rows": [
                    "titleSnapshot": [
                        "val": [
                            "title": "DeepSeek names the chat",
                            "eventSeq": 16,
                            "source": ["kind": "provider"],
                        ]
                    ]
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: snapshot)
            .write(to: cache.appendingPathComponent("fake-1.json"))
        try await until(.seconds(30)) {
            await machine.store.get(session.id)?.title == "DeepSeek names the chat"
        }
        let stored = try #require(await machine.store.get(session.id))
        #expect(stored.title == "DeepSeek names the chat")
        #expect(stored.agentTitled == true)
        _ = await machine.store.send(
            session.id,
            request: SendRequest(text: "NO TITLE again", model: "deepseek-harness/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let renamed: [String: Any] = [
            "record": [
                "rows": [
                    "titleSnapshot": [
                        "val": [
                            "title": "DeepSeek moves the topic",
                            "eventSeq": 31,
                            "source": ["kind": "provider"],
                        ]
                    ]
                ]
            ]
        ]
        try JSONSerialization.data(withJSONObject: renamed)
            .write(to: cache.appendingPathComponent("fake-1.json"))
        try await until(.seconds(30)) {
            await machine.store.get(session.id)?.title == "DeepSeek moves the topic"
        }
        #expect(await machine.store.get(session.id)?.title == "DeepSeek moves the topic")
        await machine.cleanUp()
    }

    @Test("An agent's conversation is found by search, though it has no CLI transcript")
    func searchable() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(session.id, request: SendRequest(text: "find the lighthouse", model: "fake/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let hits = TranscriptSearch.search(
            conversations: await machine.store.agentConversations(), query: "lighthouse")
        #expect(hits.map(\.sessionID) == [session.id])
        #expect(hits.first?.matches.contains { $0.text.contains("lighthouse") } == true)
        #expect(TranscriptSearch.search(conversations: await machine.store.agentConversations(), query: "zebra").isEmpty)
        await machine.cleanUp()
    }

    @Test("An agent's refusal is the turn's own words, not a silent end")
    func agentFailure() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(session.id, request: SendRequest(text: "FAIL now", model: "fake/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let stored = try #require(await machine.store.get(session.id))
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(answer.error?.contains("the fake agent was told to fail") == true)
        #expect(answer.parts.isEmpty)
        await machine.cleanUp()
    }

    @Test("A conversation bound to an agent refuses a Claude model rather than mixing the two")
    func bindingHolds() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(session.id, request: SendRequest(text: "hi", model: "fake/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        _ = await machine.store.send(session.id, request: SendRequest(text: "now opus", model: "other/x"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let stored = try #require(await machine.store.get(session.id))
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(answer.error?.contains("Carry it") == true)
        #expect(stored.agent == "fake")
        await machine.cleanUp()
    }

    @Test("A prompt that failed while the agent's run goes on keeps the turn open and closes it with the run's answer")
    func followsARunPastItsPrompt() async throws {
        let machine = try await AgentMachine()
        let watch = ScriptedRunWatch([.going, .going, .going, .over(succeeded: true)])
        await machine.store.attach(runWatches: { _ in watch })
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(session.id, request: SendRequest(text: "hi", model: "fake/fast"))
        try await until(.seconds(30)) { await !machine.store.hasQueuedOrRunningTurn(session.id) }
        await machine.store.attach(agentHistory: { _ in
            [
                Message(id: "u1", role: .user, parts: [.text("hi")], createdAt: Date()),
                Message(id: "a1", role: .assistant, parts: [.text("hello")], createdAt: Date()),
                Message(id: "u2", role: .user, parts: [.text("FAIL now")], createdAt: Date()),
                Message(id: "a2", role: .assistant, parts: [.reasoning("looked")], createdAt: Date()),
                Message(id: "a3", role: .assistant, parts: [.text("the run's own answer")], createdAt: Date()),
            ]
        })

        _ = await machine.store.send(session.id, request: SendRequest(text: "FAIL now", model: "fake/fast"))
        try await until(.seconds(30)) { await watch.readings >= 2 }
        #expect(await machine.store.hasQueuedOrRunningTurn(session.id))
        #expect(await machine.store.summary(session.id)?.active == true)
        try await until(.seconds(30)) { await !machine.store.hasQueuedOrRunningTurn(session.id) }

        let stored = try #require(await machine.store.get(session.id))
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(text(of: answer) == "the run's own answer")
        #expect(answer.parts.count == 2)
        #expect(stored.messages.filter { $0.role == .assistant }.count == 2)
        #expect(!text(of: answer).contains("told to fail"))
        await machine.cleanUp()
    }

    @Test("A followed run that ends badly, or one already over when its prompt failed, says the prompt's failure")
    func followedRunsThatFail() async throws {
        for script in [[AgentRun.going, .over(succeeded: false)], [.over(succeeded: true)]] {
            let machine = try await AgentMachine()
            let watch = ScriptedRunWatch(script)
            await machine.store.attach(runWatches: { _ in watch })
            await machine.store.attach(agentHistory: { _ in nil })
            let session = await machine.store.create(CreateRequest(directory: machine.root.path))
            _ = await machine.store.send(session.id, request: SendRequest(text: "FAIL now", model: "fake/fast"))
            try await until(.seconds(30)) { await !machine.store.hasQueuedOrRunningTurn(session.id) }
            let stored = try #require(await machine.store.get(session.id))
            let answer = try #require(stored.messages.last { $0.role == .assistant })
            #expect(answer.error?.contains("the fake agent was told to fail") == true)
            #expect(await watch.readings == script.count)
            await machine.cleanUp()
        }
    }

    @Test("A turn that fails after work keeps the work and the provider's own reason on its answer")
    func failureAfterWork() async throws {
        let machine = try await AgentMachine()
        let watch = ScriptedRunWatch([.over(succeeded: false)], failure: "vendor/deep is rate-limited upstream.")
        await machine.store.attach(runWatches: { _ in watch })
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(
            session.id, request: SendRequest(text: "WORK then FAIL", model: "fake/fast"))
        try await until(.seconds(30)) { await !machine.store.hasQueuedOrRunningTurn(session.id) }
        let stored = try #require(await machine.store.get(session.id))
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(answer.error == "vendor/deep is rate-limited upstream.")
        #expect(text(of: answer) == "worked first")
        await machine.cleanUp()
    }

    @Test("A hosted agent's model named by its bare id is the conversation's agent's, not another agent")
    func bareAgentModel() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        #expect(await machine.store.agentModel("vendor/deep", in: session.id) == "vendor/deep")
        _ = await machine.store.send(session.id, request: SendRequest(text: "hi", model: "fake/fast"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        #expect(await machine.store.agentModel("vendor/deep", in: session.id) == "fake/vendor/deep")
        #expect(await machine.store.agentModel("fake/deep", in: session.id) == "fake/deep")
        #expect(await machine.store.agentModel("opus", in: session.id) == "opus")
        #expect(await machine.store.agentModel(nil, in: session.id) == nil)

        let queued = await machine.store.agentModel("vendor/deep", in: session.id)
        _ = await machine.store.send(session.id, request: SendRequest(text: "queued next", model: queued))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let stored = try #require(await machine.store.get(session.id))
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(answer.error == nil)
        #expect(stored.agent == "fake")
        await machine.cleanUp()
    }

    @Test("An older client naming a Claude model in an agent's chat keeps talking to the agent")
    func olderClient() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        _ = await machine.store.send(session.id, request: SendRequest(text: "hi", model: "fake/deep"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        _ = await machine.store.send(session.id, request: SendRequest(text: "again", model: "opus"))
        try await until(.seconds(30)) {
            await !machine.store.hasQueuedOrRunningTurn(session.id)
        }
        let stored = try #require(await machine.store.get(session.id))
        #expect(stored.model == "fake/deep")
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(text(of: answer).contains("you said: again"))
        await machine.cleanUp()
    }

    @Test("The models a ready agent offers are listed with the agent as their provider")
    func modelRows() async throws {
        let machine = try await AgentMachine()
        let rows = await machine.agents.modelRows()
        #expect(rows.map(\.id) == ["fast", "deep"])
        #expect(rows.allSatisfy { $0.provider == "fake" && $0.providerName == "Fake" && $0.agent })
        #expect(rows.first?.variants == ["low", "high"])
        await machine.cleanUp()
    }

    @Test("The window an agent's own program states for its models rides the row into the catalog")
    func modelWindowsRideTheRow() async throws {
        let machine = try await AgentMachine(
            proved: false, fixture: "fake-windows-agent.py", agentID: AgentRecipes.ohMyPi,
            agentName: "Oh My Pi", ownProgram: true)
        func windows() async -> [String: Int?] {
            Dictionary(uniqueKeysWithValues: await machine.agents.modelRows().map { ($0.id, $0.contextWindow) })
        }
        _ = try await machine.agents.check(AgentRecipes.ohMyPi)
        #expect(await windows() == ["fast": 131_072, "deep": 524_288])
        try Data().write(to: machine.root.appendingPathComponent("silent"))
        _ = try await machine.agents.check(AgentRecipes.ohMyPi)
        #expect(await windows() == ["fast": 131_072, "deep": 524_288])
        await machine.cleanUp()
    }

    @Test("An agent nobody knows to ask for windows is proved all the same and states none")
    func modelsWithoutWindows() async throws {
        let machine = try await AgentMachine(proved: false)
        _ = try await machine.agents.check("fake")
        let rows = await machine.agents.modelRows()
        #expect(rows.map(\.id) == ["fast", "deep"])
        #expect(rows.allSatisfy { $0.contextWindow == nil })
        await machine.cleanUp()
    }

    @Test("Each program's listing is read by the ids its sessions offer, and only where a limit stands")
    func windowListingsAreRead() {
        let pi = #"{"models":[{"selector":"llama-swap/a","contextWindow":524288},{"selector":"x/b","contextWindow":null},{"selector":"x/c"}]}"#
        #expect(AgentWindowSource.ohMyPiModels.read(Data(pi.utf8)) == ["llama-swap/a": 524_288])
        let open = #"{"data":[{"id":"z-ai/a","providerID":"openrouter","limit":{"context":1048576}},{"id":"b","providerID":"x","limit":{"context":0}},{"id":"c","providerID":"x"}]}"#
        #expect(AgentWindowSource.opencodeAPI.read(Data(open.utf8)) == ["openrouter/z-ai/a": 1_048_576])
        #expect(AgentWindowSource.ohMyPiModels.read(Data("usage: omp".utf8)) == nil)
        #expect(AgentWindowSource.opencodeAPI.read(Data("<!doctype html>".utf8)) == nil)
    }

    @Test("Each model is listed with its own levels, not the levels of the model the proof opened on")
    func modelLevelsPerModel() async throws {
        let machine = try await AgentMachine(proved: false, fixture: "fake-effort-models-agent.py")
        _ = try await machine.agents.check("fake")
        let rows = await machine.agents.modelRows()
        #expect(rows.map(\.id) == ["fast", "deep", "plain", "bare"])
        #expect(rows.map(\.variants) == [
            ["low", "high", "default"],
            ["low", "medium", "high", "xhigh", "max", "default"],
            ["none", "high", "max", "default"],
            nil,
        ])
        await machine.cleanUp()
    }

    @Test("A proof from before per-model levels is proved again and lists each model's own ladder")
    func legacyProofRefreshes() async throws {
        let machine = try await AgentMachine(
            proved: true, fixture: "fake-effort-models-agent.py", legacyProbe: true)
        _ = await machine.agents.report()
        try await until(.seconds(30)) {
            let rows = await machine.agents.modelRows()
            return rows.count == 4
        }
        let rows = await machine.agents.modelRows()
        #expect(rows.map(\.id) == ["fast", "deep", "plain", "bare"])
        #expect(rows.map(\.variants) == [
            ["low", "high", "default"],
            ["low", "medium", "high", "xhigh", "max", "default"],
            ["none", "high", "max", "default"],
            nil,
        ])
        await machine.cleanUp()
    }

    @Test("A proof opens a real session and reads the agent's models and levels")
    func proof() async throws {
        let machine = try await AgentMachine(proved: false)
        let row = try await machine.agents.check("fake")
        #expect(row.state == "ready")
        #expect(row.version == "9.9.9")
        #expect(row.models.map(\.id) == ["fast", "deep"])
        #expect(row.efforts.map(\.id) == ["low", "high"])
        #expect(row.signIn.first?.kind == "terminal")
        await machine.cleanUp()
    }

    @Test("A scheduled run that has nothing new is one plain line, read, and settled quiet")
    func quietRun() async throws {
        let machine = try await AgentMachine()
        let scheduler = Scheduler(
            url: machine.root.appendingPathComponent("schedules.json"), store: machine.store)
        await machine.store.observeTurnEnds { id, note in await scheduler.turnEnded(id, note) }
        let schedule = try await scheduler.create(
            ScheduleDraft(
                text: "QUIET check the news", title: nil, model: "fake/fast", effort: nil,
                directory: machine.root.path, rule: ScheduleRule(kind: "daily", hour: 7, minute: 0),
                timeZone: "UTC", thread: "continue", quiet: true, sessionID: nil, createdBy: "test"))
        #expect(schedule.quiet)
        let first = try await scheduler.runNow(schedule.id)
        let sessionID = try #require(first.sessionID)
        try await until(.seconds(30)) {
            await scheduler.schedule(schedule.id)?.runs.first?.outcome == "answered"
        }
        #expect(await scheduler.schedule(schedule.id)?.runs.first?.outcome == "answered")
        let made = try #require(await machine.store.get(sessionID))
        #expect(made.scheduleID == schedule.id)
        #expect(made.summary.scheduled == true)

        _ = try await scheduler.runNow(schedule.id)
        try await until(.seconds(30)) {
            await scheduler.schedule(schedule.id)?.runs.first?.outcome == "quiet"
        }
        let runs = try #require(await scheduler.schedule(schedule.id)?.runs)
        #expect(runs.map(\.outcome) == ["quiet", "answered"])
        #expect(runs.allSatisfy { $0.sessionID == sessionID })
        let stored = try #require(await machine.store.get(sessionID))
        let user = try #require(stored.messages.last { $0.role == .user })
        #expect(text(of: user) == "QUIET check the news")
        let answer = try #require(stored.messages.last { $0.role == .assistant })
        #expect(text(of: answer) == SessionStore.nothingNewLine)
        let marked = await machine.store.stampingMarks([stored.summary])
        let readAt = try #require(marked.first?.readAt)
        #expect(readAt >= stored.updatedAt.addingTimeInterval(-1))
        await machine.cleanUp()
    }

    @Test("A message queued behind an agent's turn is sent to the agent when that turn ends")
    func queuedAgentTurn() async throws {
        let machine = try await AgentMachine()
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        let first = await machine.store.send(
            session.id, request: SendRequest(text: "first one", model: "fake/fast"))
        #expect(first == .started)
        _ = await machine.store.send(session.id, request: SendRequest(text: "second one", model: "fake/fast"))
        try await until(.seconds(30)) {
            let busy = await machine.store.hasQueuedOrRunningTurn(session.id)
            let stored = await machine.store.get(session.id)
            return !busy && stored?.messages.filter { $0.role == .assistant }.count == 2
        }
        let stored = try #require(await machine.store.get(session.id))
        let answers = stored.messages.filter { $0.role == .assistant }.map(text(of:))
        #expect(answers.count == 2)
        #expect(answers.first?.contains("you said: first one") == true)
        #expect(answers.last?.contains("you said: second one") == true)
        await machine.cleanUp()
    }

    @Test("A command Oh My Pi ran is its command and what it printed, once")
    func ompCommand() {
        let call: [String: Any] = [
            "toolCallId": "call_1", "name": "bash", "title": "$ echo hello", "kind": "execute",
            "status": "completed", "rawInput": ["command": "echo hello"],
            "rawOutput": ["content": [["type": "text", "text": "hello\n"]], "details": ["wallTimeMs": 25.8]],
            "content": [
                ["type": "content", "content": ["type": "text", "text": "$ echo hello"]],
                ["type": "content", "content": ["type": "text", "text": "hello\n"]],
                ["type": "content", "content": ["type": "text", "text": "hello"]],
            ],
        ]
        let named = AcpTranslator.named(call)
        #expect(named.0 == "Bash")
        #expect(named.1["command"] as? String == "echo hello")
        #expect(named.1["description"] == nil)
        #expect(AcpTranslator.output(call) == "hello")
    }

    @Test("A call of no kind titled with a Claude tool's name is drawn as that tool")
    func claudeNamedCalls() throws {
        let written = AcpTranslator.named([
            "kind": "other", "title": "write",
            "rawInput": ["file_path": "/repo/hello.txt", "content": "hi"],
        ])
        #expect(written.0 == "Write")
        #expect(written.1["file_path"] as? String == "/repo/hello.txt")
        #expect(written.1["content"] as? String == "hi")

        let shell = AcpTranslator.named([
            "kind": "other", "title": "bash",
            "rawInput": ["command": "cat hello.txt", "description": "Show the file"],
        ])
        #expect(shell.0 == "Bash")
        #expect(shell.1["command"] as? String == "cat hello.txt")

        let search = AcpTranslator.named([
            "kind": "other", "title": "web_search", "rawInput": ["queries": ["swift 6.3", "swift 7"]],
        ])
        #expect(search.0 == "WebSearch")
        #expect(search.1["query"] as? String == "swift 6.3")

        let todos = AcpTranslator.named([
            "kind": "other", "title": "todo_write",
            "rawInput": ["todos": [["content": "Read the spec", "status": "in_progress"]]],
        ])
        #expect(todos.0 == "TodoWrite")
        let task = try #require((todos.1["todos"] as? [[String: Any]])?.first)
        #expect(task["activeForm"] as? String == "Read the spec")
        #expect(task["status"] as? String == "in_progress")

        let skill = AcpTranslator.named(["kind": "other", "title": "skill_view", "rawInput": ["name": "x"]])
        #expect(skill.0 == "skill_view")
    }

    @Test("DeepSeek Harness runs its own ACP profile, from PATH or through npx")
    func deepSeekHarnessRecipe() throws {
        let recipe = try #require(AgentRecipes.recipe("deepseek-harness"))
        #expect(recipe.commands == ["dsh"])
        #expect(recipe.args == ["--profile", "acp"])
        #expect(recipe.fallback == .npx(package: "@deepseek-ai/dsh", args: ["--profile", "acp"], env: [:]))
        #expect(recipe.keys.map(\.env) == ["DEEPSEEK_API_KEY"])
    }

    @Test("DeepSeek Harness is taught the ultracode word and its workflow tool")
    func deepseekUltracodeGuidance() {
        let patch = DshTitles.profilePatch
        #expect(patch.contains("- id: system-prompt"))
        #expect(patch.contains("personaPrefix: 'You are a coding agent powered by the {{model}} model.'"))
        #expect(patch.contains("ultracode"))
        #expect(patch.contains("workflow tool"))
        #expect(patch.contains("subagent"))
    }
}

/// An agent's record of its runs, told in advance: each reading answers the next entry and the
/// last one from then on.
private actor ScriptedRunWatch: AgentRunWatch {
    private let script: [AgentRun]
    private let words: String?
    private(set) var readings = 0

    init(_ script: [AgentRun], failure: String? = nil) {
        self.script = script
        words = failure
    }

    func failure(in sessionID: String, since began: Date) async -> String? { words }

    func run(in sessionID: String) async -> AgentRun? {
        defer { readings += 1 }
        return script[min(readings, script.count - 1)]
    }
}
