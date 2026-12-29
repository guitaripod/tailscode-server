import CSQLite
import Foundation
import TranscriptKit

#if canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#elseif canImport(Darwin)
    import Darwin
#endif

/// Which project each conversation that was started with no folder worked in (``PlaceTally``).
///
/// It is read from what the conversations did: Claude Code's transcripts, Oh My Pi's and opencode's
/// database. Only those that ran in the folder a server gives a chat without one, or in the home
/// folder itself, are read, each from where it was read up to before. Everything is read beside the
/// list and never in it, and what was counted is kept in a file, so a start does not begin again.
final class PlaceLedger: @unchecked Sendable {
    struct Sources: Sendable {
        var home: String
        /// The folders that say nothing about what a conversation run in them is about.
        var standing: Set<String>
        var claudeProjects: String
        var ompSessions: String
        var opencodeDatabase: String
    }

    private struct Entry: Codable {
        var offset: Int
        var tally: PlaceTally
    }

    private struct Session: Codable {
        var updated: Int64
        var tally: PlaceTally
    }

    private struct Book: Codable {
        var version: Int
        var files: [String: Entry]
        var sessions: [String: Session]
    }

    private struct Transcript {
        var path: String
        var size: Int
        var modified: Date
        var session: String
        var isMain: Bool
    }

    static let looksEvery: TimeInterval = 5
    /// Raised when the counting changes, so what an older one counted is counted again.
    private static let version = 1
    private static let writesEvery: TimeInterval = 30
    private static let backgroundsEvery: TimeInterval = 600
    /// A first reading goes through gigabytes, newest first, and shows what it has as it goes.
    private static let batch = 12

    let sources: Sources
    private let file: URL?
    private let lock = NSLock()
    private var isLooking = false
    private var lookedAt = Date.distantPast
    private var placed: [String: WorkedPlace] = [:]

    private var files: [String: Entry]
    private var sessions: [String: Session]
    private var openings: [String: (id: String, continues: String?)] = [:]
    private var databaseStamp: [Date?] = []
    private var backgrounds: Set<String> = []
    private var backgroundsAt = Date.distantPast
    private var writtenAt = Date.distantPast
    private var isUnwritten = false

