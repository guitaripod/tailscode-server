import Foundation
import Testing

@testable import tailscode_server

@Suite("Oh My Pi background work")
struct OmpBackgroundTests {
    private static func rows(_ objects: [[String: Any]]) -> Data {
        let lines = objects.compactMap { object -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            return text
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static var launch: [[String: Any]] { launch(at: "2026-12-16T04:45:33.943Z", call: "call_1") }

    private static func launch(at stamp: String, call: String) -> [[String: Any]] { [
        [
            "type": "custom", "customType": "tool_execution_start",
            "timestamp": stamp,
            "data": [
                "toolCallId": call, "toolName": "bash",
                "startedAt": stamp,
                "intent": "Building and installing Crucible",
                "args": ["command": "linux/scripts/install.sh 2>&1 | tail -15"],
            ],
        ],
        [
            "type": "message",
            "timestamp": stamp,
            "message": [
                "role": "toolResult", "toolCallId": call, "toolName": "bash",
                "content": [
                    [
                        "type": "text",
                        "text":
                            "Backgrounded as job bg_2 (killed once it has run 3600s in total); its output is injected into the conversation as a follow-up the moment it finishes.",
                    ]
                ],
                "details": ["async": ["state": "running", "jobId": "bg_2", "type": "bash"]],
            ],
        ],
    ] }

    @Test("A launch banner names a live job with the intent of the call that started it")
    func liveJob() {
        let jobs = OmpBackground.read(rows: Self.rows(Self.launch))
        #expect(jobs.count == 1)
        let job = jobs[0]
        #expect(job.id == "bg_2")
        #expect(job.label == "Building and installing Crucible")
        #expect(job.isLive)
        #expect(job.startedAt == BridgeTimestamps.date("2026-12-16T04:45:33.943Z"))
    }

    @Test("The async result notice ends the job with its outcome")
    func resultNotice() {
        var rows = Self.launch
        rows.append([
            "type": "custom_message", "customType": "async-result",
            "timestamp": "2026-12-16T04:49:39.995Z",
            "details": [
                "jobs": [
                    ["jobId": "bg_2", "type": "bash", "status": "completed", "label": "install.sh"]
                ]
            ],
        ])
        let jobs = OmpBackground.read(rows: Self.rows(rows))
        #expect(jobs.count == 1)
        #expect(jobs[0].outcome == "completed")
        #expect(jobs[0].finishedAt == BridgeTimestamps.date("2026-12-16T04:49:39.995Z"))
        #expect(!jobs[0].isLive)
    }

    @Test("A wait report ends a job that finished while the turn was watching it")
    func waitReportEndsJob() {
        var rows = Self.launch
        rows.append([
            "type": "message",
            "timestamp": "2026-12-16T04:49:12.492Z",
            "message": [
                "role": "toolResult", "toolCallId": "call_2", "toolName": "wait",
                "content": [
                    [
                        "type": "text",
                        "text":
                            "## Completed (1)\n\n### bg_2 [bash] — completed\nIntent: Building and installing Crucible",
                    ]
                ],
                "details": [
                    "op": "wait",
                    "jobs": [
                        [
                            "id": "bg_2", "type": "bash", "status": "completed",
                            "label": "install.sh", "intent": "Building and installing Crucible",
                        ]
                    ],
                ],
            ],
        ])
        let jobs = OmpBackground.read(rows: Self.rows(rows))
        #expect(jobs.count == 1)
        #expect(jobs[0].outcome == "completed")
        #expect(jobs[0].finishedAt == BridgeTimestamps.date("2026-12-16T04:49:12.492Z"))
        #expect(!jobs[0].isLive)
    }

    @Test("A cancellation snapshot ends a job that never got a result notice")
    func cancellation() {
        var rows = Self.launch
        rows.append([
            "type": "message",
            "timestamp": "2026-12-16T04:45:33.633Z",
            "message": [
                "role": "toolResult", "toolCallId": "call_2", "toolName": "write",
                "content": [["type": "text", "text": "## Cancelled (1)\n\n- Cancelled background job bg_2."]],
                "details": [
                    "proc": [
                        "jobs": [
                            [
                                "id": "bg_2", "type": "bash", "status": "cancelled",
                                "intent": "Building and installing Crucible",
                            ]
                        ],
                        "cancelled": [["id": "bg_2", "status": "cancelled"]],
                    ]
                ],
            ],
        ])
        let jobs = OmpBackground.read(rows: Self.rows(rows))
        #expect(jobs.count == 1)
        #expect(jobs[0].outcome == "cancelled")
        #expect(!jobs[0].isLive)
    }

    private static func exit(at stamp: String) -> [String: Any] {
        [
            "type": "custom", "customType": "session_exit", "timestamp": stamp,
            "data": ["reason": "sigterm", "kind": "signal", "recordedAt": stamp],
        ]
    }

    private static func result(of id: String, at stamp: String) -> [String: Any] {
        [
            "type": "custom_message", "customType": "async-result", "timestamp": stamp,
            "details": ["jobs": [["jobId": id, "type": "bash", "status": "completed"]]],
        ]
    }

    @Test("A job its agent was still running when it exited is lost, and is nothing to report")
    func exitEndsJobs() {
        let jobs = OmpBackground.read(
            rows: Self.rows(Self.launch + [Self.exit(at: "2026-12-16T05:00:00.000Z")]))
        #expect(jobs.count == 1)
        #expect(!jobs[0].isLive)
        #expect(!jobs[0].hasResult)
        #expect(jobs[0].outcome == AgentBackgroundJob.lost)
        #expect(jobs[0].finishedAt == BridgeTimestamps.date("2026-12-16T05:00:00.000Z"))
    }

    @Test("A name used again after an exit is a new job, with its own start and its own end")
    func reusedName() throws {
        let before = Self.launch + [Self.result(of: "bg_2", at: "2026-12-16T04:50:00.000Z")]
        let again = before + [Self.exit(at: "2026-12-16T05:00:00.000Z")]
            + Self.launch(at: "2026-12-16T06:00:00.000Z", call: "call_9")
        let running = try #require(OmpBackground.read(rows: Self.rows(again)).first)
        #expect(running.isLive)
        #expect(running.startedAt == BridgeTimestamps.date("2026-12-16T06:00:00.000Z"))
        let ended = OmpBackground.read(
            rows: Self.rows(again + [Self.result(of: "bg_2", at: "2026-12-16T06:10:00.000Z")]))
        #expect(ended.count == 1)
        #expect(ended[0].hasResult)
        #expect(ended[0].finishedAt == BridgeTimestamps.date("2026-12-16T06:10:00.000Z"))
    }

    @Test("A launch written down twice is one job, and stays ended")
    func repeatedLaunch() {
        let rows = Self.launch + [Self.result(of: "bg_2", at: "2026-12-16T04:50:00.000Z")] + Self.launch
        let jobs = OmpBackground.read(rows: Self.rows(rows))
        #expect(jobs.count == 1)
        #expect(!jobs[0].isLive)
    }

    @Test("A search or a file that quotes a launch banner starts no job; a script's own banner does")
    func quotedBanner() {
        func row(_ tool: String, _ text: String) -> [String: Any] {
            [
                "type": "message", "timestamp": "2026-12-16T04:45:33.945Z",
                "message": [
                    "role": "toolResult", "toolCallId": "call_\(tool)", "toolName": tool,
                    "content": [["type": "text", "text": text]], "details": [String: Any](),
                ],
            ]
        }
        let quoted = [
            row("grep", "12: Backgrounded as job bg_5; result will be delivered automatically"),
            row("bash", "return`Backgrounded as job ${e}${n}; its output is injected"),
            row("eval", "return`Backgrounded as job ${e}${n}; its output is injected"),
        ]
        #expect(OmpBackground.read(rows: Self.rows(quoted)).isEmpty)
        let started = OmpBackground.read(
            rows: Self.rows([row("eval", "===\n\nBackgrounded as job bg_7; result will be delivered automatically")]))
        #expect(started.map(\.id) == ["bg_7"])
    }

    @Test("A job lives in the process that started it, whatever the record says")
    func standing() {
        let launched = Date(timeIntervalSince1970: 1_000_000)
        let job = AgentBackgroundJob(id: "bg_2", label: nil, startedAt: launched)
        #expect(job.standing(in: launched.addingTimeInterval(-5)).isLive)
        #expect(job.standing(in: launched.addingTimeInterval(5)).outcome == AgentBackgroundJob.lost)
        #expect(job.standing(in: nil).outcome == AgentBackgroundJob.lost)
        #expect(AgentBackgroundJob(id: "bg_3").standing(in: launched).isLive)
        var done = job
        done.finishedAt = launched.addingTimeInterval(1)
        done.outcome = "completed"
        #expect(done.standing(in: nil) == done)
    }

    @Test("The wake prompt asks the agent to read its result and report, not start over")
    func wakeWords() {
        let job = AgentBackgroundJob(id: "bg_2", label: "Building", startedAt: Date(), finishedAt: Date())
        let prompt = AgentBackgroundWords.wakePrompt(for: [job])
        #expect(prompt.contains("bg_2"))
        #expect(prompt.contains("Do not start the work over."))
        #expect(AgentBackgroundWords.wakeDisplay(for: [job]) == "Background job bg_2 finished. Picking it back up.")
    }

    /// A bridge whose Oh My Pi is the scripted agent, with the transcript that agent's first
    /// session would write.
    private struct Machine {
        let root: URL
        let store: SessionStore
        let transcript: URL

        func write(_ rows: [[String: Any]]) throws {
            try OmpBackgroundTests.rows(rows).write(to: transcript)
        }

        func say(_ text: String, in id: String) async throws {
            _ = await store.send(id, request: SendRequest(text: text, model: "omp/fast"))
            try await until(.seconds(30)) { await !store.hasQueuedOrRunningTurn(id) }
        }

        func lastAnswer(_ id: String) async -> String {
            await store.get(id)?.messages.last { $0.role == .assistant }?.parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined() ?? ""
        }

        func cleanUp() async {
            await store.shutdownProcesses()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static func machine() async throws -> Machine {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("omp-bg-\(UUID().uuidString)", isDirectory: true)
        let agentsDirectory = root.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agentsDirectory, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake-acp-agent.py").path
        var ledger = AgentLedger()
        ledger.added = [AgentRecipes.ohMyPi]
        ledger.custom[AgentRecipes.ohMyPi] = AgentLedger.CustomAgent(
            name: "Oh My Pi", command: "python3", args: [fixture])
        ledger.probes[AgentRecipes.ohMyPi] = AgentLedger.Probe(
            state: "ready", checkedAt: Date(), version: "9.9.9",
            models: [.init(id: "fast", name: "Fast")], currentModel: "fast", efforts: [],
            failure: nil, authMethods: [])
        ledger.write(to: agentsDirectory.appendingPathComponent("state.json"))
        let agents = AgentService(
            home: NSHomeDirectory(), stateDirectory: root, fetchRegistry: { nil })
        let sessionsRoot = root.appendingPathComponent("omp-sessions").path
        let runner = ClaudeRunner(
            claudePath: "/bin/false", workdir: root.path, permissionMode: "default")
        let store = SessionStore(
            runner: runner,
            defaults: MachineDefaults(
                modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path,
            agentFollowInterval: 0.05, ompSessionsRoot: sessionsRoot)
        await store.attach(agents: agents)
        let transcript = root.appendingPathComponent(
            "omp-sessions/-project/2026-12-16T04-44-49-744Z_fake-1.jsonl")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        return Machine(root: root, store: store, transcript: transcript)
    }

    /// The time as the agent writes it down, to the millisecond.
    private static func now() -> String {
        Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
    }

    /// Whether a process whose command line holds `needle` is alive.
    private static func isRunning(_ needle: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-f", needle]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? Spawning.serialized({ try process.runAllowingBusyExecutable() })) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    @Test("A job that died with an earlier process no longer keeps the chat looking busy")
    func deadJobIsNotCarried() async throws {
        let machine = try await Self.machine()
        try machine.write(Self.launch)
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        try await machine.say("hello", in: session.id)
        _ = await machine.store.pulse()
        #expect(await machine.store.backgroundWork(for: session.id) == nil)
        #expect(await machine.store.turnsInFlight(activeClaudeIDs: []) == 0)
        #expect(await machine.store.stopBackgroundWork(session.id).refusal == "Nothing is running in the background.")
        await machine.cleanUp()
    }

    @Test("Stopping background work ends an agent's jobs, says so, and tells the agent")
    func stopEndsAgentJobs() async throws {
        let machine = try await Self.machine()
        let token = "held-\(UUID().uuidString)"
        let session = await machine.store.create(CreateRequest(directory: machine.root.path))
        try await machine.say("one", in: session.id)
        try machine.write(Self.launch(at: Self.now(), call: "call_1"))
        try await machine.say("HOLD A SHELL \(token)", in: session.id)
        try await until(.seconds(20)) { Self.isRunning("echo \(token)") }
        #expect(await machine.store.backgroundWork(for: session.id)?.tasks == 1)

        let result = await machine.store.stopBackgroundWork(session.id)
        #expect(result.ended == 1)
        #expect(result.refusal == nil)
        #expect(!Self.isRunning("echo \(token)"))
        #expect(await machine.store.backgroundWork(for: session.id) == nil)
        #expect(await machine.store.turnsInFlight(activeClaudeIDs: []) == 0)
        let notice = await machine.lastAnswer(session.id)
        #expect(notice.contains("Stopped background work"))
        #expect(notice.contains("Building and installing Crucible"))

        try await machine.say("WHAT WERE YOU TOLD", in: session.id)
        let told = await machine.lastAnswer(session.id)
        #expect(told.contains("The person stopped the background job you had left running: bg_2"))
        _ = await machine.store.pulse()
        #expect(await machine.store.backgroundWork(for: session.id) == nil)
        await machine.cleanUp()
    }

    @Test("A finished result notice picks the work back up for an ACP conversation nobody typed into")
    func wakesOnResult() async throws {
        let machine = try await Self.machine()
        let (root, store, transcript) = (machine.root, machine.store, machine.transcript)
        defer { Task { await store.shutdownProcesses() } }
        let session = await store.create(CreateRequest(directory: root.path))
        try await machine.say("hello", in: session.id)
        try machine.write(Self.launch(at: Self.now(), call: "call_1"))

        let outcome = await store.send(
            session.id, request: SendRequest(text: "START BACKGROUND", model: "omp/fast"))
        #expect(outcome == .started)
        try await until(.seconds(20)) {
            await !store.hasQueuedOrRunningTurn(session.id)
        }
        let carried = try #require(await store.backgroundWork(for: session.id))
        #expect(carried.tasks == 1)
        #expect(carried.task == "Building and installing Crucible")
        #expect(carried.since != nil)
        #expect(await store.turnsInFlight(activeClaudeIDs: []) == 1)

        let notice: [String: Any] = [
            "type": "custom_message", "customType": "async-result",
            "timestamp": Self.now(),
            "details": [
                "jobs": [
                    ["jobId": "bg_2", "type": "bash", "status": "completed", "label": "install.sh"]
                ]
            ],
        ]
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("\n" + (try Self.line(notice))).utf8))
        try handle.close()
        _ = await store.pulse()
        try await until(.seconds(20)) {
            let work = await store.backgroundWork(for: session.id)
            let role = await store.get(session.id)?.messages.last?.role
            let running = await store.hasQueuedOrRunningTurn(session.id)
            return work == nil && !running && role == .assistant
        }
        let stored = try #require(await store.get(session.id))
        let replies = stored.messages.filter { $0.role == .assistant }
        let last = replies.last?.parts.compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined() ?? ""
        #expect(last.contains("Checked it and it is done."))
        let said = stored.messages.compactMap { message -> String? in
            guard message.role == .assistant else { return nil }
            return message.parts.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined()
        }
        #expect(said.contains("Background job `bg_2` finished — picking the work back up."))
        #expect(await store.backgroundWork(for: session.id) == nil)
        #expect(await store.turnsInFlight(activeClaudeIDs: []) == 0)
    }

    private static func line(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}

private func until(_ limit: Duration, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    Issue.record("timed out waiting for condition")
}
