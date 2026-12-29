import Crypto
import Foundation
import Testing

@testable import tailscode_server

/// Two chats of one person that work together: one reads the other, asks it, and is told what it
/// said. These run on a stand-in CLI that answers a prompt at once, or holds one that says SLOWLY
/// open until it is interrupted.
@Suite("Chats that ask each other")
struct PeerChatTests {
    private final class Bench: Sendable {
        let root: URL
        let store: SessionStore
        let host: PeerHost
        let desk: PeerDesk

        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-chats-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let script = root.appendingPathComponent("fake")
            try """
                #!/bin/sh
                P=/usr/bin/printf
                case "$*" in *--input-format*) ;; *) exit 0;; esac
                while IFS= read -r line; do
                  case "$line" in
                    *control_request*)
                      rid=$(echo "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                      $P '%s\\n' "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$rid\\"}}"
                      case "$line" in *interrupt*) $P '%s\\n' '{"type":"result","subtype":"error_during_execution","is_error":true}';; esac
                      ;;
                    *)
                      $P '%s\\n' "{\\"type\\":\\"system\\",\\"subtype\\":\\"init\\",\\"session_id\\":\\"cli-$$\\"}"
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me look."}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu-1","name":"Read"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{}"}}}'
                      $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_stop","index":1}}'
                      case "$line" in
                        *SLOWLY*) ;;
                        *)
                          $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text"}}}'
                          $P '%s\\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"The stills are in /tmp/stills."}}}'
                          $P '%s\\n' '{"type":"result","subtype":"success","is_error":false}'
                          ;;
                      esac
                      ;;
                  esac
                done
                """.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            store = SessionStore(
                runner: ClaudeRunner(claudePath: script.path, workdir: root.path, permissionMode: "default"),
                defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
                storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path)
            host = PeerHost(store: store, stateDirectory: root, home: root.path)
            desk = PeerDesk(store: store, host: host, stateDirectory: root, machine: "arch")
            let desk = self.desk
            let host = self.host
            let store = self.store
            await host.attach(
                door: ConversationDoor(store: store, index: TranscriptIndex(root: root), conversations: nil),
                waitsOnOthers: { await desk.expectsMore($0) })
            await store.observeTurnEnds { id, note in
                await host.turnEnded(id, note: note)
                await desk.leadTurnEnded(id)
            }
        }

        func chat(_ title: String, saying first: String = "Hello") async -> String {
            let id = await store.create(CreateRequest(title: title, directory: root.path)).id
            _ = await store.rename(id, title: title)
            await store.send(id, request: SendRequest(text: first))
            if !first.contains("SLOWLY") { await idle(id) } else { await until { await self.store.liveTurnMessage(id) != nil } }
            return id
        }

        /// Names `other` in `lead`, as a message from the app does.
        func link(_ lead: String, to other: String, titled title: String, saying text: String = "Use that one") async {
            let entry = PeerEntry(
                handle: PeerRoster.handle(title), name: title,
                server: PeerServer(id: "arch", name: "arch", address: nil), model: "opus", role: .ask,
                chat: PeerChatRef(sessionID: other, title: title))
            await store.send(lead, request: SendRequest(text: text, peers: [entry]))
            await idle(lead)
        }

        func idle(_ id: String) async { await until { await !self.store.isWorking(id) } }

