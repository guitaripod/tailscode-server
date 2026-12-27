import CSQLite
import Foundation
import Testing
import TranscriptKit

@testable import tailscode_server

/// How long each conversation was worked in, as `GET /sessions` says it.
@Suite struct AgentHoursTests {
    private let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("hours-\(UUID().uuidString)", isDirectory: true)

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_790_000_000 + seconds) }

    private func hours() -> AgentHours {
        AgentHours(
            opencodeDatabase: root.appendingPathComponent("opencode.db").path,
            ompSessions: root.appendingPathComponent("omp").path, stateDirectory: root)
    }

    private func counted(_ hours: AgentHours) -> [String: WorkedTime] {
        hours.look()
        return hours.work()
    }

    private func writeOmp(_ id: String, _ rows: [[String: Any]], continues: String? = nil) throws {
        let folder = root.appendingPathComponent("omp/-work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var header: [String: Any] = ["type": "session", "id": id, "cwd": "/work", "timestamp": stamp(0)]
        header["continuationOf"] = continues
        let lines = try ([header] + rows).map { try JSONSerialization.data(withJSONObject: $0) }
        try Data(lines.joined(separator: Data("\n".utf8)) + Data("\n".utf8))
            .write(to: folder.appendingPathComponent("2026_\(id).jsonl"))
    }

    private func stamp(_ seconds: Double) -> String {
        at(seconds).ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true)) + "Z"
    }

    private func omp(_ role: String, _ seconds: Double, stop: String? = nil, tool: String? = nil) -> [String: Any] {
        var message: [String: Any] = [
            "role": role, "content": tool.map { [["type": "toolCall", "name": $0]] } ?? [["type": "text", "text": "x"]],
        ]
        message["stopReason"] = stop
        return ["type": "message", "timestamp": stamp(seconds), "message": message]
    }

    @Test func aTranscriptOfOhMyPiIsItsTurnsAndNotTheTimeBetweenThem() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeOmp("one", [
            omp("user", 0), omp("assistant", 10, stop: "toolUse", tool: "bash"), omp("toolResult", 60),
            omp("assistant", 70, stop: "stop"),
            omp("user", 5_000), omp("assistant", 5_010, stop: "toolUse", tool: "ask"),
            omp("toolResult", 9_000), omp("assistant", 9_020, stop: "stop"),
            ["type": "custom", "customType": "session_exit", "timestamp": stamp(20_000)],
        ])
        #expect(counted(hours())["one"]?.reading(turnOpen: false).seconds.rounded() == 100)
    }

    @Test func aConversationOhMyPiMovedIsCountedOnceUnderBothIDs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let before = [omp("user", 0), omp("assistant", 30, stop: "stop")]
        try writeOmp("first", before)
        try writeOmp("second", before + [omp("user", 100), omp("assistant", 115, stop: "stop")], continues: "first")
        let found = counted(hours())
        #expect(found["first"]?.reading(turnOpen: false).seconds.rounded() == 45)
        #expect(found["second"] == found["first"])
    }

    private func execute(_ sql: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(root.appendingPathComponent("opencode.db").path, &database) == SQLITE_OK)
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func message(_ seq: Int, _ type: String, _ began: Int, to end: Int? = nil, content: String = "[]") -> String {
        let base = 1_790_000_000_000
        let completed = end.map { #","completed":\#(base + $0 * 1_000)"# } ?? ""
        let data = #"{"time":{"created":\#(base + began * 1_000)\#(completed)},"content":\#(content)}"#
        return "INSERT INTO session_message VALUES ('m\(seq)','ses',\(seq),'\(type)',\(base + began * 1_000),'\(data)');"
    }

    @Test func aSessionOfOpencodeIsItsTurnsWithoutTheQuestionItStoodAt() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let base = 1_790_000_000_000
        let question =
            #"[{"type":"tool","name":"question","time":{"created":\#(base + 110_000),"completed":\#(base + 900_000)}}]"#
        try execute(
            """
            CREATE TABLE session_v2 (id TEXT, parent_id TEXT, time_updated INTEGER);
            CREATE TABLE session_message (id TEXT, session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT);
            INSERT INTO session_v2 VALUES ('ses', NULL, 1), ('child', 'ses', 1);
            """ + message(0, "user", 0) + message(1, "assistant", 1, to: 40) + message(2, "user", 100)
                + message(3, "assistant", 101, to: 905, content: question) + message(4, "idle", 906))
        let hours = hours()
        #expect(counted(hours)["ses"]?.reading(turnOpen: false).seconds.rounded() == 56)
        #expect(hours.work()["child"] == nil)

        try execute("UPDATE session_v2 SET time_updated = 2 WHERE id = 'ses';" + message(5, "user", 1_000))
        #expect(counted(hours)["ses"]?.reading(turnOpen: true).turnStartedAt == at(1_000))
        #expect(counted(self.hours())["ses"]?.reading(turnOpen: false).seconds.rounded() == 56)
    }

    private func worked(_ turns: [(Double, Double)]) -> WorkedTime {
        turns.reduce(into: WorkedTime()) { work, turn in
            work.take(.prompt, at: at(turn.0))
            work.take(.end(byAgent: true), at: at(turn.1))
        }
    }

    private func store(_ fields: String) throws -> SessionStore {
        let json = #"""
            {"id":"a","title":"T","model":"opus","effort":"high",\#(fields),
             "createdAt":"2026-11-04T10:00:00Z","updatedAt":"2026-11-04T10:05:00Z","messages":[]}
            """#
        let url = root.appendingPathComponent("store/sessions.json")
        StoreWriter(url: url).write([try JSONCoding.decoder.decode(Session.self, from: Data(json.utf8))], generation: 1)
        return SessionStore(
            runner: ClaudeRunner(claudePath: "/bin/false", workdir: root.path, permissionMode: "default"),
            defaults: MachineDefaults(modelOverride: "sonnet", effortOverride: "medium", home: root.path),
            storeURL: url, projectsDir: root.path)
    }

    @Test func aChatThatWentThroughSeveralTranscriptsCountsEachHourOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try store(#""claudeSessionID":"now","priorClaudeSessionIDs":["old","copied"]"#)
        let work = [
            "old": worked([(0, 100)]), "copied": worked([(500, 520)]), "now": worked([(500, 520), (600, 607)]),
        ]
        let row = try #require(await store.list(work: work).first)
        #expect(row.workedSeconds == 127)
        #expect(row.turnStartedAt == nil)
        #expect(await store.list().first?.workedSeconds == nil)
    }

    @Test func aTurnUnderWayIsSaidByWhenItBeganSoTheListStandsStill() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try store(#""claudeSessionID":"now""#)
        var work = worked([(0, 100)])
        work.take(.prompt, at: at(200))
        let first = try #require(await store.list(activeClaudeIDs: ["now"], work: ["now": work]).first)
        work.take(.step(byAgent: true), at: at(260))
        let later = try #require(await store.list(activeClaudeIDs: ["now"], work: ["now": work]).first)
        #expect(first == later)
        #expect(first.workedSeconds == 100)
        #expect(first.turnStartedAt == at(200))
        #expect(await store.list(work: ["now": work]).first?.workedSeconds == 160)
    }

    @Test func anAgentsChatIsFoundByTheAgentsOwnID() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try store(#""agent":"opencode","agentSessionID":"ses""#)
        #expect(await store.list(work: ["ses": worked([(0, 42)])]).first?.workedSeconds == 42)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["HOURS_HOME"] != nil))
    func thisMachine() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try #require(ProcessInfo.processInfo.environment["HOURS_HOME"])
        let hours = AgentHours(
            opencodeDatabase: OpencodeSpend.databasePath(home: home),
            ompSessions: OmpLibrary.sessionsDirectory(home: home, environment: [:]), stateDirectory: root)
        for pass in ["first", "second"] {
            let start = Date()
            hours.look()
            print(pass, hours.work().count, "in", Date().timeIntervalSince(start))
        }
        for (id, work) in hours.work().sorted(by: { $0.value.settled > $1.value.settled }).prefix(8) {
            let span = (work.lastAt ?? .now).timeIntervalSince(work.beganAt ?? .now)
            print(id, Int(work.reading(turnOpen: false).seconds), "of", Int(span))
        }
    }
}
