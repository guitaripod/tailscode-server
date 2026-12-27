import Foundation
import Testing
import TranscriptKit

@testable import tailscode_server

/// A large file is sent ahead of the message that names it, a chunk at a time.
@Suite("Uploads")
struct UploadShelfTests {
    private let root = ClipFixture.folder()

    private func bytes(_ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) } }

    @discardableResult
    private func send(_ content: [UInt8], _ chunk: Int, of state: UploadShelf.State, to shelf: UploadShelf) throws
        -> UploadShelf.State
    {
        let from = chunk * state.chunk
        return try Array(content[from..<min(from + state.chunk, content.count)]).withUnsafeBytes {
            try shelf.write(state.id, chunk: chunk, bytes: $0)
        }
    }

    @Test("chunks land in any order and twice, and the file is what was sent")
    func anyOrder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = UploadShelf(root: root.appendingPathComponent("up"))
        let content = bytes(2 << 20 | 77)
        let state = try shelf.open(name: "notes.bin", mime: "application/octet-stream", size: content.count)
        #expect(state.missing == [0, 1, 2])
        for chunk in [2, 0, 2] { try send(content, chunk, of: state, to: shelf) }
        #expect(try shelf.state(state.id).missing == [1])
        #expect(shelf.take(state.id, to: root.appendingPathComponent("x"), words: nil) == nil)
        #expect(try send(content, 1, of: state, to: shelf).complete)
        let target = root.appendingPathComponent("out.bin")
        #expect(shelf.take(state.id, to: target, words: nil)?.size == content.count)
        #expect(try [UInt8](Data(contentsOf: target)) == content)
        #expect(throws: UploadShelf.Refusal.unknown) { try shelf.state(state.id) }
    }

    @Test("chunks written at once by many hands are all counted")
    func parallel() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = UploadShelf(root: root.appendingPathComponent("up"))
        let content = bytes(12 << 20)
        let state = try shelf.open(name: "a.bin", mime: "application/octet-stream", size: content.count)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for chunk in state.missing { group.addTask { try send(content, chunk, of: state, to: shelf) } }
            try await group.waitForAll()
        }
        #expect(try shelf.state(state.id).complete)
        let target = root.appendingPathComponent("out.bin")
        _ = shelf.take(state.id, to: target, words: nil)
        #expect(try [UInt8](Data(contentsOf: target)) == content)
    }

    @Test("a restarted server knows which chunks it has")
    func survivesARestart() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let content = bytes(3 << 20)
        let state = try UploadShelf(root: root).open(name: "a.bin", mime: "x/y", size: content.count)
        try send(content, 1, of: state, to: UploadShelf(root: root))
        #expect(try UploadShelf(root: root).state(state.id).missing == [0, 2])
    }

    @Test("what does not fit is refused by name")
    func refuses() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = UploadShelf(root: root)
        #expect(throws: UploadShelf.Refusal.self) { try shelf.open(name: "a", mime: "x/y", size: 0) }
        #expect(throws: UploadShelf.Refusal.self) { try shelf.open(name: "a", mime: "x/y", size: UploadShelf.most + 1) }
        #expect(throws: UploadShelf.Refusal.unknown) { try shelf.state("../../etc") }
        let state = try shelf.open(name: "a", mime: "x/y", size: 10)
        for (chunk, count) in [(0, 9), (1, 10), (-1, 10)] {
            #expect(throws: UploadShelf.Refusal.self) {
                try bytes(count).withUnsafeBytes { try shelf.write(state.id, chunk: chunk, bytes: $0) }
            }
        }
    }

    @Test("an upload nobody sent is gone after a day and one under way stays")
    func prunes() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = UploadShelf(root: root)
        let state = try shelf.open(name: "a", mime: "x/y", size: 10)
        shelf.prune()
        #expect(try shelf.state(state.id).missing == [0])
        shelf.prune(now: Date().addingTimeInterval(UploadShelf.lifetime + 60))
        #expect(throws: UploadShelf.Refusal.unknown) { try shelf.state(state.id) }
    }

    @Test("sent videos leave after a month unseen, the oldest first past the cap, and nothing small does")
    func prunesSentClips() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("chat", isDirectory: true)
        func clip(_ name: String, days: Double, reading: Bool = true) throws -> String {
            let file = session.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
            try Data(count: 1000).write(to: file)
            if reading { ClipReading(trouble: "x").save(ClipReading.folder(of: file.path)) }
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-days * 86400)], ofItemAtPath: file.path)
            return file.path
        }
        let (old, mid, new) = (try clip("a.mp4", days: 40), try clip("b.mp4", days: 10), try clip("c.mp4", days: 1))
        let (picture, waiting) = (try clip("p.png", days: 90, reading: false), try clip("w.mp4", days: 90))
        let there = { FileManager.default.fileExists(atPath: $0) }
        SentClipKeep(root: root).prune(keeping: [waiting])
        #expect([old, mid, new, picture, waiting].map(there) == [false, true, true, true, true])
        #expect(!there(ClipReading.folder(of: old).path))
        SentClipKeep(root: root).prune(keeping: [waiting], cap: 1000)
        #expect([mid, new, picture, waiting].map(there) == [false, true, true, true])
    }
}