        func until(_ condition: @Sendable () async -> Bool) async {
            let deadline = ContinuousClock.now + .seconds(45)
            while ContinuousClock.now < deadline {
                if await condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("waited forty-five seconds for nothing")
        }

        func call(_ lead: String, _ tool: String, _ arguments: [String: Any]) async -> PeerDesk.ToolAnswer {
            await desk.call(lead, tool: tool, arguments: PeerArguments(arguments))
        }

        func said(_ id: String) async -> [String] {
            (await store.get(id)?.messages ?? []).filter { $0.role == .user }.map(SessionStore.plainText)
        }

        func close() async {
            await store.shutdownProcesses()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test("a chat on the roster is told apart from a model, by its own id")
    func roster() {
        let server = PeerServer(id: "arch", name: "arch", address: nil)
        func film(_ title: String) -> PeerEntry {
            PeerEntry(
                handle: PeerRoster.handle(title), name: title, server: server, model: "claude/opus", role: .work, copies: 3,
                chat: PeerChatRef(sessionID: "2F3B", title: title))
        }
        let opus = PeerEntry(handle: "opus", name: "Opus", server: server, model: "opus", role: .work)
        let other = PeerEntry(
            handle: "opus", name: "Opus", server: server, model: "sonnet", role: .ask,
            chat: PeerChatRef(sessionID: "9A", title: "Opus"))
        let merged = PeerRoster.merged([], with: [opus, film("Pixie film"), other, film("Pixie launch film")])
        #expect(merged.map(\.handle) == ["opus", "pixie-launch-film", "opus-2"])
        #expect(merged[1].chat?.title == "Pixie launch film")
        #expect(merged[1].role == .ask)
        #expect(PeerRoster.expanded(merged).count == 3)

        let chats = PeerRoster.block(lead: "Opus", machine: "arch", entries: [merged[1]], folders: ["pixie-launch-film": "/tmp/film"])
        #expect(chats.contains(#"@pixie-launch-film: the chat "Pixie launch film" on arch, run by claude/opus, folder /tmp/film, session 2F3B"#))
        #expect(chats.contains("chat_read"))
        #expect(!chats.contains("peer_start"))
        let models = PeerRoster.block(lead: "Opus", machine: "arch", entries: [opus], folders: [:])
        #expect(models.contains("peer_start"))
        #expect(!models.contains("chat_read"))
    }

    @Test("a grant opens the chats it names and no other")
    func grants() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let keys = PeerKeys(stateDirectory: folder)
        let now = Date()
        let named = await keys.grant(leadSession: "lead", machine: "mac", chats: ["film", "a|b", "store"], now: now)
        #expect(await keys.leadSession(of: named.grant, now: now) == "lead")
        #expect(await keys.admitsChat(named.grant, chat: "film", now: now))
        #expect(await keys.admitsChat(named.grant, chat: "store", now: now))
        #expect(await !keys.admitsChat(named.grant, chat: "a|b", now: now))
        #expect(await !keys.admitsChat(named.grant, chat: "diary", now: now))
        #expect(await !keys.admitsChat(named.grant, chat: "film", now: now.addingTimeInterval(PeerKeys.grantLife + 1)))
        let plain = await keys.grant(leadSession: "lead", machine: "mac", now: now)
        #expect(await !keys.admitsChat(plain.grant, chat: "film", now: now))
        await keys.revoke(leadSession: "lead")
        #expect(await !keys.admitsChat(named.grant, chat: "film", now: now))
    }

    @Test("an agent is handed the tools for what its conversation names")
    func tools() {
        func names(_ offers: Set<PeersMCP.Offer>) -> [String] { PeersMCP.tools(for: offers).compactMap { $0["name"] as? String } }
        #expect(names([.peers]) == PeersMCP.tools.compactMap { $0["name"] as? String })
        #expect(names([.chats]) == ["chat_read", "chat_ask", "peer_wait", "peer_stop"])
        #expect(Set(names([.peers, .chats])) == Set(names([.peers]) + ["chat_read", "chat_ask"]))
        var launch = PeersMCP.Launch(executable: "/bin/server", bridge: "http://b", session: "s", token: "t")
        #expect(!launch.arguments.contains("--offers"))
        launch.offers = [.peers, .chats]
        #expect(launch.arguments.suffix(2) == ["--offers", "chats,peers"])
        #expect(launch.claudeConfig.contains(#""alwaysLoad":true"#))
    }

    @Test("a page of a chat says what it is, what it made and what was said, without the bridge's own words")
    func pages() {
        func at(_ minute: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(minute) * 60) }
        let write = ToolCall(id: "1", name: "Write", input: #"{"file_path":"/tmp/film/cut.py"}"#, status: .completed)
        var messages = (1...40).flatMap { index in
            [
                Message(id: "u\(index)", role: .user, parts: [.text("ask \(index)\n\n<peers lead=\"x\">\nYou lead.\n</peers>")], createdAt: at(index)),
                Message(id: "a\(index)", role: .assistant, parts: [.text("said \(index)")], createdAt: at(index)),
            ]
        }
        messages.append(Message(id: "last", role: .assistant, parts: [.tool(write), .text("Done: `/tmp/film/one.png` and ~/two.mp4.")], createdAt: at(41)))
        let session = Session(
            id: "film", title: "Pixie film", directory: "/tmp/film", model: "claude/opus", effort: "", createdAt: at(0),
            updatedAt: at(41), messages: messages)
        let idle = PeerChatPage.Standing(working: false)
        let page = PeerChatPage.text(session, machine: "arch", standing: idle, before: nil, exists: { !$0.hasSuffix("gone.png") })
        #expect(page.contains("The chat \"Pixie film\" on arch, run by opus."))
        #expect(page.contains("/tmp/film/one.png"))
        #expect(page.contains("/tmp/film/cut.py"))
        #expect(page.contains("/two.mp4"))
        #expect(page.contains("Messages 52–81 of 81. Pass before: 52"))
        #expect(page.contains("[Editing cut.py]"))
        #expect(!page.contains("You lead."))
        let above = PeerChatPage.text(session, machine: "arch", standing: idle, before: 52)
        #expect(above.contains("Messages 22–51 of 81"))
        #expect(PeerChatPage.text(session, machine: "arch", standing: idle, before: 1).contains("Nothing was said before that."))
        #expect(PeerChatPage.cut(String(repeating: "x", count: 50_000)).count < 6_100)
    }

    @Test("an answer runs to the person's next word, past a question they were asked over it")
    func places() {
        let now = Date()
        let request = PeerHostStart(
            lead: .init(session: "store", title: "Pixie \"store\"", model: "opus", machine: "arch"), handle: "film",
            name: "Pixie film", model: "opus", role: .ask, task: "Which stills?", run: "film#1", chat: "film")
        let asked = Message(id: "q", role: .user, parts: [.text(PeerChatAsk.header(request) + "\n\nWhich stills?")], createdAt: now)
        let person = Message(id: "p", role: .user, parts: [.text("Go on")], createdAt: now)
        let form = ToolCall(id: "f", name: "AskUserQuestion", input: #"{"questions":[{"question":"Dark or light?"}]}"#, status: .completed)
        let wonders = Message(id: "w", role: .assistant, parts: [.text("Hm."), .tool(form)], createdAt: now)
        let answers = Message(id: "a", role: .assistant, parts: [.text("Looking."), .tool(ToolCall(id: "r", name: "Read", input: "{}", status: .completed)), .text("The dark ones.")], createdAt: now)
        func place(_ messages: [Message], queued: Bool = false) -> PeerChatAsk.Place {
            PeerChatAsk.place(queued: queued, messages: messages, run: "film#1", lead: "store")
        }
        #expect(place([person], queued: true) == .waiting)
        #expect(place([person]) == .gone)
        #expect(place([person, asked, answers]) == .answered(span: [answers], closed: false))
        #expect(place([asked, answers, person]) == .answered(span: [answers], closed: true))
        #expect(place([asked, wonders, person, answers]) == .answered(span: [wonders, person, answers], closed: false))
        #expect(PeerChatAsk.place(queued: false, messages: [asked], run: "film#1", lead: "other") == .gone)
        #expect(PeerChatAsk.answer(in: [wonders, person, answers]) == "The dark ones.")
        #expect(PeerChatAsk.question(in: wonders)?.text == "Dark or light?")
        #expect(PeerChatAsk.isFromAnotherChat(SessionStore.plainText(asked)))
        #expect(!PeerChatAsk.isFromAnotherChat("<peer-task lead=\"opus\" run=\"qwen#1\">\n</peer-task>"))
    }

    @Test("a question lands in the other chat, and its answer comes back to the one that asked")
    func asksAndHears() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        let roster = await bench.said(store).last ?? ""
        #expect(roster.contains("@pixie-film: the chat \"Pixie film\" on this machine"), "\(roster)")

        let read = await bench.call(store, "chat_read", ["chat": "@pixie-film"])
        #expect(!read.isError)
        #expect(read.text.contains("Person: Hello"))
        #expect(await bench.said(film).count == 1)

        let asked = await bench.call(store, "chat_ask", ["chat": "Pixie film", "message": "Where are the stills?"])
        #expect(!asked.isError, "\(asked.text)")
        let heard = await bench.call(store, "peer_wait", ["seconds": 15])
        #expect(heard.text.contains("The stills are in /tmp/stills."))
        #expect(!heard.text.contains("Let me look."))
        let words = try #require(await bench.said(film).last)
        #expect(PeerChatAsk.isFromAnotherChat(words))
        #expect(words.contains("session=\"\(store)\""))
        #expect(words.hasSuffix("Where are the stills?"))
        #expect(await bench.store.record(film)?.askedBy == nil)
        #expect(await bench.store.record(film)?.title == "Pixie film")
        let card = try #require(await bench.desk.cards(store).first?.peer)
        #expect(card.chat == PeerChatRef(sessionID: film, title: "Pixie film"))
        #expect(card.question == "Where are the stills?")
        #expect(card.sessionID == film)
        #expect(card.state == .done)
        #expect(await bench.desk.steps(store, agentID: "peer:pixie-film#1")?.count == 2)
        await bench.close()
    }

    @Test("an answer nobody waited for wakes the chat that asked")
    func wakes() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        _ = await bench.call(store, "chat_ask", ["chat": "pixie-film", "message": "Where are the stills?"])
        await bench.until { await bench.store.get(store)?.messages.contains { $0.notice != nil } == true }
        let notice = await bench.store.get(store)?.messages.last { $0.notice != nil }
        #expect(notice.map(SessionStore.plainText) == "Pixie film answered")
        await bench.idle(store)
        await bench.close()
    }

