import CSQLite
import Foundation
import TranscriptKit

/// How long each conversation an agent keeps itself was worked in (``WorkedTime``), read from the
/// agent's own record: opencode's database and the transcripts Oh My Pi writes. It is what
/// ``WorkedLedger`` is for Claude Code's transcripts, and answers under the agent's own session id.
///
/// Everything is read beside the list and never in it. A look costs a few `stat`s while nothing
/// moved; a conversation that did move is counted again and no other is.
final class AgentHours: @unchecked Sendable {
    /// How often a look at the agents' records is worth its cost while somebody watches the list.
    static let looksEvery: TimeInterval = 3

    private let opencode: OpencodeHours
    private let omp: OmpHours
    private let lock = NSLock()
    private var isLooking = false
    private var lookedAt = Date.distantPast
    private var counted: [String: WorkedTime] = [:]

    init(opencodeDatabase: String, ompSessions: String, stateDirectory: URL) {
        opencode = OpencodeHours(
            databasePath: opencodeDatabase, file: stateDirectory.appendingPathComponent("worked-opencode.json"))
        omp = OmpHours(root: ompSessions, file: stateDirectory.appendingPathComponent("worked-omp.json"))
    }

    /// What is known now, by the agent's session id, and a look at what moved since if one is due.
    func work() -> [String: WorkedTime] {
        let (known, isDue) = lock.withLock {
            let isDue = !isLooking && Date().timeIntervalSince(lookedAt) >= Self.looksEvery
            if isDue { isLooking = true }
            return (counted, isDue)
        }
        if isDue { DispatchQueue.global(qos: .utility).async { self.look() } }
        return known
    }

    /// Reads what moved, and is over when it is counted.
    func look() {
        let found = opencode.look().merging(omp.look()) { first, _ in first }
        lock.withLock {
            counted = found
            isLooking = false
            lookedAt = Date()
        }
    }
}

/// opencode 2 keeps a row for every message of a session and one, `idle`, where a turn ended.
private final class OpencodeHours {
    private struct Entry: Codable {
        var updated: Int64
        var work: WorkedTime
    }

    private struct Book: Codable {
        var version: Int
        var entries: [String: Entry]
    }

    private static let version = 1
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let databasePath: String
    private let file: URL
    private var entries: [String: Entry]
    private var stamp: [Date?] = []

