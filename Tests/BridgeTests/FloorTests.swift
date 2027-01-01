import Foundation
import Testing
import TranscriptKit

@testable import tailscode_server

/// A model the person speaks to in a conversation another model runs. These run on a stand-in CLI
/// that writes down every prompt it is handed: it hands the floor over when it reads DISCUSS,
/// answers what is handed to it, and holds a prompt that ends in SLOWLY open until it is interrupted.
@Suite("A guest in a conversation")
struct FloorTests {
    private final class Bench: Sendable {
        let root: URL
        let store: SessionStore
        let desk: PeerDesk

        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("floor-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let script = root.appendingPathComponent("fake")
            let log = root.appendingPathComponent("prompts.log").path
            try """
                #!/bin/sh
                P=/usr/bin/printf
                case "$*" in *--input-format*) ;; *) exit 0;; esac
                say() {
                  $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                  $P '%s\\n' "{\\"type\\":\\"stream_event\\",\\"event\\":{\\"type\\":\\"content_block_delta\\",\\"index\\":0,\\"delta\\":{\\"type\\":\\"text_delta\\",\\"text\\":\\"$1\\"}}}"
                }
                while IFS= read -r line; do
                  case "$line" in
                    *control_request*)
                      rid=$($P '%s' "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                      $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\"}}"
                      case "$line" in *interrupt*) $P '%s\\n' '{"type":"result","subtype":"error_during_execution","is_error":true}';; esac
                      ;;
                    *)
                      $P '%s\\n' "$line" >> "\(log)"
                      $P '%s\\n' "{\\"type\\":\\"system\\",\\"subtype\\":\\"init\\",\\"session_id\\":\\"cli-$$\\"}"
                      case "$line" in
                        *"put that to you in front"*) say 'It was my parser.' ;;
                        *'SLOWLY"'*) say 'Looking.'; continue ;;
                        *DISCUSS*) say 'The calls are plain text.\\n\\n@sonnet is your parser off?' ;;
                        *) say 'Here is what I found.' ;;
                      esac
                      $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}'
                      ;;
                  esac
                done
                """.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            store = SessionStore(
                runner: ClaudeRunner(claudePath: script.path, workdir: root.path, permissionMode: "default"),
                defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
                storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
            let host = PeerHost(store: store, stateDirectory: root, home: root.path)
            desk = PeerDesk(store: store, host: host, stateDirectory: root, machine: "arch")
            let desk = self.desk
            await store.attach(
                peerTools: { _ in nil }, machine: "arch", sent: { await desk.personSent($0) },
                carry: { await desk.carried($0) }, stopped: { _ = await desk.leadStopped($0) }, gone: { _ in },
                speak: { await desk.speak($0, handle: $1, prompt: $2) }, hush: { await desk.stopGuest($0, handle: $1) })
            await store.observeTurnEnds { id, note in
                await host.turnEnded(id, note: note)
                await desk.leadTurnEnded(id)
            }
        }

        static func guest(_ handle: String = "opus") -> PeerEntry {
            PeerEntry(
                handle: handle, name: handle.capitalized, server: PeerServer(id: "arch", name: "arch", address: nil),
                model: handle, role: .work, speaks: true)
        }

        func chat(saying first: String = "Hello") async -> String {
            let id = await store.create(CreateRequest(title: "Upscale", directory: root.path)).id
            await store.send(id, request: SendRequest(text: first))
            if !first.contains("SLOWLY") { await idle(id) }
            return id
        }

        func speak(_ id: String, _ text: String, to guests: [PeerEntry] = [guest()]) async {
            await store.send(id, request: SendRequest(text: text, peers: guests))
        }

        func messages(_ id: String) async -> [Message] { await store.get(id)?.messages ?? [] }

        func idle(_ id: String) async { await until { await !self.store.isWorking(id) } }

        func until(_ condition: @Sendable () async -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline {
                if await condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("waited thirty seconds for nothing")
        }

        var prompts: [String] {
            ((try? String(contentsOf: root.appendingPathComponent("prompts.log"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }

        func close() async {
            await store.shutdownProcesses()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test("the floor passes only by a paragraph that opens with a handle")
    func handing() {
        let both = ["optimus-crime", "opus", "opus-2"]
        #expect(Floor.handedTo("Done.\n\n@opus is that right?", among: both) == "opus")
        #expect(Floor.handedTo("**@Optimus-Crime** run it again", among: both) == "optimus-crime")
        #expect(Floor.handedTo("@opus-2, look", among: both) == "opus-2")
        #expect(Floor.handedTo("@opus.", among: both) == "opus")
        #expect(Floor.handedTo("I agree with @opus on this.", among: both) == nil)
        #expect(Floor.handedTo("First line\n@opus wrapped here", among: both) == nil)
        #expect(Floor.handedTo("```\n\n@opus\n```", among: both) == nil)
        #expect(Floor.handedTo("@opus.md is the file", among: both) == nil)
        #expect(Floor.handedTo("@opusculum", among: both) == nil)
        #expect(Floor.handedTo("@opus first\n\n@opus-2 then", among: both) == "opus-2")
    }

    @Test("a model is called by its family, and never by a guest's name")
    func handles() {
        #expect(Floor.ownHandle(model: "claude-opus-5-6", guests: []) == "opus")
        #expect(Floor.ownHandle(model: "omp/local/optimus-crime", guests: ["opus"]) == "optimus-crime")
        #expect(Floor.ownHandle(model: "opus", guests: ["opus"]) == "lead")
    }

    @Test("what a guest said keeps its place when the agent's own file is read again")
    func weaving() {
        let opus = Speaker(handle: "opus", name: "Opus", model: "opus", machine: "arch", server: "arch")
        func message(_ id: String, _ role: Role, _ text: String, at second: Double, speaker: Speaker? = nil, to: [Speaker]? = nil) -> Message {
            Message(
                id: id, role: role, parts: [.text(text)], createdAt: Date(timeIntervalSince1970: second), speaker: speaker,
                addressed: to)
        }
        let stored = [
            message("a", .user, "Hello", at: 1), message("b", .assistant, "Hi", at: 2),
            message("c", .user, "@opus why?", at: 3, to: [opus]), message("d", .assistant, "Because.", at: 4, speaker: opus),
            message("e", .user, "Go on", at: 5), message("f", .assistant, "Going", at: 6),
        ]
        let file = [
            stored[0], stored[1],
            message("e", .user, Floor.caughtUp("Person, to @opus: why?") + "\n\nGo on", at: 5), stored[5],
            message("g", .user, Floor.handover(from: "opus", heard: "x", to: "sonnet"), at: 7),
        ]
        let read = Floor.woven(Floor.cleaned(file), with: stored)
        #expect(read == stored)
        #expect(Floor.woven([stored[0]], with: [stored[0]]) == [stored[0]])
    }

    @Test("a guest answers in the chat under its name, and the chat's own model takes no turn")
    func answers() async throws {
        let bench = try await Bench()
        let id = await bench.chat()
        await bench.speak(id, "@opus why is this broken?")
        #expect(await bench.store.isWorking(id))
        await bench.idle(id)
        let said = await bench.messages(id)
        try #require(said.count == 4)
        #expect(said[2].addressed?.map(\.handle) == ["opus"])
        #expect(SessionStore.plainText(said[2]) == "@opus why is this broken?")
        #expect(said[3].speaker?.name == "Opus")
        #expect(said[3].speaker?.run == "opus#1")
        #expect(SessionStore.plainText(said[3]) == "Here is what I found.")
        #expect(bench.prompts.count == 2)
        #expect(bench.prompts[1].contains("Person: Hello"))

        await bench.speak(id, "@opus and now?")
        await bench.idle(id)
        #expect(await bench.desk.runs(of: id).count == 1)
        #expect(await bench.messages(id).count == 6)
        #expect(!bench.prompts[2].contains("Person: Hello"))

        await bench.store.send(id, request: SendRequest(text: "Carry on"))
        await bench.idle(id)
        #expect(bench.prompts[3].contains("why is this broken?"))
        #expect(bench.prompts[3].contains("@opus: Here is what I found."))
        #expect(await bench.messages(id).last?.speaker == nil)
        #expect(SessionStore.plainText(await bench.messages(id)[6]) == "Carry on")

        await bench.store.send(id, request: SendRequest(text: "Again"))
        await bench.idle(id)
        #expect(!bench.prompts[4].contains("floor="))
        await bench.close()
    }

    @Test("two models talk in front of the person until neither names the other")
    func discussion() async throws {
        let bench = try await Bench()
        let id = await bench.chat()
        await bench.speak(id, "@opus DISCUSS this")
        await bench.idle(id)
        let said = await bench.messages(id)
        try #require(said.count == 6)
        #expect(said[3].speaker?.handle == "opus")
        #expect(said[4].notice != nil && said[4].speaker?.handle == "opus")
        #expect(said[5].speaker == nil && said[5].role == .assistant)
        #expect(SessionStore.plainText(said[5]) == "It was my parser.")
        await bench.close()
    }

    @Test("two guests spoken to at once answer in turn, the second having heard the first")
    func two() async throws {
        let bench = try await Bench()
        let id = await bench.chat()
        await bench.speak(id, "@opus @haiku look", to: [Bench.guest(), Bench.guest("haiku")])
        await bench.idle(id)
        let said = await bench.messages(id)
        #expect(said.suffix(2).map { $0.speaker?.handle } == ["opus", "haiku"])
        #expect(bench.prompts.last?.contains("@opus: Here is what I found.") == true)
        await bench.close()
    }

    @Test("an @ is for the message it stands in: the next one starts nobody until it names them again")
    func oneMessage() async throws {
        let bench = try await Bench()
        var peer = Bench.guest()
        peer.speaks = nil
        peer.role = .ask
        let id = await bench.chat()
        let asked = PeerArguments(["peer": "opus", "task": "Read the parser"])

        await bench.speak(id, "have @opus check the parser", to: [peer])
        await bench.idle(id)
        #expect(await bench.store.peersNamed(id).map(\.handle) == ["opus"])
        let first = await bench.desk.call(id, tool: "peer_start", arguments: asked)
        #expect(first.text.contains("opus#1 started on arch"), "\(first.text)")
        await bench.until { await bench.desk.runs(of: id).allSatisfy(\.state.isSettled) }
        await bench.idle(id)

        await bench.store.send(id, request: SendRequest(text: "now make the button blue"))
        await bench.idle(id)
        #expect(await bench.store.peersNamed(id).isEmpty)
        let second = await bench.desk.call(id, tool: "peer_start", arguments: asked)
        #expect(second.isError && second.text.contains("named for an earlier message"), "\(second.text)")
        #expect(await bench.desk.runs(of: id).count == 1)
        #expect(await bench.store.peersNamed(id, turn: 2).map(\.handle) == ["opus"])
        let held = await bench.desk.call(id, tool: "peer_read", arguments: PeerArguments(["run": "opus#1"]))
        #expect(!held.isError, "\(held.text)")

        await bench.store.send(id, request: SendRequest(text: "ask Opus again, please"))
        await bench.idle(id)
        #expect(await bench.store.peersNamed(id).map(\.handle) == ["opus"])
        await bench.close()
    }

    @Test("naming one peer does not name the ones of earlier messages again")
    func oneBlock() async throws {
        let bench = try await Bench()
        var opus = Bench.guest()
        opus.speaks = nil
        var haiku = Bench.guest("haiku")
        haiku.speaks = nil
        let id = await bench.chat()
        await bench.speak(id, "have @opus look", to: [opus])
        await bench.idle(id)
        await bench.speak(id, "have @haiku look", to: [haiku])
        await bench.idle(id)
        #expect(await bench.store.peerRoster(id).map(\.handle) == ["opus", "haiku"])
        #expect(await bench.store.peersNamed(id).map(\.handle) == ["haiku"])
        let prompt = try #require(bench.prompts.last)
        #expect(prompt.contains("@haiku: haiku on arch") && !prompt.contains("@opus: opus on arch"))
        await bench.close()
    }

    @Test("a waiting message rewritten without its @ goes to the chat's own model")
    func rewritten() {
        #expect(SessionStore.stillSpokenTo(["opus", "glm-5.3"], in: "@opus, why?") == ["opus"])
        #expect(SessionStore.stillSpokenTo(["opus", "glm-5.3"], in: "@glm-5.3: and @Opus!") == ["opus", "glm-5.3"])
        #expect(SessionStore.stillSpokenTo(["opus"], in: "why?") == nil)
        #expect(SessionStore.stillSpokenTo(nil, in: "@opus why?") == nil)
    }

    @Test("a model that was only spoken to hands the chat's own model no peer tools")
    func guestsAreNoPeers() {
        var peer = Bench.guest()
        #expect(PeersMCP.Offer.of([peer]).isEmpty)
        peer.speaks = nil
        #expect(PeersMCP.Offer.of([peer]) == [.peers])
        let kept = PeerRoster.merged([peer], with: [Bench.guest()])
        #expect(PeersMCP.Offer.of(kept) == [.peers])
    }

    @Test("a peer is named by its block, its handle or its name, whole words only")
    func naming() {
        var qwen = Bench.guest("qwen-3.5")
        qwen.name = "Qwen 3.5"
        qwen.copies = 2
        func named(_ words: String) -> [String] { PeerRoster.named(by: words, in: [Bench.guest(), qwen]).map(\.handle) }
        #expect(named("go on").isEmpty)
        #expect(named("the opuscule is fine").isEmpty)
        #expect(named("Did Opus, by chance, see it?") == ["opus"])
        #expect(named("qwen 3.5 should do it") == ["qwen-3.5-1", "qwen-3.5-2"])
        #expect(named("go\n\n<pasted-text>\nopus\n</pasted-text>").isEmpty)
        #expect(named("go\n\n<peers lead=\"a\" machine=\"b\">\n@qwen-3.5-1: x on b\nYou lead.\n</peers>") == ["qwen-3.5-1"])
    }

    @Test("Stop ends a guest's turn and gives the chat back")
    func stopping() async throws {
        let bench = try await Bench()
        let id = await bench.chat()
        await bench.speak(id, "@opus SLOWLY")
        await bench.until { await bench.store.liveTurnMessage(id).map(SessionStore.plainText) == "Looking." }
        #expect(await bench.store.liveTurnMessage(id)?.speaker?.handle == "opus")
        #expect(await bench.store.abortTurn(id).stopped)
        await bench.idle(id)
        #expect(await bench.messages(id).last?.speaker?.handle == "opus")
        await bench.store.send(id, request: SendRequest(text: "Go on"))
        await bench.idle(id)
        #expect(await bench.messages(id).last?.speaker == nil)
        #expect(await bench.messages(id).last { $0.role == .user }?.addressed == nil)
        #expect(bench.prompts.last?.contains("put nothing to the other model unless they name it again") == true)
        await bench.close()
    }

    @Test("a message to a guest waits its turn like any other")
    func queued() async throws {
        let bench = try await Bench()
        let id = await bench.chat(saying: "Please go SLOWLY")
        await bench.until { await bench.store.liveTurnMessage(id).map(SessionStore.plainText) == "Looking." }
        await bench.speak(id, "@opus your view?")
        #expect(await bench.store.queueSnapshot(id).queue.first?.to == ["opus"])
        _ = await bench.store.abortTurn(id)
        await bench.until { await !bench.store.hasQueuedOrRunningTurn(id) }
        _ = await bench.store.resumeQueue(id)
        await bench.until { await bench.messages(id).last?.speaker?.handle == "opus" }
        await bench.idle(id)
        await bench.close()
    }
}