    @Test("a question waits behind the person's own turn, and taking it back leaves that turn running")
    func waitsItsTurn() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film", saying: "Render it SLOWLY")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        let asked = await bench.call(store, "chat_ask", ["chat": "pixie-film", "message": "Where are the stills?"])
        #expect(asked.text.contains("waits its turn"))
        #expect(await bench.desk.cards(store).first?.peer?.state == .waitingForTurn)
        #expect(await bench.store.queueSnapshot(film).queue.count == 1)
        #expect(await bench.desk.stopFromCard(store, run: "pixie-film#1"))
        await bench.until { await bench.desk.cards(store).first?.peer?.state == .stopped }
        #expect(await bench.store.queueSnapshot(film).queue.isEmpty)
        #expect(await bench.store.liveTurnMessage(film) != nil)
        await bench.close()
    }

    @Test("stopping a question ends its turn there and lets the person's waiting message go on")
    func stopsOnlyItsOwn() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        _ = await bench.call(store, "chat_ask", ["chat": "pixie-film", "message": "Look SLOWLY"])
        await bench.until { await bench.store.liveTurnMessage(film) != nil }
        await bench.store.send(film, request: SendRequest(text: "And me?"))
        #expect(await bench.store.queueSnapshot(film).queue.count == 1)
        #expect(await bench.desk.stopFromCard(store, run: "pixie-film#1"))
        await bench.until { await bench.said(film).last == "And me?" }
        await bench.until { await bench.desk.cards(store).first?.peer?.state == .stopped }
        await bench.idle(film)
        #expect(await !bench.store.queueSnapshot(film).paused)
        await bench.close()
    }

    @Test("what the person has standing in a chat is never spent on another chat's question")
    func refusals() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film", saying: "Render it SLOWLY")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        await bench.store.send(film, request: SendRequest(text: "Then this"))
        _ = await bench.store.abortTurn(film)
        await bench.until { await bench.store.liveTurnMessage(film) == nil }
        let paused = await bench.call(store, "chat_ask", ["chat": "pixie-film", "message": "Where?"])
        #expect(paused.isError)
        #expect(paused.text.contains("has messages waiting"))
        #expect(await bench.store.queueSnapshot(film).queue.count == 1)
        #expect(await bench.desk.carried(store) == nil)

        let unknown = await bench.call(store, "chat_ask", ["chat": "diary", "message": "Where?"])
        #expect(unknown.text == "Name a chat: @pixie-film.")
        let gone = await bench.call(film, "chat_read", ["chat": "pixie-store-page"])
        #expect(gone.isError)
        await bench.close()
    }

    @Test("two chats never wait for each other")
    func noCircles() async throws {
        let bench = try await Bench()
        let film = await bench.chat("Pixie film")
        let store = await bench.chat("Pixie store page")
        await bench.link(store, to: film, titled: "Pixie film")
        await bench.link(film, to: store, titled: "Pixie store page")
        _ = await bench.call(store, "chat_ask", ["chat": "pixie-film", "message": "Look SLOWLY"])
        await bench.until { await bench.store.liveTurnMessage(film) != nil }
        let back = await bench.call(film, "chat_ask", ["chat": "pixie-store-page", "message": "Why?"])
        #expect(back.isError)
        #expect(back.text.contains("cannot be asked back"))
        await bench.close()
    }
}
