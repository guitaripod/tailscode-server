import Crypto
import Foundation
import Testing

@testable import tailscode_server

/// Peer work moves a project between machines with git alone and hands changes back as patches.
/// These pin each step on real repositories in a scratch folder: a lead and a peer machine are
/// two clones of one bare origin.
@Suite("Peers")
struct PeerTests {
    final class Machines {
        let root: URL
        let origin: String
        let lead: String
        let peer: String

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("peers-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            origin = root.appendingPathComponent("origin.git").path
            lead = root.appendingPathComponent("lead").path
            peer = root.appendingPathComponent("peer").path
            #expect(PeerGit.run(["init", "--bare", "-q", "-b", "master", origin], in: root.path).succeeded)
            #expect(PeerGit.run(["clone", "-q", origin, lead], in: root.path).succeeded)
            Self.configure(lead)
            try Self.write(lead, "App.swift", "let a = 1\nlet b = 2\nlet c = 3\n")
            try Self.write(lead, "README.md", "hello\n")
            #expect(PeerGit.run(["add", "-A"], in: lead).succeeded)
            #expect(PeerGit.run(["commit", "-q", "-m", "first"], in: lead).succeeded)
            #expect(PeerGit.run(["push", "-q", "origin", "master"], in: lead).succeeded)
            #expect(PeerGit.run(["clone", "-q", origin, peer], in: root.path).succeeded)
            Self.configure(peer)
        }

        static func configure(_ folder: String) {
            _ = PeerGit.run(["config", "user.email", "t@example.com"], in: folder)
            _ = PeerGit.run(["config", "user.name", "T"], in: folder)
        }