/// From the shelf to the agent's hands.
@Suite("A video in a message", .serialized)
struct ClipMessageTests {
    private func store(_ root: URL, _ shelf: UploadShelf) throws -> SessionStore {
        let script = root.appendingPathComponent("fake-claude")
        try writeExecutable(
            """
            #!/bin/sh
            printf '%s\\n' "$@" >> "\(root.path)/heard"
            /usr/bin/printf '%s\\n' '{"type":"system","subtype":"init","session_id":"clip-session"}'
            exec cat >> "\(root.path)/heard"
            """, to: script)
        return SessionStore(
            runner: ClaudeRunner(claudePath: script.path, workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: NSTemporaryDirectory()),
            storeURL: root.appendingPathComponent("sessions.json"), projectsDir: root.path, uploads: shelf)
    }

    @Test("the agent is given its frames and the words, and the person sees the video")
    func sends() async throws {
        guard let video = try ClipFixture.video(seconds: 2) else { return }
        defer { video.remove() }
        let shelf = UploadShelf(root: video.folder.appendingPathComponent("uploads"))
        let store = try store(video.folder, shelf)
        let session = await store.create(CreateRequest(directory: video.folder.path))
        let content = try Data(contentsOf: video.file)
        let state = try shelf.open(name: "clip.mp4", mime: "video/mp4", size: content.count)
        _ = try content.withUnsafeBytes { try shelf.write(state.id, chunk: 0, bytes: $0) }
        try await shelf.settled(state.id)
        _ = await store.send(
            session.id,
            request: SendRequest(
                text: "what happens here?",
                attachments: [
                    SendAttachment(
                        mime: "video/mp4", filename: "clip.mp4", upload: state.id,
                        words: [ClipWords(at: 0.5, text: "look at this")])
                ]))
        let message = try #require(await store.get(session.id)?.messages.first { $0.role == .user })
        let files = message.parts.compactMap { part -> FileRef? in
            if case .file(let file) = part { return file }
            return nil
        }
        let file = try #require(files.first)
        #expect(files.count == 1 && file.mime == "video/mp4" && file.filename == "clip.mp4")
        #expect(try Data(contentsOf: URL(fileURLWithPath: file.path)) == content)
        let clip = ClipReading.attached(file.path)
        #expect(!clip.sheets.isEmpty && clip.sheets.allSatisfy(FileBrowsing.isRegularFile))
        #expect(clip.words == [ClipWords(at: 0.5, text: "look at this")])
        let heard = video.folder.appendingPathComponent("heard")
        for _ in 0..<200 where !((try? String(contentsOf: heard, encoding: .utf8)) ?? "").contains("sheet-1.jpg") {
            try await Task.sleep(for: .milliseconds(50))
        }
        let told = try String(contentsOf: heard, encoding: .utf8)
        #expect(told.contains("sheet-1.jpg") && told.contains("look at this") && told.contains("what happens here?"))
        _ = await store.abortTurn(session.id)
        await store.delete(session.id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("a large file that is no video is named as a file, and an upload that is gone carries nothing")
    func sendsAFile() async throws {
        let root = ClipFixture.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = UploadShelf(root: root.appendingPathComponent("uploads"))
        let store = try store(root, shelf)
        let session = await store.create(CreateRequest(directory: root.path))
        let state = try shelf.open(name: "log.txt", mime: "text/plain", size: 4)
        _ = try Data([1, 2, 3, 4]).withUnsafeBytes { try shelf.write(state.id, chunk: 0, bytes: $0) }
        try await shelf.settled(state.id)
        await #expect(throws: UploadShelf.Refusal.unknown) { try await shelf.settled("0000") }
        _ = await store.send(
            session.id,
            request: SendRequest(
                text: "read it",
                attachments: [
                    SendAttachment(mime: "text/plain", filename: "log.txt", upload: state.id),
                    SendAttachment(mime: "text/plain", filename: "gone.txt", upload: "0000"),
                ]))
        let heard = root.appendingPathComponent("heard")
        for _ in 0..<200 where !((try? String(contentsOf: heard, encoding: .utf8)) ?? "").contains("log.txt") {
            try await Task.sleep(for: .milliseconds(50))
        }
        let told = try String(contentsOf: heard, encoding: .utf8)
        #expect(told.contains("Attached file (use the Read tool to view it)") && !told.contains("gone.txt"))
        _ = await store.abortTurn(session.id)
    }

    @Test("an older client's message, whose bytes are inside it, still reads")
    func decodesBothShapes() throws {
        let old = try JSONDecoder().decode(
            SendAttachment.self, from: Data(#"{"mime":"image/png","filename":"a.png","dataBase64":"AQI="}"#.utf8))
        #expect(old.upload == nil && old.dataBase64 == "AQI=")
        let new = try JSONDecoder().decode(
            SendAttachment.self,
            from: Data(#"{"mime":"video/mp4","upload":"ab","words":[{"at":1.5,"text":"hi"}]}"#.utf8))
        #expect(new.upload == "ab" && new.words == [ClipWords(at: 1.5, text: "hi")] && new.dataBase64.isEmpty)
    }
}