    init(sources: Sources, file: URL?) {
        self.sources = sources
        self.file = file
        let book = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Book.self, from: $0) }
        let isCurrent = book?.version == Self.version
        files = isCurrent ? book?.files ?? [:] : [:]
        sessions = isCurrent ? book?.sessions ?? [:] : [:]
    }

    /// What is known now, by the id the conversation's own record has for it, and a look at what was
    /// done since if one is due.
    func places() -> [String: WorkedPlace] {
        let (known, isDue) = lock.withLock {
            let isDue = !isLooking && Date().timeIntervalSince(lookedAt) >= Self.looksEvery
            if isDue { isLooking = true }
            return (placed, isDue)
        }
        if isDue { DispatchQueue.global(qos: .utility).async { self.look() } }
        return known
    }

    /// Whether a conversation in `directory` is one whose folder says nothing.
    func says(nothing directory: String?) -> Bool {
        guard let directory, !directory.isEmpty else { return true }
        return sources.standing.contains(directory)
    }

    /// Reads what the conversations did since the last look, and is over when it is counted.
    func look() {
        if Date().timeIntervalSince(backgroundsAt) > Self.backgroundsEvery {
            backgrounds = ProjectFinder.backgrounds(home: sources.home)
            backgroundsAt = Date()
        }
        let finder = ProjectFinder(home: sources.home)
        let claude = claudeTranscripts()
        let omp = ompTranscripts()
        let owed = (claude + omp).filter { files[$0.path]?.offset != $0.size }.sorted { $0.modified > $1.modified }
        for start in stride(from: 0, to: owed.count, by: Self.batch) {
            for transcript in owed[start..<min(start + Self.batch, owed.count)] { carryOn(transcript, finder) }
            if start + Self.batch < owed.count { publish(claude: claude, omp: omp) }
            write()
        }
        countDatabase(finder)
        let present = Set((claude + omp).map(\.path))
        files = files.filter { present.contains($0.key) }
        openings = openings.filter { present.contains($0.key) }
        publish(claude: claude, omp: omp)
        write()
        lock.withLock {
            isLooking = false
            lookedAt = Date()
        }
    }

    private func publish(claude: [Transcript], omp: [Transcript]) {
        var found: [String: WorkedPlace] = [:]
        for (session, group) in Dictionary(grouping: claude, by: \.session) {
            let main = group.first(where: \.isMain).flatMap { files[$0.path]?.tally } ?? PlaceTally()
            let sent = group.filter { !$0.isMain }.sorted { $0.path < $1.path }.compactMap { files[$0.path]?.tally }
            found[session] = main.joined(with: sent).place(backgrounds: backgrounds)
        }
        for (id, tally) in ompTallies(omp) { found[id] = tally.place(backgrounds: backgrounds) }
        for (id, session) in sessions { found[id] = session.tally.place(backgrounds: backgrounds) }
        lock.withLock { placed = found }
    }

    private func write() {
        guard let file, isUnwritten, Date().timeIntervalSince(writtenAt) > Self.writesEvery,
            let data = try? JSONEncoder().encode(Book(version: Self.version, files: files, sessions: sessions))
        else { return }
        try? data.write(to: file, options: .atomic)
        isUnwritten = false
        writtenAt = Date()
    }

    private func paths(tool: String, input: [String: Any], folder: String?) -> [(path: String, points: Double)] {
        PlaceReading.paths(tool: tool, input: input, folder: folder, standing: sources.standing, home: sources.home)
    }

    /// One call counts once for each project it was pointed at, by the most it did there.
    private func count(
        _ paths: [(path: String, points: Double)], into tally: inout PlaceTally, _ finder: ProjectFinder
    ) {
        var found: [Project: Double] = [:]
        for (path, points) in paths {
            guard let project = finder.project(of: path) else { continue }
            found[project] = max(found[project] ?? 0, points)
        }
        tally.add(found, backgrounds: backgrounds)
    }

    /// Claude Code files a conversation under its folder's path with every sign but letters and digits
    /// written as a dash, and what the agents it sent out did in a folder beside it.
    static func folderName(of directory: String) -> String {
        String(directory.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    private func claudeTranscripts() -> [Transcript] {
        sources.standing.sorted().flatMap { directory -> [Transcript] in
            let root = sources.claudeProjects + "/" + Self.folderName(of: directory)
            var found: [Transcript] = []
            for name in names(in: root) {
                let stem = (name as NSString).deletingPathExtension
                guard UUID(uuidString: stem) != nil else { continue }
                if name.hasSuffix(".jsonl") {
                    add(root + "/" + name, session: stem, isMain: true, to: &found)
                } else {
                    let agents = root + "/" + name + "/subagents"
                    for agent in names(in: agents) where agent.hasSuffix(".jsonl") {
                        add(agents + "/" + agent, session: stem, isMain: false, to: &found)
                    }
                }
            }
            return found
        }
    }

    private func ompTranscripts() -> [Transcript] {
        names(in: sources.ompSessions).flatMap { project -> [Transcript] in
            let root = sources.ompSessions + "/" + project
            var found: [Transcript] = []
            for name in names(in: root) where name.hasSuffix(".jsonl") {
                add(root + "/" + name, session: name, isMain: true, to: &found)
            }
            return found
        }
    }

    private func names(in folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    }

    private func add(_ path: String, session: String, isMain: Bool, to found: inout [Transcript]) {
        guard let facts = WorkScan.facts(path), !facts.isDirectory else { return }
        found.append(
            Transcript(path: path, size: facts.size, modified: facts.modified, session: session, isMain: isMain))
    }

    private func carryOn(_ transcript: Transcript, _ finder: ProjectFinder) {
        var entry = files[transcript.path] ?? Entry(offset: 0, tally: PlaceTally())
        if transcript.size < entry.offset { entry = Entry(offset: 0, tally: PlaceTally()) }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: transcript.path), options: .mappedIfSafe) else {
            return
        }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let start = raw.baseAddress else { return }
            while entry.offset < raw.count,
                let newline = memchr(start + entry.offset, 0x0a, raw.count - entry.offset)
            {
                let length = start.distance(to: UnsafeRawPointer(newline)) - entry.offset
                let line = UnsafeRawBufferPointer(start: start + entry.offset, count: length)
                entry.offset += length + 1
                guard ByteSearch.contains(line, "\"tool_use\"") || ByteSearch.contains(line, "\"toolCall\"") else {
                    continue
                }
                pooled { read(line, into: &entry.tally, finder) }
            }
        }
        files[transcript.path] = entry
        isUnwritten = true
    }

    /// Counts the calls of one line, which is one answer of the model whichever agent wrote it.
    private func read(_ line: UnsafeRawBufferPointer, into tally: inout PlaceTally, _ finder: ProjectFinder) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            let message = object["message"] as? [String: Any], message["role"] as? String == "assistant",
            let blocks = message["content"] as? [[String: Any]]
        else { return }
        for block in blocks {
            guard ["tool_use", "toolCall"].contains(block["type"] as? String), let name = block["name"] as? String,
                let input = (block["input"] ?? block["arguments"]) as? [String: Any]
            else { continue }
            count(paths(tool: name, input: input, folder: object["cwd"] as? String), into: &tally, finder)
        }
    }

    /// Oh My Pi moves a conversation to a new file that holds everything said before, so the newest
    /// speaks for it, under its own id and under each it was known by.
    private func ompTallies(_ transcripts: [Transcript]) -> [String: PlaceTally] {
        for transcript in transcripts where openings[transcript.path] == nil {
            guard let opening = OmpTranscript.opening(atPath: transcript.path) else { continue }
            let name = (transcript.session as NSString).deletingPathExtension
            openings[transcript.path] = (opening.sessionID ?? name, opening.continues)
        }
        let earlier = Dictionary(openings.values.map { ($0.id, $0.continues) }, uniquingKeysWith: { first, _ in first })
        var tallies: [String: PlaceTally] = [:]
        for transcript in transcripts.sorted(by: { $0.modified < $1.modified }) {
            guard let tally = files[transcript.path]?.tally, var id = openings[transcript.path]?.id else { continue }
            var visited: Set<String> = []
            while visited.insert(id).inserted {
                tallies[id] = tally
                guard let before = earlier[id] ?? nil else { break }
                id = before
            }
        }
        return tallies
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func countDatabase(_ finder: ProjectFinder) {
        let stamp = ["", "-wal"].map { WorkScan.facts(sources.opencodeDatabase + $0)?.modified }
        guard stamp[0] != nil, stamp != databaseStamp else { return }
        var opened: OpaquePointer?
        let status = sqlite3_open_v2(sources.opencodeDatabase, &opened, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(opened) }
        guard status == SQLITE_OK, let database = opened else { return }
        sqlite3_busy_timeout(database, 500)
        var listed: [String: (updated: Int64, directory: String)] = [:]
        let isListed = rows("SELECT id, time_updated, directory FROM session_v2 WHERE parent_id IS NULL", in: database) {
            listed[Self.text($0, 0)] = (sqlite3_column_int64($0, 1), Self.text($0, 2))
        }
        guard isListed else { return }
        listed = listed.filter { sources.standing.contains($0.value.directory) }
        if sessions.contains(where: { listed[$0.key] == nil }) {
            sessions = sessions.filter { listed[$0.key] != nil }
            isUnwritten = true
        }
        for (id, session) in listed where sessions[id]?.updated != session.updated {
            guard let tally = tally(of: id, in: session.directory, database, finder) else { return }
            sessions[id] = Session(updated: session.updated, tally: tally)
            isUnwritten = true
        }
        databaseStamp = stamp
    }

    private func tally(
        of id: String, in directory: String, _ database: OpaquePointer, _ finder: ProjectFinder
    ) -> PlaceTally? {
        let calls = """
            SELECT json_extract(part.value, '$.name'), json_extract(part.value, '$.state.input')
            FROM session_message AS message, json_each(message.data, '$.content') AS part
            WHERE message.session_id = ?1 AND message.type = 'assistant'
              AND json_extract(part.value, '$.type') = 'tool' ORDER BY message.seq, part.key
            """
        var tally = PlaceTally()
        let isRead = rows(calls, bind: id, in: database) { row in
            guard
                let input = try? JSONSerialization.jsonObject(with: Data(Self.text(row, 1).utf8)) as? [String: Any]
            else { return }
            count(paths(tool: Self.text(row, 0), input: input, folder: directory), into: &tally, finder)
        }
        return isRead ? tally : nil
    }

    private func rows(
        _ sql: String, bind id: String? = nil, in database: OpaquePointer, _ read: (OpaquePointer) -> Void
    ) -> Bool {
        var prepared: OpaquePointer?
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
            return false
        }
        if let id { sqlite3_bind_text(statement, 1, id, -1, Self.transient) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: pooled { read(statement) }
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(row, column).map { String(cString: $0) } ?? ""
    }
}
