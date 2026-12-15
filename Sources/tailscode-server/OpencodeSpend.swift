import CSQLite
import Foundation

/// What an OpenCode conversation cost, read from OpenCode's own SQLite ledger.
///
/// OpenCode prices every step itself and keeps that figure beside the tokens and model on the
/// message, and its session row carries the conversation's whole rollup, including calls that
/// leave no priced message of their own such as naming the conversation. Reading the ledger keeps
/// the dollars OpenCode itself reports instead of pricing another maker's model through Claude's
/// rate table. Both layouts are read — the legacy `session`/`message` tables and OpenCode 2's
/// `session_v2`/`session_message` pair — with a conversation's subagent sessions folded into the
/// prompt that was answering when their calls ran.
struct OpencodeSpend: Sendable {
    let databasePath: String

    init(databasePath: String) {
        self.databasePath = databasePath
    }

    static func databasePath(
        home: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let dataHome =
            environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (home as NSString).appendingPathComponent(".local/share")
        return (dataHome as NSString).appendingPathComponent("opencode/opencode.db")
    }

    func report(sessionID: String) -> SpendReport? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        var database: OpaquePointer?
        guard sqlite3_open_v2(databasePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            let database
        else {
            if let database { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 500)
        return OpencodeLedgerReader(database: database).report(sessionID: sessionID)
    }
}

private struct OpencodeLedgerReader {
    let database: OpaquePointer

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let maxTurns = 400
    private static let tolerance = 1e-9

    private struct SessionRow {
        var id: String
        var depth: Int
        var cost: Double
        var tokens: TokenCounts
        var createdAt: Date
        var model: String?
        var revert: String?
    }

    private struct Family {
        var sessions: [SessionRow]
        var events: [Event]

        var root: SessionRow? { sessions.first { $0.depth == 0 } }
    }

    private struct Event {
        enum Kind {
            case user
            case assistant
            case compaction
        }

        var sessionID: String
        var depth: Int
        var id: String
        var kind: Kind
        var at: Date
        var end: Date?
        var cost: Double?
        var tokens: TokenCounts
        var model: String?
        var text: String?
    }

    private struct Prompt {
        var at: Date
        var text: String?
    }

    private struct ModelTally {
        var costUSD = 0.0
        var tokens = TokenCounts()
    }

    private struct TurnDraft {
        var at: Date
        var prompt: String?
        var model: String?
        var calls = 0
        var tokens = TokenCounts()
        var costUSD = 0.0
        var lastEnd: Date?
        var models: [String: ModelTally] = [:]
    }

    func report(sessionID: String) -> SpendReport? {
        let legacy = legacyFamily(sessionID: sessionID)
        let modern = modernFamily(sessionID: sessionID)
        let family: Family?
        switch (legacy, modern) {
        case let (legacy?, modern?):
            let legacyEnd = legacy.events.map(\.at).max() ?? .distantPast
            let modernEnd = modern.events.map(\.at).max() ?? .distantPast
            family = modernEnd > legacyEnd ? modern : legacy
        case let (legacy?, nil):
            family = legacy
        case let (nil, modern?):
            family = modern
        case (nil, nil):
            family = nil
        }
        guard let family else { return nil }
        return Self.assemble(family, sessionID: sessionID)
    }

