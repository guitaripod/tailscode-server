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

    private static var launch: [[String: Any]] { [
        [
            "type": "custom", "customType": "tool_execution_start",
            "timestamp": "2026-12-16T04:45:33.943Z",
            "data": [
                "toolCallId": "call_1", "toolName": "bash",
                "startedAt": "2026-12-16T04:45:33.943Z",
                "intent": "Building and installing Crucible",
                "args": ["command": "linux/scripts/install.sh 2>&1 | tail -15"],
            ],
        ],
        [
            "type": "message",
            "timestamp": "2026-12-16T04:45:33.945Z",
            "message": [
                "role": "toolResult", "toolCallId": "call_1", "toolName": "bash",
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

    @Test("The wake prompt asks the agent to read its result and report, not start over")
    func wakeWords() {
        let job = AgentBackgroundJob(id: "bg_2", label: "Building", startedAt: Date(), finishedAt: Date())
        let prompt = AgentBackgroundWords.wakePrompt(for: [job])
        #expect(prompt.contains("bg_2"))
        #expect(prompt.contains("Do not start the work over."))
        #expect(AgentBackgroundWords.wakeDisplay(for: [job]) == "Background job bg_2 finished. Picking it back up.")
    }

    @Test("A finished result notice picks the work back up for an ACP conversation nobody typed into")
    func wakesOnResult() async throws {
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
        defer { Task { await store.shutdownProcesses() } }

        let transcript = root.appendingPathComponent(
            "omp-sessions/-project/2026-12-16T04-44-49-744Z_fake-1.jsonl")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.rows(Self.launch).write(to: transcript)

        let session = await store.create(CreateRequest(directory: root.path))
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
            "timestamp": "2026-12-16T04:49:39.995Z",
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
