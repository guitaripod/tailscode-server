import Foundation
import TranscriptKit

/// Files on their way in: a video, or anything too large to ride inside a message.
///
/// A client opens an upload the moment something is attached and sends it in chunks, several at a
/// time and in any order, while the person is still writing. The message then only names it, so
/// pressing Send costs nothing and a video has been read by the time the agent is asked. A chunk that
/// was lost is sent again by itself, and what has arrived is written down, so neither a dropped
/// network nor a restart of the bridge begins an upload anew. One nobody sent is gone after a day.
final class UploadShelf: @unchecked Sendable {
    struct Ticket: Codable, Sendable, Equatable {
        var id: String
        var name: String
        var mime: String
        var size: Int
        var chunk: Int

        var chunks: Int { max(1, (size + chunk - 1) / chunk) }

        func length(of index: Int) -> Int { min(chunk, size - index * chunk) }
    }

    struct State: Codable, Sendable, Equatable {
        var id: String
        var size: Int
        var chunk: Int
        /// The chunks that are still to come.
        var missing: [Int]
        var complete: Bool { missing.isEmpty }
    }

    enum Refusal: Error, Equatable {
        case unknown
        case badRequest(String)
        case noRoom
    }

    /// A finished upload, handed over to the conversation it was sent in.
    struct Taken: Equatable {
        var file: URL
        var size: Int
    }

    static let most = 16 << 30
    static let lifetime: TimeInterval = 86400
    /// What an upload must leave free on the disk.
    static let spare = 2 << 30

    private let root: URL
    private let lock = NSLock()
    private var missing: [String: Set<Int>] = [:]
    private var readings: [String: Task<Void, Never>] = [:]
    private var read: Set<String> = []

    init(root: URL) {
        self.root = root
    }

    static func chunk(for size: Int) -> Int { size <= 1 << 30 ? 1 << 20 : 4 << 20 }

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    private func body(_ id: String) -> URL { folder(id).appendingPathComponent("body") }
    private func map(_ id: String) -> URL { folder(id).appendingPathComponent("chunks") }

    private func ticket(_ id: String) -> Ticket? {
        guard !id.isEmpty, id.allSatisfy({ $0.isHexDigit || $0 == "-" }),
            let data = try? Data(contentsOf: folder(id).appendingPathComponent("ticket.json"))
        else { return nil }
        return try? JSONDecoder().decode(Ticket.self, from: data)
    }