    private func modernFamily(sessionID: String) -> Family? {
        let sessionsSQL = """
            WITH RECURSIVE family(id, depth) AS (
                SELECT id, 0 FROM session_v2 WHERE id = ?1
                UNION ALL
                SELECT child.id, family.depth + 1
                FROM session_v2 AS child
                JOIN family ON child.parent_id = family.id
            )
            SELECT family.id, family.depth, session.cost, session.tokens_input,
                   session.tokens_output, session.tokens_reasoning, session.tokens_cache_read,
                   session.tokens_cache_write, session.time_created,
                   json_extract(session.model, '$.providerID'), json_extract(session.model, '$.id'),
                   session.revert
            FROM family
            JOIN session_v2 AS session ON session.id = family.id
            ORDER BY family.depth, session.time_created
            """
        guard let rawSessions = query(sessionsSQL, bind: sessionID, read: Self.sessionRow),
            !rawSessions.isEmpty
        else { return nil }
        let eventsSQL = """
            WITH RECURSIVE family(id, depth) AS (
                SELECT id, 0 FROM session_v2 WHERE id = ?1
                UNION ALL
                SELECT child.id, family.depth + 1
                FROM session_v2 AS child
                JOIN family ON child.parent_id = family.id
            )
            SELECT message.session_id, family.depth, message.id, message.type,
                   message.time_created,
                   CASE WHEN message.type = 'user' THEN json_extract(message.data, '$.text') END,
                   json_extract(message.data, '$.cost'),
                   json_extract(message.data, '$.tokens.input'),
                   json_extract(message.data, '$.tokens.output'),
                   json_extract(message.data, '$.tokens.reasoning'),
                   json_extract(message.data, '$.tokens.cache.read'),
                   json_extract(message.data, '$.tokens.cache.write'),
                   CASE WHEN message.type <> 'user'
                        THEN coalesce(
                            json_extract(message.data, '$.model.providerID'),
                            json_extract(message.data, '$.providerID')) END,
                   CASE WHEN message.type <> 'user'
                        THEN coalesce(
                            json_extract(message.data, '$.model.id'),
                            json_extract(message.data, '$.modelID')) END,
                   json_extract(message.data, '$.time.created'),
                   json_extract(message.data, '$.time.completed')
            FROM session_message AS message
            JOIN family ON family.id = message.session_id
            WHERE message.type IN ('user', 'assistant', 'compaction')
            ORDER BY message.time_created, message.rowid
            """
        let events = query(eventsSQL, bind: sessionID, read: Self.eventRow) ?? []
        return Family(sessions: rawSessions, events: events.compactMap { $0 })
    }

    private func legacyFamily(sessionID: String) -> Family? {
        let sessionsSQL = """
            WITH RECURSIVE family(id, depth) AS (
                SELECT id, 0 FROM session WHERE id = ?1
                UNION ALL
                SELECT child.id, family.depth + 1
                FROM session AS child
                JOIN family ON child.parent_id = family.id
            )
            SELECT family.id, family.depth, session.cost, session.tokens_input,
                   session.tokens_output, session.tokens_reasoning, session.tokens_cache_read,
                   session.tokens_cache_write, session.time_created,
                   json_extract(session.model, '$.providerID'), json_extract(session.model, '$.id'),
                   session.revert
            FROM family
            JOIN session ON session.id = family.id
            ORDER BY family.depth, session.time_created
            """
        guard let rawSessions = query(sessionsSQL, bind: sessionID, read: Self.sessionRow),
            !rawSessions.isEmpty
        else { return nil }
        let eventsSQL = """
            WITH RECURSIVE family(id, depth) AS (
                SELECT id, 0 FROM session WHERE id = ?1
                UNION ALL
                SELECT child.id, family.depth + 1
                FROM session AS child
                JOIN family ON child.parent_id = family.id
            )
            SELECT message.session_id, family.depth, message.id,
                   json_extract(message.data, '$.role'), message.time_created,
                   CASE WHEN json_extract(message.data, '$.role') = 'user' THEN
                       (SELECT group_concat(json_extract(part.data, '$.text'), char(10))
                        FROM part
                        WHERE part.message_id = message.id
                          AND json_extract(part.data, '$.type') = 'text')
                   END,
                   json_extract(message.data, '$.cost'),
                   json_extract(message.data, '$.tokens.input'),
                   json_extract(message.data, '$.tokens.output'),
                   json_extract(message.data, '$.tokens.reasoning'),
                   json_extract(message.data, '$.tokens.cache.read'),
                   json_extract(message.data, '$.tokens.cache.write'),
                   coalesce(
                       json_extract(message.data, '$.providerID'),
                       json_extract(message.data, '$.model.providerID')),
                   coalesce(
                       json_extract(message.data, '$.modelID'),
                       json_extract(message.data, '$.model.id')),
                   json_extract(message.data, '$.time.created'),
                   json_extract(message.data, '$.time.completed')
            FROM message
            JOIN family ON family.id = message.session_id
            WHERE json_extract(message.data, '$.role') IN ('user', 'assistant')
            ORDER BY message.time_created, message.rowid
            """
        let events = query(eventsSQL, bind: sessionID, read: Self.eventRow) ?? []
        return Family(sessions: rawSessions, events: events.compactMap { $0 })
    }

