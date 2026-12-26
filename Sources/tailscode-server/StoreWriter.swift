import Foundation

/// The session store on disk, written away from the store's actor, one conversation per file.
///
/// The store used to be one file holding every conversation with its messages — a quarter of a
/// gigabyte on a machine that has been used for a while — encoded whole on the store's own actor
/// and rewritten whole every time anything settled: over a second during which no frame of any
/// running turn on the machine could be published, and gigabytes an hour written to the disk to
/// record one turn's change. Now `sessions.json` is the index — every session as it was, with its
/// messages left out — and each conversation's messages live in `conversations/<id>.json`, written
/// only when they changed. The store hands over a snapshot, which costs nothing because its sessions
/// share their storage with the store's, and the writer does the rest on a thread of its own. A
/// conversation on the store's shelf (``SessionShelf``) is in the snapshot without its messages and
/// its file is left alone.
///
/// Writes are ordered by the generation the store stamps on each snapshot, so a write that lost a
/// race to a newer one is dropped rather than putting an older store back on disk — a newer one
/// that failed included, since the next change writes again. A bridge from before this layout
/// reads the index and finds each conversation's settings and no messages, which the transcripts on
/// disk still hold; a store from before it is read whole and split on its first write.
final class StoreWriter: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var written: [String: [Message]] = [:]
    /// The conversations that may have a file on disk, so one that is gone has its file removed.
    private var known: Set<String> = []
    private var writtenGeneration = 0

    init(url: URL) {
        self.url = url
    }

    /// Where a conversation's messages are kept beside the index at `store`.
    static func messagesURL(for id: String, besides store: URL) -> URL {
        let safe = String(id.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
                ? Character(scalar) : "_"
        })
        return directory(besides: store).appendingPathComponent(safe + ".json")
    }

    static func directory(besides store: URL) -> URL {
        store.deletingLastPathComponent().appendingPathComponent("conversations")
    }

    /// Puts `snapshot` on disk before returning, unless a newer generation already got there.
    /// A shelved conversation's file is left as it is: nothing has changed it since it was read.
    func write(_ snapshot: StoreSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        guard snapshot.generation > writtenGeneration else { return }
        writtenGeneration = snapshot.generation
        let folder = Self.directory(besides: url)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var kept: [String: [Message]] = [:]
        kept.reserveCapacity(snapshot.sessions.count)
        var present: Set<String> = []
        present.reserveCapacity(snapshot.sessions.count)
        var index: [Session] = []
        index.reserveCapacity(snapshot.sessions.count)
        for session in snapshot.sessions {
            present.insert(session.id)
            var entry = session
            entry.messages = []
            index.append(entry)
            guard !snapshot.shelved.contains(session.id) else { continue }
            let file = Self.messagesURL(for: session.id, besides: url)
            var landed = true
            if written[session.id] != session.messages
                || !FileManager.default.fileExists(atPath: file.path)
            {
                landed = (try? JSONCoding.encoder.encode(session.messages))
                    .map { (try? $0.write(to: file, options: .atomic)) != nil } ?? false
            }
            kept[session.id] = landed ? session.messages : written[session.id] ?? []
        }
        for gone in known.subtracting(present) {
            try? FileManager.default.removeItem(at: Self.messagesURL(for: gone, besides: url))
        }
        written = kept
        known = present
        guard let data = try? JSONCoding.encoder.encode(index) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Puts every conversation of `sessions` on disk, none of them shelved.
    func write(_ sessions: [Session], generation: Int) {
        write(StoreSnapshot(sessions: sessions, shelved: [], generation: generation))
    }

    /// The whole store, every conversation with its messages.
    static func load(from url: URL) -> [Session]? {
        guard let index = loadIndex(from: url) else { return nil }
        return index.sessions.map { entry in
            guard index.filed.contains(entry.id) else { return entry }
            var session = entry
            session.messages = messages(of: entry.id, besides: url)
            return session
        }
    }

    /// The index alone, and which of its conversations have a file of their own. A session whose
    /// messages have no file yet keeps the ones the index itself carried, which is how a store
    /// written before the split is read.
    static func loadIndex(from url: URL) -> (sessions: [Session], filed: Set<String>)? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let index = try? JSONCoding.decoder.decode([Session].self, from: data) else {
            setAside(url)
            return nil
        }
        let filed = Set(index.lazy.map(\.id).filter { id in
            FileManager.default.fileExists(atPath: messagesURL(for: id, besides: url).path)
        })
        return (index, filed)
    }

    /// The messages of one conversation as its file holds them; none when it has no file, and
    /// none when the file cannot be read, which is then set aside rather than overwritten.
    static func messages(of id: String, besides url: URL) -> [Message] {
        let file = messagesURL(for: id, besides: url)
        guard let stored = try? Data(contentsOf: file) else { return [] }
        guard let messages = try? JSONCoding.decoder.decode([Message].self, from: stored) else {
            setAside(file)
            return []
        }
        return withoutBorrowedNumbers(messages)
    }

    /// Takes back the numbers a compaction never had. Before 1.91.2 every seam of a turn was
    /// written with the numbers of the turn's last one, so a chat that compacted ten times in a
    /// turn said the same trade and the same time to the millisecond ten times. The last keeps
    /// them, because they are its own; the ones before it say only that they happened.
    static func withoutBorrowedNumbers(_ messages: [Message]) -> [Message] {
        var messages = messages
        var newest: Compaction?
        for index in messages.indices.reversed() {
            guard messages[index].role != .user else {
                newest = nil
                continue
            }
            guard messages[index].parts.count == 1,
                case .compaction(let seam) = messages[index].parts[0]
            else { continue }
            guard let last = newest, last.durationMs != nil, last.durationMs == seam.durationMs,
                last.tokensBefore == seam.tokensBefore, last.tokensAfter == seam.tokensAfter
            else {
                newest = seam
                continue
            }
            messages[index].parts = [
                .compaction(Compaction(trigger: seam.trigger, summary: seam.summary))
            ]
        }
        return messages
    }

    /// Records which conversations already have a file, so a write after a start rewrites only
    /// the conversations that changed and removes the file of one that is gone.
    func noteLoaded(_ filed: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        known.formUnion(filed)
    }

    /// Records the messages just read back from a conversation's file, so the next write knows
    /// the file already holds them.
    func noteRead(_ id: String, _ messages: [Message]) {
        lock.lock()
        defer { lock.unlock() }
        guard written[id] == nil else { return }
        written[id] = messages
    }

    /// Lets go of the copy of `id` kept to compare against, and says yes, when that copy is
    /// `messages` and its file is on disk: the conversation may then be shelved without losing a
    /// word. No when a change has not landed yet.
    func release(_ id: String, holding messages: [Message]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let landed = written[id], landed == messages,
            FileManager.default.fileExists(atPath: Self.messagesURL(for: id, besides: url).path)
        else { return false }
        written[id] = nil
        return true
    }

    /// Moves a file this bridge cannot read out of the way instead of letting the next write
    /// replace it with an empty store or an empty conversation: one that a newer bridge wrote, or
    /// that a crash cut short, keeps what it held for somebody to recover.
    private static func setAside(_ file: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = file.deletingPathExtension()
            .appendingPathExtension("unreadable-\(stamp).\(file.pathExtension)")
        try? FileManager.default.moveItem(at: file, to: aside)
        print("[store] could not read \(file.lastPathComponent); kept it as \(aside.lastPathComponent)")
    }
}

/// The store as one write puts it on disk: every session in order, the ones whose messages are
/// on the shelf carrying none, numbered so an older snapshot never lands over a newer one.
struct StoreSnapshot: Sendable {
    var sessions: [Session]
    var shelved: Set<String>
    var generation: Int
}