    init(databasePath: String, file: URL) {
        self.databasePath = databasePath
        self.file = file
        let book = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Book.self, from: $0) }
        entries = book?.version == Self.version ? book?.entries ?? [:] : [:]
    }

    func look() -> [String: WorkedTime] {
        let now = ["", "-wal"].map { suffix in
            (try? FileManager.default.attributesOfItem(atPath: databasePath + suffix))?[.modificationDate] as? Date
        }
        if now[0] != nil, now != stamp, count() { stamp = now }
        return entries.mapValues(\.work)
    }

    /// Whether the database could be read. One that is busy is read at the next look.
    private func count() -> Bool {
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(databasePath, &opened, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(opened) }
        guard status == SQLITE_OK, let database = opened else { return false }
        sqlite3_busy_timeout(database, 500)
        var listed: [String: Int64] = [:]
        let isListed = rows(of: "SELECT id, time_updated FROM session_v2 WHERE parent_id IS NULL", in: database) {
            listed[Self.text($0, 0)] = sqlite3_column_int64($0, 1)
        }
        guard isListed else { return false }
        var changed = entries.contains { listed[$0.key] == nil }
        entries = entries.filter { listed[$0.key] != nil }
        for (id, updated) in listed where entries[id]?.updated != updated {
            guard let work = work(of: id, in: database) else { return false }
            entries[id] = Entry(updated: updated, work: work)
            changed = true
        }
        if changed, let data = try? JSONEncoder().encode(Book(version: Self.version, entries: entries)) {
            try? data.write(to: file, options: .atomic)
        }
        return true
    }

    /// Reads a session from its first message. An answer is over by the time the next message is there,
    /// whatever it says itself: some that opencode took over from its first version end weeks later.
    private func work(of id: String, in database: OpaquePointer) -> WorkedTime? {
        let messages = """
            SELECT type, time_created,
                   MIN(json_extract(data, '$.time.completed'),
                       COALESCE(LEAD(time_created) OVER (ORDER BY seq), 9e15)),
                   CASE WHEN type = 'assistant' AND instr(data, '"name":"question"') > 0
                        THEN json_extract(data, '$.content') END
            FROM session_message WHERE session_id = ?1
              AND type IN ('user', 'assistant', 'synthetic', 'compaction', 'idle') ORDER BY seq
            """
        var work = WorkedTime()
        let isRead = rows(of: messages, bind: id, in: database) { row in
            let began = Self.date(row, 1)
            switch Self.text(row, 0) {
            case "user": work.take(.prompt, at: began)
            case "synthetic": work.take(.notice, at: began)
            case "idle": work.take(.end(byAgent: false), at: began)
            case "assistant":
                work.take(.step(byAgent: true), at: began)
                for (asked, answered) in Self.questions(in: Self.text(row, 3)) {
                    work.take(.step(byAgent: true, asksPerson: true), at: asked)
                    work.take(.step(byAgent: false), at: answered)
                }
                guard sqlite3_column_type(row, 2) != SQLITE_NULL else { return }
                work.take(.step(byAgent: true), at: Self.date(row, 2))
            default: work.take(.note, at: began)
            }
        }
        return isRead ? work : nil
    }

    /// When each question of an answer was put to the person and when they had answered it.
    private static func questions(in content: String) -> [(asked: Date, answered: Date)] {
        guard !content.isEmpty,
            let parts = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [[String: Any]]
        else { return [] }
        return parts.compactMap { part in
            guard part["name"] as? String == "question", let time = part["time"] as? [String: Any],
                let asked = time["created"] as? NSNumber, let answered = time["completed"] as? NSNumber
            else { return nil }
            return (date(asked.doubleValue), date(answered.doubleValue))
        }
    }

    private func rows(
        of sql: String, bind id: String? = nil, in database: OpaquePointer, _ read: (OpaquePointer) -> Void
    ) -> Bool {
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
            return false
        }
        if let id { sqlite3_bind_text(statement, 1, id, -1, Self.transient) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: read(statement)
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(row, column).map { String(cString: $0) } ?? ""
    }

    private static func date(_ row: OpaquePointer, _ column: Int32) -> Date {
        date(sqlite3_column_double(row, column))
    }

    private static func date(_ milliseconds: Double) -> Date { Date(timeIntervalSince1970: milliseconds / 1_000) }
}

/// Oh My Pi's transcripts, one file a session, counted on as they grow. A conversation it moved to a
/// new file holds everything said before, so the newest file speaks for it, under the id the
/// conversation was first known by and under its own.
private final class OmpHours {
    private struct Link {
        var id: String
        var continues: String?
    }

    private let root: String
    private let ledger: WorkedLedger
    private var links: [String: Link] = [:]

    init(root: String, file: URL) {
        self.root = root
        ledger = WorkedLedger(file: file, counter: OmpClock.accumulateWork)
    }

    func look() -> [String: WorkedTime] {
        let files = FileManager.default
        var found: [(path: String, size: Int)] = []
        for project in (try? files.contentsOfDirectory(atPath: root)) ?? [] {
            let directory = root + "/" + project
            for name in (try? files.contentsOfDirectory(atPath: directory)) ?? [] where name.hasSuffix(".jsonl") {
                let path = directory + "/" + name
                guard let size = TranscriptIndex.statSize(path) else { continue }
                found.append((path, size))
            }
        }
        ledger.countNow(found)
        links = found.reduce(into: [:]) { $0[$1.path] = links[$1.path] ?? Self.link(of: $1.path) }
        return byConversation()
    }

    private static func link(of path: String) -> Link? {
        guard let opening = OmpTranscript.opening(atPath: path) else { return nil }
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return Link(id: opening.sessionID ?? name, continues: opening.continues)
    }

    private func byConversation() -> [String: WorkedTime] {
        let origins = Dictionary(links.values.map { ($0.id, $0.continues) }, uniquingKeysWith: { first, _ in first })
        var hours: [String: WorkedTime] = [:]
        for (path, link) in links {
            guard let work = ledger.work(atPath: path), let last = work.lastAt else { continue }
            var id = link.id
            var visited: Set<String> = []
            while visited.insert(id).inserted {
                if last >= hours[id]?.lastAt ?? .distantPast { hours[id] = work }
                guard let earlier = origins[id] ?? nil, origins[earlier] != nil else { break }
                id = earlier
            }
        }
        return hours
    }
}