    private func query<T>(
        _ sql: String, bind value: String, read: (OpaquePointer) -> T?
    ) -> [T]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
            let statement
        else { return nil }
        defer { sqlite3_finalize(statement) }
        let bound = value.withCString {
            sqlite3_bind_text(statement, 1, $0, -1, Self.transient)
        }
        guard bound == SQLITE_OK else { return nil }
        var rows: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                if let row = read(statement) { rows.append(row) }
            } else if step == SQLITE_DONE {
                return rows
            } else {
                return nil
            }
        }
    }

    private static func sessionRow(_ statement: OpaquePointer) -> SessionRow? {
        guard let id = text(statement, 0) else { return nil }
        let tokenTotal = tokenCounts(
            input: integer(statement, 3) ?? 0, output: integer(statement, 4) ?? 0,
            reasoning: integer(statement, 5) ?? 0, cacheRead: integer(statement, 6) ?? 0,
            cacheWrite: integer(statement, 7) ?? 0)
        return SessionRow(
            id: id, depth: integer(statement, 1) ?? 0, cost: number(statement, 2) ?? 0,
            tokens: tokenTotal, createdAt: date(milliseconds: number(statement, 8)) ?? .distantPast,
            model: model(provider: text(statement, 9), id: text(statement, 10)),
            revert: text(statement, 11))
    }

    private static func eventRow(_ statement: OpaquePointer) -> Event? {
        guard let sessionID = text(statement, 0),
            let id = text(statement, 2),
            let rawKind = text(statement, 3),
            let kind = eventKind(rawKind),
            let at = date(milliseconds: number(statement, 4) ?? number(statement, 14))
        else { return nil }
        let cost = kind == .user ? nil : number(statement, 6)
        let tokens = tokenCounts(
            input: integer(statement, 7) ?? 0, output: integer(statement, 8) ?? 0,
            reasoning: integer(statement, 9) ?? 0, cacheRead: integer(statement, 10) ?? 0,
            cacheWrite: integer(statement, 11) ?? 0)
        return Event(
            sessionID: sessionID, depth: integer(statement, 1) ?? 0, id: id, kind: kind, at: at,
            end: kind == .user ? nil : date(milliseconds: number(statement, 15)),
            cost: cost, tokens: tokens,
            model: kind == .user ? nil : model(provider: text(statement, 12), id: text(statement, 13)),
            text: kind == .user ? text(statement, 5) : nil)
    }

    private static func eventKind(_ raw: String) -> Event.Kind? {
        switch raw {
        case "user": return .user
        case "assistant": return .assistant
        case "compaction": return .compaction
        default: return nil
        }
    }

    private static func tokenCounts(
        input: Int, output: Int, reasoning: Int, cacheRead: Int, cacheWrite: Int
    ) -> TokenCounts {
        TokenCounts(
            input: input, output: output + reasoning, cacheRead: cacheRead,
            cacheWrite5m: cacheWrite, cacheWrite1h: 0)
    }

    private static func model(provider: String?, id: String?) -> String? {
        let provider = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !provider.isEmpty, !id.isEmpty { return "\(provider)/\(id)" }
        return id.isEmpty ? nil : id
    }

    private static func date(milliseconds: Double?) -> Date? {
        guard let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
            let pointer = sqlite3_column_text(statement, column)
        else { return nil }
        return String(cString: pointer)
    }

    private static func number(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, column)
    }

    private static func integer(_ statement: OpaquePointer, _ column: Int32) -> Int? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, column))
    }

    private static func revertMessageID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let data = raw.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = object["messageID"] as? String, !id.isEmpty
        {
            return id
        }
        if raw.hasPrefix("{") { return nil }
        return raw
    }

    private static func promptText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = ReplyStyle.strip(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(160))
    }

    private static func promptIndex(at date: Date, in prompts: [Prompt]) -> Int {
        var low = 0
        var high = prompts.count - 1
        var found = -1
        while low <= high {
            let middle = (low + high) / 2
            if prompts[middle].at <= date {
                found = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return found
    }

    private struct TokenGap {
        var input = 0
        var output = 0
        var cacheRead = 0
        var cacheWrite5m = 0
        var cacheWrite1h = 0

        var isEmpty: Bool {
            input == 0 && output == 0 && cacheRead == 0 && cacheWrite5m == 0 && cacheWrite1h == 0
        }

        var counts: TokenCounts {
            TokenCounts(
                input: input, output: output, cacheRead: cacheRead, cacheWrite5m: cacheWrite5m,
                cacheWrite1h: cacheWrite1h)
        }
    }

    private static func positiveGap(_ rollup: Int, _ computed: Int) -> Int {
        max(0, rollup - computed)
    }

    private static func assemble(_ family: Family, sessionID: String) -> SpendReport? {
        guard let root = family.root else { return nil }
        var events = family.events
        var reconciles = true
        if let revert = revertMessageID(root.revert),
            let boundary = events.firstIndex(where: { $0.id == revert })
        {
            events = Array(events[..<boundary])
            reconciles = false
        }
        let prompts = events.filter { $0.depth == 0 && $0.kind == .user }.map {
            Prompt(at: $0.at, text: promptText($0.text))
        }
        var drafts: [TurnDraft] = []
        var draftIndexes: [Int: Int] = [:]
        var computedCost = 0.0
        var computedTokens = TokenCounts()

        for event in events where event.kind != .user {
            guard let cost = event.cost, cost.isFinite, cost >= 0 else { continue }
            let key = promptIndex(at: event.at, in: prompts)
            let index: Int
            if let existing = draftIndexes[key] {
                index = existing
            } else {
                let start = key >= 0 ? prompts[key] : Prompt(at: event.at, text: nil)
                index = drafts.count
                draftIndexes[key] = index
                drafts.append(TurnDraft(at: start.at, prompt: start.text))
            }
            var draft = drafts[index]
            draft.calls += 1
            draft.costUSD += cost
            draft.tokens = draft.tokens + event.tokens
            if draft.model == nil { draft.model = event.model }
            let modelKey = event.model ?? "unknown"
            var tally = draft.models[modelKey] ?? ModelTally()
            tally.costUSD += cost
            tally.tokens = tally.tokens + event.tokens
            draft.models[modelKey] = tally
            let end = event.end ?? event.at
            if let lastEnd = draft.lastEnd {
                draft.lastEnd = max(lastEnd, end)
            } else {
                draft.lastEnd = end
            }
            drafts[index] = draft
            computedCost += cost
            computedTokens = computedTokens + event.tokens
        }

        let rollupCost = family.sessions.reduce(0.0) { $0 + $1.cost }
        let rollupTokens = family.sessions.reduce(TokenCounts()) { $0 + $1.tokens }
        var addedCost = 0.0
        var addedTokens = TokenGap()
        if reconciles {
            addedCost = max(0, rollupCost - computedCost)
            addedTokens = TokenGap(
                input: positiveGap(rollupTokens.input, computedTokens.input),
                output: positiveGap(rollupTokens.output, computedTokens.output),
                cacheRead: positiveGap(rollupTokens.cacheRead, computedTokens.cacheRead),
                cacheWrite5m: positiveGap(
                    rollupTokens.cacheWrite5m, computedTokens.cacheWrite5m),
                cacheWrite1h: positiveGap(
                    rollupTokens.cacheWrite1h, computedTokens.cacheWrite1h))
        }
        let totalCost = computedCost + addedCost
        guard totalCost.isFinite, totalCost > 0 else { return nil }
        let totalTokens = computedTokens + addedTokens.counts

        drafts.sort { $0.at < $1.at }
        if drafts.isEmpty {
            drafts.append(TurnDraft(at: root.createdAt, prompt: nil, model: root.model))
        }
        if addedCost > tolerance || !addedTokens.isEmpty {
            var first = drafts[0]
            first.costUSD += addedCost
            first.tokens = first.tokens + addedTokens.counts
            first.calls += 1
            first.model = first.model ?? root.model
            let modelKey = first.model ?? "unknown"
            var tally = first.models[modelKey] ?? ModelTally()
            tally.costUSD += addedCost
            tally.tokens = tally.tokens + addedTokens.counts
            first.models[modelKey] = tally
            drafts[0] = first
        }

        struct ModelTotal {
            var turns = 0
            var tokens = TokenCounts()
            var costUSD = 0.0
        }
        var modelTotals: [String: ModelTotal] = [:]
        for draft in drafts {
            for (model, tally) in draft.models {
                var total = modelTotals[model] ?? ModelTotal()
                total.turns += 1
                total.tokens = total.tokens + tally.tokens
                total.costUSD += tally.costUSD
                modelTotals[model] = total
            }
        }
        let byModel = modelTotals.map {
            SpendModel(
                model: $0.key, turns: $0.value.turns, tokens: $0.value.tokens,
                costUSD: $0.value.costUSD)
        }.sorted {
            if $0.costUSD != $1.costUSD { return $0.costUSD > $1.costUSD }
            return $0.model < $1.model
        }
        let allTurns = drafts.map { draft in
            SpendTurn(
                at: draft.at,
                seconds: draft.lastEnd.map { max(0, $0.timeIntervalSince(draft.at)) },
                model: draft.model, calls: draft.calls, tokens: draft.tokens,
                costUSD: draft.costUSD, prompt: draft.prompt)
        }
        return SpendReport(
            costUSD: totalCost, tokens: totalTokens,
            turns: Array(allTurns.suffix(maxTurns)), byModel: byModel,
            startedAt: drafts.first?.at,
            endedAt: drafts.compactMap(\.lastEnd).max() ?? drafts.last?.at)
    }
}