        static func write(_ folder: String, _ path: String, _ text: String) throws {
            let url = URL(fileURLWithPath: folder).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        static func read(_ folder: String, _ path: String) -> String? {
            try? String(contentsOfFile: folder + "/" + path, encoding: .utf8)
        }

        var scratch: URL { root.appendingPathComponent("scratch") }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test("a remote is one repository whatever the protocol")
    func remotes() {
        let forms = [
            "git@github.com:guitaripod/Tailscode.git",
            "https://github.com/guitaripod/Tailscode",
            "ssh://git@ssh.github.com:443/guitaripod/tailscode.git",
            "https://user@github.com/guitaripod/Tailscode.git/",
        ]
        #expect(Set(forms.map(PeerTree.normalizedRemote)) == ["github.com/guitaripod/tailscode"])
        #expect(PeerTree.normalizedRemote("git@gitlab.com:a/b.git") != PeerTree.normalizedRemote("git@github.com:a/b.git"))
    }

    @Test("secrets never travel")
    func secrets() {
        for path in [".env", ".env.local", "prod.env", "keys/id_ed25519", "cert.p12", "AuthKey.p8", "a/b.pem", "credentials.json"] {
            #expect(PeerTree.looksSecret(path), "\(path)")
        }
        for path in ["App.swift", "environment.md", "README.md", "keyboard.swift"] {
            #expect(!PeerTree.looksSecret(path), "\(path)")
        }
    }

    @Test("the lead's tree reaches another machine exactly, untracked files in and secrets out, and the change comes back")
    func carryAndReturn() throws {
        let machines = try Machines()
        try Machines.write(machines.lead, "App.swift", "let a = 1\nlet b = 20\nlet c = 3\n")
        try Machines.write(machines.lead, "New.swift", "struct New {}\n")
        try Machines.write(machines.lead, ".env", "TOKEN=secret\n")
        _ = PeerGit.run(["add", "App.swift"], in: machines.lead)
        let staged = PeerGit.run(["diff", "--cached", "--name-only"], in: machines.lead).trimmed

        let snapshot = try PeerTree.snapshot(of: machines.lead, scratch: machines.scratch).get()
        #expect(snapshot.files == 2)
        #expect(snapshot.left == [".env"])
        #expect(!snapshot.diff.contains("TOKEN"))
        #expect(PeerGit.run(["diff", "--cached", "--name-only"], in: machines.lead).trimmed == staged)

        let worktree = machines.root.appendingPathComponent("runs/one").path
        let base = try PeerTree.prepare(
            root: machines.peer, path: worktree, head: snapshot.head, bundle: nil, baseDiffs: [snapshot.diff],
            extraDiffs: [], scratch: machines.scratch
        ).get()
        #expect(Machines.read(worktree, "App.swift") == "let a = 1\nlet b = 20\nlet c = 3\n")
        #expect(Machines.read(worktree, "New.swift") == "struct New {}\n")
        #expect(Machines.read(worktree, ".env") == nil)

        try Machines.write(worktree, "App.swift", "let a = 1\nlet b = 20\nlet c = 30\n")
        try Machines.write(worktree, "Tests.swift", "func test() {}\n")
        try Machines.write(worktree, "Sources/__pycache__/app.cpython-314.pyc", "litter")
        try Machines.write(worktree, ".DS_Store", "litter")
        try Machines.write(worktree, "deploy/.env", "TOKEN=made-there\n")
        let captured = try #require(PeerTree.capture(path: worktree, base: base))
        #expect(Set(captured.files.files.map(\.path)) == ["App.swift", "Tests.swift"])
        #expect(captured.files.added == 2)
        #expect(captured.files.removed == 1)
        PeerTree.remove(worktree: worktree, root: machines.peer)
        #expect(!FileManager.default.fileExists(atPath: worktree))
        #expect(!PeerGit.run(["worktree", "list"], in: machines.peer).text.contains("runs/one"))

        let applied = PeerTree.apply(patch: captured.patch, to: machines.lead, only: nil, scratch: machines.scratch)
        #expect(applied.refused == nil)
        #expect(applied.conflicts.isEmpty)
        #expect(Machines.read(machines.lead, "App.swift") == "let a = 1\nlet b = 20\nlet c = 30\n")
        #expect(Machines.read(machines.lead, "Tests.swift") == "func test() {}\n")
        #expect(PeerGit.run(["diff", "--cached", "--name-only"], in: machines.lead).trimmed == staged)
        #expect(PeerGit.run(["log", "--oneline"], in: machines.lead).text.split(separator: "\n").count == 1)
    }

    @Test("commits the other machine's origin lacks travel as a bundle")
    func bundles() throws {
        let machines = try Machines()
        try Machines.write(machines.lead, "Local.swift", "let local = true\n")
        _ = PeerGit.run(["add", "-A"], in: machines.lead)
        _ = PeerGit.run(["commit", "-q", "-m", "unpushed"], in: machines.lead)
        let snapshot = try PeerTree.snapshot(of: machines.lead, scratch: machines.scratch).get()
        let bundle = try #require(try PeerTree.bundle(of: machines.lead, head: snapshot.head, scratch: machines.scratch).get())
        let worktree = machines.root.appendingPathComponent("runs/two").path
        let failed = PeerTree.prepare(
            root: machines.peer, path: worktree, head: snapshot.head, bundle: nil, baseDiffs: [], extraDiffs: [],
            scratch: machines.scratch)
        guard case .failure = failed else {
            Issue.record("a commit nobody sent should not be found")
            return
        }
        _ = try PeerTree.prepare(
            root: machines.peer, path: worktree, head: snapshot.head, bundle: bundle, baseDiffs: [], extraDiffs: [],
            scratch: machines.scratch
        ).get()
        #expect(Machines.read(worktree, "Local.swift") == "let local = true\n")
        PeerTree.remove(worktree: worktree, root: machines.peer)

        _ = PeerGit.run(["push", "-q", "origin", "master"], in: machines.lead)
        #expect(try PeerTree.bundle(of: machines.lead, head: snapshot.head, scratch: machines.scratch).get() == nil)
    }

    @Test("a checker's copy holds the change unstaged on the lead's tree")
    func checkerCopy() throws {
        let machines = try Machines()
        try Machines.write(machines.lead, "README.md", "hello\nlead\n")
        let snapshot = try PeerTree.snapshot(of: machines.lead, scratch: machines.scratch).get()
        let change = """
            diff --git a/App.swift b/App.swift
            --- a/App.swift
            +++ b/App.swift
            @@ -1,3 +1,3 @@
             let a = 1
            -let b = 2
            +let b = 200
             let c = 3

            """
        let worktree = machines.root.appendingPathComponent("runs/check").path
        _ = try PeerTree.prepare(
            root: machines.peer, path: worktree, head: snapshot.head, bundle: nil, baseDiffs: [snapshot.diff],
            extraDiffs: [change], scratch: machines.scratch
        ).get()
        let seen = PeerGit.run(["diff", "--name-only"], in: worktree).trimmed
        #expect(seen == "App.swift")
        #expect(Machines.read(worktree, "README.md") == "hello\nlead\n")
        PeerTree.remove(worktree: worktree, root: machines.peer)
    }

    @Test("a change that no longer fits merges three ways, markers where it must, the index untouched")
    func conflicts() throws {
        let machines = try Machines()
        let snapshot = try PeerTree.snapshot(of: machines.lead, scratch: machines.scratch).get()
        let worktree = machines.root.appendingPathComponent("runs/three").path
        let base = try PeerTree.prepare(
            root: machines.lead, path: worktree, head: snapshot.head, bundle: nil, baseDiffs: [snapshot.diff],
            extraDiffs: [], scratch: machines.scratch
        ).get()
        try Machines.write(worktree, "App.swift", "let a = 1\nlet b = 9\nlet c = 3\n")
        let captured = try #require(PeerTree.capture(path: worktree, base: base))
        PeerTree.remove(worktree: worktree, root: machines.lead)
        try Machines.write(machines.lead, "App.swift", "let a = 1\nlet b = 7\nlet c = 3\n")
        let applied = PeerTree.apply(patch: captured.patch, to: machines.lead, only: nil, scratch: machines.scratch)
        #expect(applied.conflicts == ["App.swift"])
        #expect(Machines.read(machines.lead, "App.swift")?.contains("<<<<<<<") == true)
        #expect(PeerGit.run(["diff", "--cached", "--name-only"], in: machines.lead).trimmed.isEmpty)
    }

    @Test("copies spread into handles and a later roster keeps the earlier peers")
    func roster() {
        let server = PeerServer(id: "arch", name: "arch", address: "http://arch:4098")
        let qwen = PeerEntry(handle: "Qwen", name: "Qwen", server: server, model: "omp/qwen", role: .work, copies: 9)
        let neon = PeerEntry(handle: "neon", name: "Neon", server: server, model: "opencode/gemini", role: .check)
        let merged = PeerRoster.merged(PeerRoster.merged([], with: [qwen]), with: [neon])
        #expect(merged.map(\.handle) == ["qwen", "neon"])
        #expect(merged[0].copies == PeerRoster.copyLimit)
        #expect(PeerRoster.expanded(merged).map(\.handle) == ["qwen-1", "qwen-2", "qwen-3", "qwen-4", "neon"])
        #expect(PeerRoster.handle(" GPT 6.3 Astra! ") == "gpt-6.3-astra")
        let block = PeerRoster.block(lead: "Opus \"4.8\"", machine: "macbook", entries: [neon], folders: [:])
        #expect(block.hasPrefix("<peers lead=\"Opus '4.8'\" machine=\"macbook\">"))
        #expect(block.contains("@neon: opencode/gemini on arch, role check"))
        #expect(block.hasSuffix("</peers>"))
    }

    @Test("the verdict is the checker's last VERDICT line")
    func verdicts() {
        #expect(PeerVerdict.read("Looks fine.\nVERDICT: pass") == .pass)
        #expect(PeerVerdict.read("**Verdict:** concerns, the timing assert flakes") == .concerns)
        #expect(PeerVerdict.read("VERDICT: pass\nOn second look:\n`VERDICT: fail`") == .fail)
        #expect(PeerVerdict.read("I would pass this.") == nil)
    }

    @Test("a provider's refusal handed back as the whole answer is a failure, and a real answer quoting one is not")
    func providerRefusals() {
        let balance = "402 Insufficient Balance (request_id: 0edd) (type=insufficient_balance_error param=x)"
        #expect(PeerAnswer.providerFailure(balance) == balance)
        #expect(PeerAnswer.providerFailure("  429 Too Many Requests\n") == "429 Too Many Requests")
        #expect(PeerAnswer.providerFailure("Overloaded (type=overloaded_error)") != nil)
        let ollama = "HTTP 402 from https://ollama.com/api/chat\nAdd usage credits or subscribe: https://ollama.com/plans"
        #expect(PeerAnswer.providerFailure(ollama) == ollama)
        #expect(PeerAnswer.providerFailure("200 tests pass after the fix.") == nil)
        #expect(PeerAnswer.providerFailure("404 lines went; the parser is one file now.") == nil)
        #expect(PeerAnswer.providerFailure("Fixed median.\n\nThe API used to answer 500 Internal Server Error.") == nil)
        #expect(PeerAnswer.providerFailure("") == nil)
    }

    @Test("a grant speaks for one lead, for a day, until taken back")
    func grants() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keys = PeerKeys(stateDirectory: folder)
        let now = Date()
        let answer = await keys.grant(leadSession: "lead-1", machine: "macbook", now: now)
        #expect(await keys.leadSession(of: answer.grant, now: now) == "lead-1")
        #expect(await keys.leadSession(of: answer.grant, now: now.addingTimeInterval(PeerKeys.grantLife + 1)) == nil)
        var forged = answer.grant
        let last = forged.removeLast()
        forged.append(last == "0" ? "1" : "0")
        #expect(await keys.leadSession(of: forged, now: now) == nil)
        let again = PeerKeys(stateDirectory: folder)
        #expect(await again.leadSession(of: answer.grant, now: now) == "lead-1")
        #expect(await again.admitsLead(session: "lead-1", token: await keys.leadToken(for: "lead-1")))
        #expect(await !again.admitsLead(session: "lead-2", token: await keys.leadToken(for: "lead-1")))
        await again.revoke(leadSession: "lead-1")
        #expect(await again.leadSession(of: answer.grant, now: now) == nil)
    }

