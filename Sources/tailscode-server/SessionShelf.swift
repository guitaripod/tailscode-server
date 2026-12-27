import Foundation

/// The store's conversations, with the messages of the ones nobody is using left on disk.
///
/// Every conversation the machine ever held used to sit in memory whole, its tool calls' inputs
/// and outputs included: about a gigabyte on a machine with nine hundred chats, decoded from disk
/// at every start before the first request was answered, for the handful anybody opens. Now a
/// conversation's record (title, ids, dates, settings) is always here, and its messages are read
/// back from `conversations/<id>.json` the first time something asks for the session, then put
/// back on the shelf once it has been left alone and the copy on disk matches the one here.
///
/// Reading through the subscript is the one way to a session's messages, so no caller can see a
/// shelved conversation as empty. ``peek(_:)`` and ``records`` are for the many questions about a
/// conversation that never touch its messages, and must not be used to read or write them.
final class SessionShelf {
    private var table: [String: Session] = [:]
    private(set) var shelved: Set<String> = []
    private var touched: [String: ContinuousClock.Instant] = [:]
    /// How many times each conversation has been put on the shelf, so messages read while nobody
    /// was looking are only taken down onto the shelving they were read from.
    private var shelvings: [String: Int] = [:]
    private let read: (Session) -> [Message]

    init(read: @escaping (Session) -> [Message]) {
        self.read = read
    }

    /// The session with its messages, taken down from the shelf if they were on it.
    subscript(id: String) -> Session? {
        get {
            guard var session = table[id] else { return nil }
            touched[id] = .now
            guard shelved.remove(id) != nil else { return session }
            session.messages = read(session)
            table[id] = session
            return session
        }
        set {
            table[id] = newValue
            shelved.remove(id)
            touched[id] = newValue == nil ? nil : .now
        }
    }

    /// A session already on the shelf when the store opens: its messages are on disk only.
    func placeShelved(_ session: Session) {
        var record = session
        record.messages = []
        table[session.id] = record
        shelved.insert(session.id)
    }

    /// Changes what the record of `id` says about the conversation without taking its messages
    /// down. Never for the messages themselves: a shelved session has none here to change.
    func edit(_ id: String, _ change: (inout Session) -> Void) {
        guard table[id] != nil else { return }
        change(&table[id]!)
    }

    func contains(_ id: String) -> Bool { table[id] != nil }

    /// Which shelving of `id` this is, nil when its messages are already here.
    func shelving(of id: String) -> Int? {
        shelved.contains(id) ? shelvings[id, default: 0] : nil
    }

    /// Takes a conversation down with messages somebody already read from its file, provided it
    /// has been on the shelf ever since they began reading. Says whether it did.
    func takeDown(_ id: String, with messages: [Message], from shelving: Int) -> Bool {
        guard self.shelving(of: id) == shelving, table[id] != nil else { return false }
        table[id]?.messages = messages
        shelved.remove(id)
        touched[id] = .now
        return true
    }

    /// The session's record without its messages when they are shelved: for questions about the
    /// conversation, never about what was said in it.
    func peek(_ id: String) -> Session? { table[id] }

    var ids: Dictionary<String, Session>.Keys { table.keys }

    /// Every session's record, shelved ones without their messages.
    var records: Dictionary<String, Session>.Values { table.values }

    /// The messages of `id` without taking them down: a pass over many conversations (a search,
    /// a ledger) reads a shelved one from disk and lets it go again.
    func messages(of id: String) -> [Message] {
        guard let session = table[id] else { return [] }
        return shelved.contains(id) ? read(session) : session.messages
    }

    /// The sessions holding their messages that nobody has asked for within `idle`.
    func idle(for idle: Duration, now: ContinuousClock.Instant = .now) -> [String] {
        table.keys.filter { id in
            !shelved.contains(id) && (touched[id].map { now - $0 >= idle } ?? true)
        }
    }

    /// Puts the messages of `id` on the shelf. The caller has made sure the disk holds them.
    func shelve(_ id: String) {
        guard table[id] != nil, !shelved.contains(id) else { return }
        table[id]?.messages = []
        shelved.insert(id)
        shelvings[id, default: 0] += 1
        touched[id] = nil
    }
}
