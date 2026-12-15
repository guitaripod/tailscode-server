import CSQLite
import Foundation
import Testing

@testable import tailscode_server

@Suite("What an opencode conversation cost")
struct OpencodeSpendTests {
    private final class LedgerFixture {
        let path: String
        private var database: OpaquePointer?

        init() throws {
            path = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("opencode-spend-\(UUID().uuidString).db").path
            var handle: OpaquePointer?
            guard sqlite3_open(path, &handle) == SQLITE_OK, let handle else {
                throw FixtureError.sql("could not open the fixture database")
            }
            database = handle
        }

        deinit {
            close()
            for suffix in ["", "-journal", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: path + suffix)
            }
        }

        enum FixtureError: Error {
            case sql(String)
        }

        func close() {
            if let database { sqlite3_close(database) }
            database = nil
        }

        func execute(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            let result = sqlite3_exec(database, sql, nil, nil, &message)
            guard result == SQLITE_OK else {
                let words = message.map { String(cString: $0) } ?? "sqlite error"
                if let message { sqlite3_free(message) }
                throw FixtureError.sql(words)
            }
        }

        private func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
        }

        private func literal(_ value: String?) -> String {
            value.map(quoted) ?? "NULL"
        }

        func encode(_ object: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: object)
            return String(decoding: data, as: UTF8.self)
        }

        func createModernSchema() throws {
            try execute(
                """
                CREATE TABLE session_v2 (
                    id TEXT PRIMARY KEY, parent_id TEXT, cost REAL NOT NULL DEFAULT 0,
                    tokens_input INTEGER NOT NULL DEFAULT 0, tokens_output INTEGER NOT NULL DEFAULT 0,
                    tokens_reasoning INTEGER NOT NULL DEFAULT 0,
                    tokens_cache_read INTEGER NOT NULL DEFAULT 0,
                    tokens_cache_write INTEGER NOT NULL DEFAULT 0, model TEXT,
                    time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, revert TEXT
                );
                CREATE TABLE session_message (
                    id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL,
                    seq INTEGER NOT NULL DEFAULT 0, time_created INTEGER NOT NULL,
                    time_updated INTEGER NOT NULL, data TEXT NOT NULL
                );
                """)
        }

        func createLegacySchema() throws {
            try execute(
                """
                CREATE TABLE session (
                    id TEXT PRIMARY KEY, parent_id TEXT, cost REAL NOT NULL DEFAULT 0,
                    tokens_input INTEGER NOT NULL DEFAULT 0, tokens_output INTEGER NOT NULL DEFAULT 0,
                    tokens_reasoning INTEGER NOT NULL DEFAULT 0,
                    tokens_cache_read INTEGER NOT NULL DEFAULT 0,
                    tokens_cache_write INTEGER NOT NULL DEFAULT 0, model TEXT,
                    time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, revert TEXT
                );
                CREATE TABLE message (
                    id TEXT PRIMARY KEY, session_id TEXT NOT NULL, time_created INTEGER NOT NULL,
                    time_updated INTEGER NOT NULL, data TEXT NOT NULL
                );
                CREATE TABLE part (
                    id TEXT PRIMARY KEY, message_id TEXT NOT NULL, session_id TEXT NOT NULL,
                    time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL
                );
                """)
        }

        func addModernSession(
            id: String, parentID: String? = nil, cost: Double = 0, input: Int = 0,
            output: Int = 0, reasoning: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
            provider: String? = "opencode-go", modelID: String? = "deepseek-v4.1-flash",
            created: Int, updated: Int? = nil, revert: String? = nil
        ) throws {
            let model = encode(
                ["providerID": provider as Any, "id": modelID as Any, "variant": "max"])
            try execute(
                """
                INSERT INTO session_v2 VALUES (
                    \(quoted(id)), \(literal(parentID)), \(cost), \(input), \(output), \(reasoning),
                    \(cacheRead), \(cacheWrite), \(literal(model)), \(created), \(updated ?? created),
                    \(literal(revert))
                );
                """)
        }

        func addModernMessage(
            sessionID: String, id: String, type: String, at: Int, seq: Int = 0, data: String
        ) throws {
            try execute(
                """
                INSERT INTO session_message VALUES (
                    \(quoted(id)), \(quoted(sessionID)), \(quoted(type)), \(seq), \(at), \(at),
                    \(quoted(data))
                );
                """)
        }

        func addLegacySession(
            id: String, parentID: String? = nil, cost: Double = 0, input: Int = 0,
            output: Int = 0, reasoning: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
            provider: String? = "opencode-go", modelID: String? = "deepseek-v4-pro",
            created: Int, revert: String? = nil
        ) throws {
            let model = encode(["providerID": provider as Any, "id": modelID as Any])
            try execute(
                """
                INSERT INTO session VALUES (
                    \(quoted(id)), \(literal(parentID)), \(cost), \(input), \(output), \(reasoning),
                    \(cacheRead), \(cacheWrite), \(literal(model)), \(created), \(created),
                    \(literal(revert))
                );
                """)
        }

        func addLegacyMessage(
            sessionID: String, id: String, at: Int, role: String, data: String
        ) throws {
            try execute(
                """
                INSERT INTO message VALUES (
                    \(quoted(id)), \(quoted(sessionID)), \(at), \(at), \(quoted(data))
                );
                """)
        }

        func addLegacyTextPart(messageID: String, sessionID: String, text: String, at: Int) throws {
            let part = encode(["type": "text", "text": text])
            try execute(
                """
                INSERT INTO part VALUES (
                    \(quoted("part-\(messageID)")), \(quoted(messageID)), \(quoted(sessionID)),
                    \(at), \(at), \(quoted(part))
                );
                """)
        }

        var spend: OpencodeSpend { OpencodeSpend(databasePath: path) }
    }

    private func tokens(
        input: Int = 0, output: Int = 0, reasoning: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0
    ) -> [String: Any] {
        [
            "input": input, "output": output, "reasoning": reasoning,
            "cache": ["read": cacheRead, "write": cacheWrite],
        ]
    }

    private func model(_ provider: String, _ id: String) -> [String: Any] {
        ["providerID": provider, "id": id, "variant": "max"]
    }

    private func userData(_ text: String, at: Int) -> [String: Any] {
        ["text": text, "time": ["created": at]]
    }

    private func assistantData(
        provider: String, modelID: String, cost: Double?, tokens: [String: Any],
        created: Int, completed: Int? = nil
    ) -> [String: Any] {
        var data: [String: Any] = [
            "model": model(provider, modelID), "tokens": tokens, "time": ["created": created],
            "finish": "tool-calls",
        ]
        if let cost { data["cost"] = cost }
        if let completed { data["time"] = ["created": created, "completed": completed] }
        return data
    }

    @Test("Provider costs, child sessions and hidden calls add up to the session rollups")
    func modernLedger() throws {
        let fixture = try LedgerFixture()
        try fixture.createModernSchema()
        let t0 = 1_800_000_000_000

        try fixture.addModernSession(
            id: "ses_root", cost: 0.0380, input: 3_900, output: 360, reasoning: 70,
            cacheRead: 9_100, cacheWrite: 50, created: t0, updated: t0 + 20_000)
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "u1", type: "user", at: t0,
            data: fixture.encode(userData("fix the pill", at: t0)))
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "a1", type: "assistant", at: t0 + 1_000, seq: 1,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.0123,
                    tokens: tokens(
                        input: 1_000, output: 100, reasoning: 20, cacheRead: 2_000, cacheWrite: 50),
                    created: t0 + 1_000, completed: t0 + 3_000)))
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "a2", type: "assistant", at: t0 + 3_500, seq: 2,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.0045,
                    tokens: tokens(input: 500, output: 40, cacheRead: 2_000),
                    created: t0 + 3_500, completed: t0 + 5_000)))
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "c1", type: "compaction", at: t0 + 6_000, seq: 3,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.0010,
                    tokens: tokens(input: 300, output: 10, cacheRead: 100),
                    created: t0 + 6_000)))
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "u2", type: "user", at: t0 + 10_000, seq: 4,
            data: fixture.encode(
                userData(
                    "now the docs\n\n<reply-style>\nReply length chosen in Tailscode: telegram.\n</reply-style>",
                    at: t0 + 10_000)))
        try fixture.addModernMessage(
            sessionID: "ses_root", id: "a3", type: "assistant", at: t0 + 11_000, seq: 5,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "kimi-k2", cost: 0.0200,
                    tokens: tokens(input: 2_000, output: 200, reasoning: 50, cacheRead: 5_000),
                    created: t0 + 11_000, completed: t0 + 13_000)))

        try fixture.addModernSession(
            id: "ses_child", parentID: "ses_root", cost: 0.0051, input: 600, output: 30,
            cacheRead: 400, created: t0 + 3_800, updated: t0 + 5_000)
        try fixture.addModernMessage(
            sessionID: "ses_child", id: "cu1", type: "user", at: t0 + 3_800,
            data: fixture.encode(userData("explore the repo", at: t0 + 3_800)))
        try fixture.addModernMessage(
            sessionID: "ses_child", id: "ca1", type: "assistant", at: t0 + 4_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.0050,
                    tokens: tokens(input: 500, output: 25, cacheRead: 400),
                    created: t0 + 4_000, completed: t0 + 4_500)))
        fixture.close()

        let report = try #require(fixture.spend.report(sessionID: "ses_root"))
        #expect(abs(report.costUSD - 0.0431) < 1e-9)
        #expect(report.tokens.input == 4_500)
        #expect(report.tokens.output == 460)
        #expect(report.tokens.cacheRead == 9_500)
        #expect(report.tokens.cacheWrite5m == 50)
        #expect(report.turns.count == 2)
        #expect(report.turns[0].prompt == "fix the pill")
        #expect(report.turns[0].calls == 5)
        #expect(abs(report.turns[0].costUSD - 0.0231) < 1e-9)
        #expect(report.turns[0].model == "opencode-go/deepseek-v4.1-flash")
        #expect(report.turns[0].seconds == 6)
        #expect(report.turns[1].prompt == "now the docs")
        #expect(report.turns[1].calls == 1)
        #expect(abs(report.turns[1].costUSD - 0.02) < 1e-9)
        #expect(report.turns[1].model == "opencode-go/kimi-k2")
        #expect(report.turns[1].seconds == 3)
        #expect(report.startedAt == Date(timeIntervalSince1970: Double(t0) / 1000))
        #expect(report.endedAt == Date(timeIntervalSince1970: Double(t0 + 13_000) / 1000))
        #expect(report.byModel.count == 2)
        #expect(report.byModel[0].model == "opencode-go/deepseek-v4.1-flash")
        #expect(abs(report.byModel[0].costUSD - 0.0231) < 1e-9)
        #expect(report.byModel[0].turns == 1)
        #expect(report.byModel[1].model == "opencode-go/kimi-k2")
        #expect(abs(report.byModel[1].costUSD - 0.02) < 1e-9)
        #expect(report.byModel[1].turns == 1)
        #expect(report.estimated)
    }

    @Test("A paid compaction is part of the turn and its model")
    func compactionCost() throws {
        let fixture = try LedgerFixture()
        try fixture.createModernSchema()
        let t0 = 1_800_000_000_000
        try fixture.addModernSession(
            id: "ses_1", cost: 0.031, input: 2_000, output: 110, cacheRead: 1_000, created: t0)
        try fixture.addModernMessage(
            sessionID: "ses_1", id: "u1", type: "user", at: t0,
            data: fixture.encode(userData("long work", at: t0)))
        try fixture.addModernMessage(
            sessionID: "ses_1", id: "a1", type: "assistant", at: t0 + 1_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.030,
                    tokens: tokens(input: 2_000, output: 100, cacheRead: 1_000),
                    created: t0 + 1_000, completed: t0 + 2_000)))
        try fixture.addModernMessage(
            sessionID: "ses_1", id: "c1", type: "compaction", at: t0 + 3_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.001,
                    tokens: tokens(input: 1_000, output: 10), created: t0 + 3_000)))
        fixture.close()

        let report = try #require(fixture.spend.report(sessionID: "ses_1"))
        #expect(report.turns.count == 1)
        #expect(report.turns[0].calls == 2)
        #expect(abs(report.costUSD - 0.031) < 1e-9)
        #expect(abs(report.turns[0].costUSD - 0.031) < 1e-9)
        #expect(report.turns[0].tokens.input == 3_000)
    }

    @Test("The legacy message and part tables report the same turns")
    func legacyLedger() throws {
        let fixture = try LedgerFixture()
        try fixture.createLegacySchema()
        let t0 = 1_800_100_000_000
        try fixture.addLegacySession(
            id: "ses_old", cost: 0.0123, input: 1_000, output: 100, created: t0)
        try fixture.addLegacyMessage(
            sessionID: "ses_old", id: "u1", at: t0, role: "user",
            data: fixture.encode(["role": "user", "time": ["created": t0]]))
        try fixture.addLegacyTextPart(
            messageID: "u1", sessionID: "ses_old", text: "old question", at: t0)
        try fixture.addLegacyMessage(
            sessionID: "ses_old", id: "a1", at: t0 + 1_000, role: "assistant",
            data: fixture.encode([
                "role": "assistant", "cost": 0.0123,
                "tokens": tokens(input: 1_000, output: 100), "modelID": "deepseek-v4-pro",
                "providerID": "opencode-go",
                "time": ["created": t0 + 1_000, "completed": t0 + 3_000],
            ]))
        fixture.close()

        let report = try #require(fixture.spend.report(sessionID: "ses_old"))
        #expect(abs(report.costUSD - 0.0123) < 1e-9)
        #expect(report.turns.count == 1)
        #expect(report.turns[0].prompt == "old question")
        #expect(report.turns[0].seconds == 3)
        #expect(report.turns[0].model == "opencode-go/deepseek-v4-pro")
        #expect(report.turns[0].tokens.output == 100)
        #expect(report.estimated)
    }

    @Test("A migrated conversation reads the complete legacy copy until OpenCode 2 has newer work")
    func migratedSessionChoosesLiveCopy() throws {
        let fixture = try LedgerFixture()
        try fixture.createModernSchema()
        try fixture.createLegacySchema()
        let t0 = 1_800_150_000_000
        try fixture.addLegacySession(
            id: "ses_migrated", cost: 0.030, input: 2_000, output: 300, created: t0)
        try fixture.addLegacyMessage(
            sessionID: "ses_migrated", id: "u1", at: t0, role: "user",
            data: fixture.encode(["role": "user", "time": ["created": t0]]))
        try fixture.addLegacyTextPart(
            messageID: "u1", sessionID: "ses_migrated", text: "migrated prompt", at: t0)
        for (id, cost, output, start, end) in [
            ("a1", 0.010, 100, t0 + 1_000, t0 + 2_000),
            ("a2", 0.020, 200, t0 + 3_000, t0 + 5_000),
        ] {
            try fixture.addLegacyMessage(
                sessionID: "ses_migrated", id: id, at: start, role: "assistant",
                data: fixture.encode([
                    "role": "assistant", "cost": cost,
                    "tokens": tokens(input: 1_000, output: output),
                    "modelID": "deepseek-v4-pro", "providerID": "opencode-go",
                    "time": ["created": start, "completed": end],
                ]))
        }
        try fixture.addModernSession(
            id: "ses_migrated", cost: 0.030, input: 2_000, output: 300, created: t0,
            updated: t0 + 5_000)
        try fixture.addModernMessage(
            sessionID: "ses_migrated", id: "u1", type: "user", at: t0,
            data: fixture.encode(userData("migrated prompt", at: t0)))
        try fixture.addModernMessage(
            sessionID: "ses_migrated", id: "a1", type: "assistant", at: t0 + 1_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4-pro", cost: 0.010,
                    tokens: tokens(input: 1_000, output: 100), created: t0 + 1_000,
                    completed: t0 + 2_000)))

        let legacyCopy = try #require(fixture.spend.report(sessionID: "ses_migrated"))
        #expect(abs(legacyCopy.costUSD - 0.030) < 1e-9)
        #expect(legacyCopy.turns.count == 1)
        #expect(legacyCopy.turns[0].calls == 2)
        #expect(legacyCopy.turns[0].seconds == 5)

        try fixture.execute(
            """
            UPDATE session_v2 SET cost = 0.035, tokens_input = 2500, tokens_output = 350,
                time_updated = \(t0 + 7_000) WHERE id = 'ses_migrated';
            """)
        try fixture.addModernMessage(
            sessionID: "ses_migrated", id: "u2", type: "user", at: t0 + 6_000, seq: 2,
            data: fixture.encode(userData("newer work", at: t0 + 6_000)))
        try fixture.addModernMessage(
            sessionID: "ses_migrated", id: "a3", type: "assistant", at: t0 + 6_500, seq: 3,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4-pro", cost: 0.005,
                    tokens: tokens(input: 500, output: 50), created: t0 + 6_500,
                    completed: t0 + 7_000)))
        fixture.close()

        let modernCopy = try #require(fixture.spend.report(sessionID: "ses_migrated"))
        #expect(abs(modernCopy.costUSD - 0.035) < 1e-9)
        #expect(modernCopy.turns.count == 2)
        #expect(modernCopy.turns[0].prompt == "migrated prompt")
        #expect(abs(modernCopy.turns[0].costUSD - 0.030) < 1e-9)
        #expect(modernCopy.turns[1].prompt == "newer work")
        #expect(abs(modernCopy.turns[1].costUSD - 0.005) < 1e-9)
    }

    @Test("A session rolled back to a message does not charge what was set aside")
    func revertExcludesLaterMessages() throws {
        let fixture = try LedgerFixture()
        try fixture.createModernSchema()
        let t0 = 1_800_200_000_000
        try fixture.addModernSession(
            id: "ses_revert", cost: 0.030, input: 3_000, output: 300, created: t0,
            revert: fixture.encode(["messageID": "u2"]))
        try fixture.addModernMessage(
            sessionID: "ses_revert", id: "u1", type: "user", at: t0,
            data: fixture.encode(userData("kept", at: t0)))
        try fixture.addModernMessage(
            sessionID: "ses_revert", id: "a1", type: "assistant", at: t0 + 1_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.010,
                    tokens: tokens(input: 1_000, output: 100), created: t0 + 1_000,
                    completed: t0 + 2_000)))
        try fixture.addModernMessage(
            sessionID: "ses_revert", id: "u2", type: "user", at: t0 + 5_000, seq: 2,
            data: fixture.encode(userData("set aside", at: t0 + 5_000)))
        try fixture.addModernMessage(
            sessionID: "ses_revert", id: "a2", type: "assistant", at: t0 + 6_000, seq: 3,
            data: fixture.encode(
                assistantData(
                    provider: "opencode-go", modelID: "deepseek-v4.1-flash", cost: 0.020,
                    tokens: tokens(input: 2_000, output: 200), created: t0 + 6_000,
                    completed: t0 + 7_000)))
        fixture.close()

        let report = try #require(fixture.spend.report(sessionID: "ses_revert"))
        #expect(abs(report.costUSD - 0.010) < 1e-9)
        #expect(report.tokens.input == 1_000)
        #expect(report.turns.count == 1)
        #expect(report.turns[0].prompt == "kept")
    }

    @Test("A free conversation has no price to show")
    func freeConversationIsSilent() throws {
        let fixture = try LedgerFixture()
        try fixture.createModernSchema()
        let t0 = 1_800_300_000_000
        try fixture.addModernSession(
            id: "ses_free", cost: 0, input: 1_000, output: 50, provider: "opencode",
            modelID: "deepseek-v4-flash-free", created: t0)
        try fixture.addModernMessage(
            sessionID: "ses_free", id: "u1", type: "user", at: t0,
            data: fixture.encode(userData("hello", at: t0)))
        try fixture.addModernMessage(
            sessionID: "ses_free", id: "a1", type: "assistant", at: t0 + 1_000,
            data: fixture.encode(
                assistantData(
                    provider: "opencode", modelID: "deepseek-v4-flash-free", cost: 0,
                    tokens: tokens(input: 1_000, output: 50), created: t0 + 1_000)))
        fixture.close()

        #expect(fixture.spend.report(sessionID: "ses_free") == nil)
    }

    @Test("A missing database or conversation answers nothing and never creates a file")
    func missingLedgerIsSilent() {
        let path = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("opencode-missing-\(UUID().uuidString).db").path
        #expect(OpencodeSpend(databasePath: path).report(sessionID: "ses_1") == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("The ledger lives under opencode's data directory")
    func databasePath() {
        #expect(
            OpencodeSpend.databasePath(home: "/Users/me", environment: [:])
                == "/Users/me/.local/share/opencode/opencode.db")
        #expect(
            OpencodeSpend.databasePath(
                home: "/Users/me", environment: ["XDG_DATA_HOME": "/data"])
                == "/data/opencode/opencode.db")
    }
}