    @Test("a peer never gets more leave than either machine gives")
    func permissions() {
        #expect(SessionStore.narrower("default", than: "bypassPermissions") == "default")
        #expect(SessionStore.narrower("bypassPermissions", than: "default") == nil)
        #expect(SessionStore.narrower("bypassPermissions", than: "bypassPermissions") == nil)
        #expect(SessionStore.narrower(nil, than: "default") == nil)
    }

    @Test("the lead's Claude is started with the peer tools and a reader without its editing tools")
    func claudeArguments() {
        let tools = PeersMCP.Launch(executable: "/bin/server", bridge: "http://127.0.0.1:4098", session: "s", token: "t")
        var launch = ClaudeLaunch(resume: nil, fork: false, directory: "/tmp", ultracode: false)
        launch.peerTools = tools
        launch.readOnly = true
        let arguments = ClaudeProcess.arguments(
            launch: launch, model: "opus", effort: "high", permissionMode: "default", clientNote: false)
        let config = arguments[arguments.firstIndex(of: "--mcp-config")! + 1]
        let object = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any]
        let server = (object?["mcpServers"] as? [String: Any])?["tailscode"] as? [String: Any]
        #expect(server?["command"] as? String == "/bin/server")
        #expect(server?["args"] as? [String] == ["peers-mcp", "--bridge", "http://127.0.0.1:4098", "--session", "s", "--token", "t"])
        #expect(arguments.contains("mcp__tailscode"))
        #expect(arguments[arguments.firstIndex(of: "--disallowedTools")! + 1] == "Edit,Write,MultiEdit,NotebookEdit")
        let plain = ClaudeProcess.arguments(
            launch: ClaudeLaunch(resume: nil, fork: false, directory: "/tmp", ultracode: false), model: "opus",
            effort: "high", permissionMode: "default", clientNote: false)
        #expect(!plain.contains("--mcp-config"))
        #expect(!plain.contains("--disallowedTools"))
    }