    func open(name: String, mime: String, size: Int) throws -> State {
        guard size > 0 else { throw Refusal.badRequest("The file is empty.") }
        guard size <= Self.most else { throw Refusal.badRequest("A file of more than 16 GB is not taken.") }
        let ticket = Ticket(
            id: UUID().uuidString.lowercased(), name: name, mime: mime, size: size, chunk: Self.chunk(for: size))
        let folder = folder(ticket.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard Self.free(at: root).map({ $0 - Self.spare > size }) ?? true else {
            try? FileManager.default.removeItem(at: folder)
            throw Refusal.noRoom
        }
        FileManager.default.createFile(atPath: body(ticket.id).path, contents: nil)
        guard truncate(body(ticket.id).path, off_t(size)) == 0 else { throw Refusal.noRoom }
        try Data(count: ticket.chunks).write(to: map(ticket.id))
        try JSONEncoder().encode(ticket).write(to: folder.appendingPathComponent("ticket.json"))
        lock.withLock { missing[ticket.id] = Set(0..<ticket.chunks) }
        return state(ticket)
    }

    private static func free(at url: URL) -> Int? {
        let facts = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (facts?[.systemFreeSize] as? NSNumber)?.intValue
    }

    func state(_ id: String) throws -> State {
        guard let ticket = ticket(id) else { throw Refusal.unknown }
        return state(ticket)
    }

    private func state(_ ticket: Ticket) -> State {
        State(id: ticket.id, size: ticket.size, chunk: ticket.chunk, missing: left(ticket).sorted())
    }

    private func left(_ ticket: Ticket) -> Set<Int> {
        if let known = lock.withLock({ missing[ticket.id] }) { return known }
        let marks = (try? Data(contentsOf: map(ticket.id))).map(Array.init) ?? []
        let read = Set((0..<ticket.chunks).filter { $0 >= marks.count || marks[$0] == 0 })
        return lock.withLock {
            if let known = missing[ticket.id] { return known }
            missing[ticket.id] = read
            return read
        }
    }

    /// Writes one chunk where it belongs, and begins reading the video when it was the last. The same
    /// chunk sent twice is written twice and counted once.
    @discardableResult
    func write(_ id: String, chunk index: Int, bytes: UnsafeRawBufferPointer) throws -> State {
        guard let ticket = ticket(id) else { throw Refusal.unknown }
        guard index >= 0, index < ticket.chunks, bytes.count == ticket.length(of: index) else {
            throw Refusal.badRequest("Chunk \(index) is not \(bytes.count) bytes.")
        }
        _ = left(ticket)
        try Self.put(bytes, at: index * ticket.chunk, in: body(id))
        try [UInt8(1)].withUnsafeBytes { try Self.put($0, at: index, in: map(id)) }
        let finished = lock.withLock {
            missing[id]?.remove(index) != nil && missing[id]?.isEmpty == true
        }
        if finished { beginReading(ticket) }
        return state(ticket)
    }

    private static func put(_ bytes: UnsafeRawBufferPointer, at offset: Int, in file: URL) throws {
        let descriptor = Foundation.open(file.path, O_WRONLY)
        guard descriptor >= 0 else { throw Refusal.unknown }
        defer { close(descriptor) }
        var done = 0
        while done < bytes.count, let base = bytes.baseAddress {
            let wrote = pwrite(descriptor, base + done, bytes.count - done, off_t(offset + done))
            if wrote < 0, errno == EINTR { continue }
            guard wrote > 0 else { throw Refusal.noRoom }
            done += wrote
        }
    }

    private func beginReading(_ ticket: Ticket) {
        guard Self.isVideo(ticket.mime, name: ticket.name) else { return }
        let (file, folder) = (named(ticket), ClipReading.folder(of: named(ticket).path))
        let body = body(ticket.id)
        lock.withLock {
            guard readings[ticket.id] == nil else { return }
            readings[ticket.id] = Task {
                try? FileManager.default.linkItem(at: body, to: file)
                if ClipReading.load(folder) == nil { _ = await ClipQueue.read(file.path, into: folder) }
                lock.withLock { _ = self.read.insert(ticket.id) }
            }
        }
    }

    /// The upload under a name that ends as the person's file does, which is how ffmpeg and
    /// AVFoundation tell some containers apart.
    private func named(_ ticket: Ticket) -> URL {
        let ending = (ticket.name as NSString).pathExtension.filter { $0.isLetter || $0.isNumber }
        return folder(ticket.id).appendingPathComponent("clip." + (ending.isEmpty ? "mp4" : ending))
    }

    static func isVideo(_ mime: String, name: String) -> Bool {
        mime.hasPrefix("video/") || MadeMedia.mime(of: name)?.hasPrefix("video/") == true
    }

    /// Waits until an upload can be sent to an agent: all of it here, and a video read. A recording so
    /// long that reading it outlasts `patience` is sent as it is and read on beside the turn.
    func settled(_ id: String, patience: Duration = .seconds(60)) async throws {
        guard let ticket = ticket(id) else { throw Refusal.unknown }
        guard left(ticket).isEmpty else { throw Refusal.badRequest("The file has not all arrived.") }
        beginReading(ticket)
        guard let reading = lock.withLock({ readings[id] }) else { return }
        await withCheckedContinuation { continuation in
            let once = Once { continuation.resume() }
            Task {
                await reading.value
                once.run()
            }
            Task {
                try? await Task.sleep(for: patience)
                once.run()
            }
        }
    }

    /// Moves a finished upload to `file`, its reading beside it. Nil for one that is not whole.
    func take(_ id: String, to file: URL, words: [ClipWords]?) -> Taken? {
        guard let ticket = ticket(id), left(ticket).isEmpty else { return nil }
        do {
            try FileManager.default.moveItem(at: body(id), to: file)
        } catch {
            return nil
        }
        if Self.isVideo(ticket.mime, name: ticket.name) {
            let (from, to) = (ClipReading.folder(of: named(ticket).path), ClipReading.folder(of: file.path))
            if lock.withLock({ read.contains(id) }) {
                try? FileManager.default.moveItem(at: from, to: to)
                Self.add(words, to: to)
            } else {
                ClipReading.awaited(in: to, words: words).save(to)
                Task { _ = await ClipQueue.read(file.path, into: to) }
            }
        }
        drop(id)
        return Taken(file: file, size: ticket.size)
    }

    private static func add(_ words: [ClipWords]?, to folder: URL) {
        guard let words, !words.isEmpty, var reading = ClipReading.load(folder) else { return }
        reading.words = words
        reading.save(folder)
    }

    private func forget(_ id: String) {
        lock.withLock {
            missing[id] = nil
            readings[id] = nil
            read.remove(id)
        }
    }

    func drop(_ id: String) {
        guard ticket(id) != nil else { return }
        forget(id)
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// Forgets the uploads nobody sent.
    func prune(now: Date = Date()) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let touched =
                (try? FileManager.default.attributesOfItem(
                    atPath: folder.appendingPathComponent("chunks").path))?[.modificationDate] as? Date
            guard now.timeIntervalSince(touched ?? .distantPast) > Self.lifetime else { continue }
            forget(folder.lastPathComponent)
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// Runs what it is given the first time it is asked to and never again.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?

    init(_ work: @escaping @Sendable () -> Void) { self.work = work }

    func run() {
        let work = lock.withLock {
            defer { self.work = nil }
            return self.work
        }
        work?()
    }
}

/// The large files conversations keep: they stay for a month after the last look at them, and the
/// longest unseen go first once all of them together pass `cap`. A picture or a note is never
/// touched here, only what came in as an upload. Files are told by the path the store gave them, so
/// nothing here follows a link: a Mac answers a folder's listing with another spelling of its path,
/// and a video still waiting its turn would go.
struct SentClipKeep: Sendable {
    static let keep: TimeInterval = 30 * 86400
    static let cap = 40 << 30
    static let large = 8 << 20

    let root: URL

    func prune(now: Date = Date(), keeping: Set<String> = [], cap: Int = Self.cap) {
        let manager = FileManager.default
        var kept: [(file: URL, seen: Date, size: Int)] = []
        for session in (try? manager.contentsOfDirectory(atPath: root.path)) ?? [] {
            let folder = root.appendingPathComponent(session, isDirectory: true)
            for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let file = folder.appendingPathComponent(name)
                guard let size = FileBrowsing.readableSize(file.path, cap: Int.max), !keeping.contains(file.path),
                    size > Self.large || manager.fileExists(atPath: ClipReading.folder(of: file.path).path)
                else { continue }
                let seen = (try? manager.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
                kept.append((file, seen ?? .distantPast, size))
            }
        }
        var total = kept.reduce(0) { $0 + $1.size }
        for clip in kept.sorted(by: { $0.seen < $1.seen })
        where now.timeIntervalSince(clip.seen) > Self.keep || total > cap {
            Self.remove(clip.file)
            total -= clip.size
        }
    }

    static func remove(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: ClipReading.folder(of: file.path))
    }

    static func touch(_ path: String) {
        guard FileManager.default.fileExists(atPath: ClipReading.folder(of: path).path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
    }
}

/// Lets go of uploads nobody sent and of videos nobody has looked at in a month, every hour for as
/// long as the server runs.
func startUploadSweep(_ uploads: UploadShelf, store: SessionStore) {
    Task.detached(priority: .background) {
        while !Task.isCancelled {
            uploads.prune()
            await store.pruneSentClips()
            CacheFolder(directory: ClipCommand.folder, keep: 7 * 86400, cap: 512 << 20).prune()
            try? await Task.sleep(for: .seconds(CacheFolder.every))
        }
    }
}
