import Foundation
import Testing

@testable import tailscode_server

/// A conversation's messages stay on disk until something asks for the session, and go back on
/// the shelf once nothing has for a while, without a word lost or a file rewritten on the way.
@Suite struct SessionShelfTests {
    private func session(_ id: String, _ text: String, agent: String? = nil) -> Session {
        let agentField = agent.map { #","agent":"\#($0)""# } ?? ""
        let json = #"""
            {"id":"\#(id)","title":"T \#(id)","model":"opus","effort":"high"\#(agentField),
             "createdAt":"2026-11-04T10:00:00Z","updatedAt":"2026-11-04T10:05:00Z",
             "messages":[{"id":"m-\#(id)","role":"user","createdAt":"2026-11-04T10:01:00Z",
                          "parts":[{"kind":"text","text":"\#(text)"}]},
                         {"id":"a-\#(id)","role":"assistant","createdAt":"2026-11-04T10:02:00Z",
                          "parts":[{"kind":"text","text":"answer to \#(text)"}]}]}
            """#
        return try! JSONCoding.decoder.decode(Session.self, from: Data(json.utf8))
    }

    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("session-shelf-\(UUID().uuidString)")
            .appendingPathComponent("sessions.json")
    }

    private func open(_ url: URL) -> SessionStore {
        let root = url.deletingLastPathComponent().path
        return SessionStore(
            runner: ClaudeRunner(claudePath: "/bin/false", workdir: root, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root),
            storeURL: url, projectsDir: root)
    }

    private func modified(_ file: URL) throws -> Date {
        try #require(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    }

    @Test func aStoreOpensWithEveryFiledConversationShelved() async throws {
        let url = scratch()
        let stored = [session("a", "one"), session("b", "two")]
        StoreWriter(url: url).write(stored, generation: 1)
        let store = open(url)

        #expect(await store.record("a")?.messages == [])
        #expect(await store.list().map(\.id).sorted() == ["a", "b"])
        #expect(await store.record("b")?.messages == [])
        #expect(await store.get("a")?.messages == stored[0].messages)
        #expect(await store.record("a")?.messages == stored[0].messages)
        #expect(await store.record("b")?.messages == [])
    }

    @Test func anIdleConversationGoesBackOnTheShelfAndComesBackWhole() async throws {
        let url = scratch()
        let stored = [session("a", "one")]
        StoreWriter(url: url).write(stored, generation: 1)
        let store = open(url)
        _ = await store.get("a")

        await store.shelveIdleConversations(idle: .seconds(600))
        #expect(await store.record("a")?.messages == stored[0].messages)

        await store.shelveIdleConversations(idle: .zero)
        #expect(await store.record("a")?.messages == [])
        #expect(await store.get("a")?.messages == stored[0].messages)
    }

    @Test func aConversationOpenedAwayFromTheStoreComesDownWholeAndGoesBack() async throws {
        let url = scratch()
        let stored = [session("a", "one")]
        StoreWriter(url: url).write(stored, generation: 1)
        let store = open(url)
        async let first = store.open("a")
        async let second = store.open("a")
        #expect(await first?.messages == stored[0].messages)
        #expect(await second?.messages == stored[0].messages)
        await store.shelveIdleConversations(idle: .zero)
        #expect(await store.record("a")?.messages == [])
        #expect(await store.open("missing") == nil)
    }

    @Test func messagesReadForAnEarlierShelvingAreNotTakenDown() {
        let shelf = SessionShelf(read: { _ in [] })
        let one = session("a", "one")
        shelf.placeShelved(one)
        let shelving = try! #require(shelf.shelving(of: "a"))
        shelf["a"] = session("a", "newer")
        #expect(!shelf.takeDown("a", with: one.messages, from: shelving))
        shelf.shelve("a")
        #expect(!shelf.takeDown("a", with: one.messages, from: shelving))
        #expect(shelf.peek("a")?.messages == [])
    }

    @Test func writingTheStoreLeavesAShelvedConversationsFileAlone() async throws {
        let url = scratch()
        let stored = [session("a", "one"), session("b", "two")]
        StoreWriter(url: url).write(stored, generation: 1)
        let file = StoreWriter.messagesURL(for: "a", besides: url)
        let before = try modified(file)
        let store = open(url)

        #expect(await store.rename("a", title: "Renamed"))
        await store.flush()

        #expect(try modified(file) == before)
        let reread = try #require(StoreWriter.load(from: url))
        #expect(reread.first { $0.id == "a" }?.title == "Renamed")
        #expect(reread.first { $0.id == "a" }?.messages == stored[0].messages)
        #expect(reread.first { $0.id == "b" }?.messages == stored[1].messages)
    }

    @Test func deletingAShelvedConversationRemovesItsFile() async throws {
        let url = scratch()
        StoreWriter(url: url).write([session("a", "one"), session("b", "two")], generation: 1)
        let store = open(url)

        await store.delete("a")
        await store.flush()

        #expect(!FileManager.default.fileExists(
            atPath: StoreWriter.messagesURL(for: "a", besides: url).path))
        #expect(FileManager.default.fileExists(
            atPath: StoreWriter.messagesURL(for: "b", besides: url).path))
        #expect(try #require(StoreWriter.load(from: url)).map(\.id) == ["b"])
    }

    @Test func anAgentsConversationsStayInMemoryForSearchAndTheLedger() async throws {
        let url = scratch()
        let stored = [session("a", "needle", agent: "opencode"), session("b", "hay")]
        StoreWriter(url: url).write(stored, generation: 1)
        let store = open(url)

        #expect(await store.record("a")?.messages == stored[0].messages)
        await store.shelveIdleConversations(idle: .zero)
        let agents = await store.agentConversations()
        #expect(agents.map(\.id) == ["a"])
        #expect(agents.first?.messages == stored[0].messages)
        #expect(await store.record("a")?.messages == stored[0].messages)
        #expect(await store.record("b")?.messages == [])
    }

    @Test func aStoreWrittenBeforeTheSplitKeepsItsMessagesInMemory() async throws {
        let url = scratch()
        let whole = [session("a", "one")]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoding.encoder.encode(whole).write(to: url)
        let store = open(url)

        #expect(await store.record("a")?.messages == whole[0].messages)
        await store.shelveIdleConversations(idle: .zero)
        #expect(await store.record("a")?.messages == whole[0].messages)
        #expect(await store.rename("a", title: "Split"))
        await store.flush()
        await store.shelveIdleConversations(idle: .zero)
        #expect(await store.record("a")?.messages == [])
        #expect(await store.get("a")?.messages == whole[0].messages)
    }

    @Test func onlyAChangeThatLandedLetsAConversationBeShelved() throws {
        let url = scratch()
        let writer = StoreWriter(url: url)
        let first = session("a", "one")
        writer.write([first], generation: 1)
        #expect(!writer.release("a", holding: session("a", "two").messages))
        #expect(writer.release("a", holding: first.messages))

        var record = first
        record.messages = []
        writer.write(StoreSnapshot(sessions: [record], shelved: ["a"], generation: 2))
        #expect(StoreWriter.messages(of: "a", besides: url) == first.messages)

        writer.write(StoreSnapshot(sessions: [], shelved: [], generation: 3))
        #expect(!FileManager.default.fileExists(
            atPath: StoreWriter.messagesURL(for: "a", besides: url).path))
    }
}

/// A transcript's fold is kept while something reads it and let go once nothing has for a while.
@Suite struct IdleFoldTests {
    @Test func aFoldNothingReadsIsLetGoAndFoldedAgainOnTheNextRead() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("idle-fold-\(UUID().uuidString)")
        let project = root.appendingPathComponent("-tmp-project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let file = project.appendingPathComponent("\(id).jsonl")
        let line = #"{"type":"user","uuid":"u1","sessionId":"\#(id)","timestamp":"2026-11-04T10:00:00Z","message":{"role":"user","content":"hello there"}}"#
        try Data((line + "\n").utf8).write(to: file)
        let index = TranscriptIndex(root: root, defaults: MachineDefaults(modelOverride: nil, effortOverride: nil, home: root.path))

        let first = await index.foldedMessages(atPath: file.path)
        #expect(await !index.dropIdleFolds(idle: .seconds(600)))
        #expect(await index.dropIdleFolds(idle: .zero))
        #expect(await !index.dropIdleFolds(idle: .zero))
        #expect(await index.foldedMessages(atPath: file.path) == first)
        #expect(!first.isEmpty)
    }
}