    @Test("a card's line is what came of the run, never what it was about to look at")
    func headlines() {
        let said = Message(
            id: "a", role: .assistant,
            parts: [
                .text("Groot is what crashes. Now the container's own output."),
                .tool(ToolCall(id: "t", name: "Read", input: "{}", output: "ok", status: .completed)),
                .text("I changed nothing. Both failures come from the config on arch. The rest is detail."),
            ],
            createdAt: Date())
        let closing = PeerChatAsk.answer(in: [said])
        #expect(PeerDesk.headline(closing) == "I changed nothing. Both failures come from the config on arch.")
        #expect(PeerDesk.headline("Fixed.") == "Fixed.")
        #expect(PeerDesk.headline("Read v1.2 of\nthe spec") == "Read v1.2 of the spec")
        #expect(PeerDesk.headline(String(repeating: "a", count: 300)).count == 240)
    }

    @Test("the progress line is read from the newest tool call")
    func progress() {
        let todo = ToolCall(
            id: "1", name: "TodoWrite",
            input: #"{"todos":[{"status":"completed"},{"status":"in_progress"},{"status":"pending"}]}"#,
            status: .completed)
        let edit = ToolCall(id: "2", name: "Edit", input: #"{"file_path":"/x/LevelLoader.swift"}"#, status: .running)
        let message = Message(id: "m", role: .assistant, parts: [.tool(todo), .tool(edit)], createdAt: Date())
        let read = PeerProgress.read(message)
        #expect(read.step == "Editing LevelLoader.swift")
        #expect(read.done == 1)
        #expect(read.total == 3)
    }

    /// A bridge that has just started, with one settled run on its books whose conversation is on the shelf.
    private func hostWithARun(in root: URL) throws -> (host: PeerHost, store: SessionStore) {
        let url = root.appendingPathComponent("sessions.json")
        let began = Date().addingTimeInterval(-3600)
        let task = Message(id: "u", role: .user, parts: [.text("Find the leak")], createdAt: began)
        var answer = Message(id: "a", role: .assistant, parts: [.text("The leak is in the pool.")], createdAt: began)
        answer.model = "sonnet"
        answer.costUSD = 0.25
        let conversation = Session(
            id: "run", title: "Leak", model: "sonnet", effort: "medium", createdAt: began, updatedAt: began,
            messages: [task, answer])
        StoreWriter(url: url).write([conversation], generation: 1)
        let run = PeerHost.HostRun(
            id: "one", leadSession: "lead", leadRun: "qwen#1", sessionID: "run", role: .ask, baseDiffs: [],
            directory: root.path, state: .done, startedAt: began, settledAt: Date(), stopRequested: false, version: 3)
        let ledger = root.appendingPathComponent("peers")
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try JSONCoding.encoder.encode([run]).write(to: ledger.appendingPathComponent("host-runs.json"))
        let store = SessionStore(
            runner: ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: url, projectsDir: root.path)
        return (PeerHost(store: store, stateDirectory: root, home: root.path), store)
    }

    @Test("a run whose conversation went on the shelf still says what it cost and what was said")
    func aShelvedRunIsReadWhole() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-shelf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, store) = try hostWithARun(in: root)

        #expect(await store.record("run")?.messages.isEmpty == true)
        let report = try #require(await host.report("one"))
        #expect(report.spendUSD == 0.25)
        #expect(report.ran == "sonnet")
        await store.shelveIdleConversations(idle: .zero)
        #expect(await store.record("run")?.messages.isEmpty == true)
        let said = try #require(await host.transcript("one", from: 0))
        #expect(said.contains("Messages 1–2 of 2"))
        #expect(said.contains("The leak is in the pool."))
        await store.shutdownProcesses()
    }

    @Test("results wait out a stopped turn and ride the lead's next one exactly once")
    func resultsRideTheNextTurn() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-desk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(
            runner: ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
        let lead = await store.create(CreateRequest(directory: root.path)).id
        let run = PeerRun(
            id: "qwen#1", handle: "qwen", name: "Qwen", role: .ask, model: "omp/qwen", level: nil,
            server: PeerServer(id: "arch", name: "arch", address: nil), local: true, task: "Read it",
            title: "Read", turn: 0, startedAt: Date(), report: nil, state: .done, checks: nil, checking: nil,
            patchBytes: nil, applied: nil, failure: nil, delivered: false, settledAt: Date())
        let ledger = root.appendingPathComponent("peers/lead")
        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: true)
        try JSONCoding.encoder.encode([run]).write(to: ledger.appendingPathComponent("\(lead).json"))
        let desk = PeerDesk(
            store: store, host: PeerHost(store: store, stateDirectory: root, home: root.path),
            stateDirectory: root, machine: "mac")

        #expect(await desk.steps(lead, agentID: "qwen#1") == nil)
        #expect(await desk.steps(lead, agentID: "peer:astra#1") == nil)
        #expect(await desk.steps(lead, agentID: "peer:qwen#1") == nil)
        #expect(await desk.stopFromCard(lead, run: "qwen#1") == false)
        #expect(await desk.stopFromCard(lead, run: "astra#1") == false)
        _ = await desk.leadStopped(lead)
        let answered = await desk.call(lead, tool: "peer_wait", arguments: PeerArguments(["seconds": 1]))
        #expect(answered.text.contains("qwen#1"))
        await desk.personSent(lead)
        let carried = try #require(await desk.carried(lead))
        #expect(carried.hasPrefix("<peer-results>"))
        #expect(carried.contains("qwen#1"))
        #expect(await desk.carried(lead) == nil)
        await store.shutdownProcesses()
    }
}
