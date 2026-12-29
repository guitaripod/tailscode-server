import CSQLite
import Foundation
import Testing

@testable import tailscode_server

/// Which project a conversation started with no folder is filed under.
@Suite("Where a conversation worked") final class WorkedPlaceTests {
    private let home: String

    init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("place-\(UUID().uuidString)")
        home = made.path
        try make("Dev/shop/.git/HEAD")
        try make("Dev/shop/Package.swift")
        try make("Dev/shop/Sources/a.swift")
        try make("Dev/shop/.build/checkouts/kit/.git/HEAD")
        try make("Dev/many/.git/HEAD")
        try make("Dev/many/apps/mail/project.yml")
        try make("Dev/many/apps/mail/App/main.swift")
        try make("Dev/many/ops/bank/Cargo.toml")
        try make("Dev/loose/package.json")
        try make("Dev/loose/src/web/package.json")
        try make("Dev/many-wt/fix/apps/mail/project.yml")
        try make("Dev/many-wt/fix/.git", "gitdir: \(made.path)/Dev/many/.git/worktrees/fix\n")
        try make("notes/.git/HEAD")
        try make("notes/a.md")
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    private func make(_ path: String, _ text: String = "") throws {
        let url = URL(fileURLWithPath: home + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func name(_ path: String) -> String? { ProjectFinder(home: home).project(of: home + "/" + path)?.name }

    private func project(_ path: String) throws -> Project {
        try #require(ProjectFinder(home: home).project(of: home + "/" + path))
    }

    @Test("a path belongs to its repository, or to the project two folders down one that builds nothing itself")
    func finds() throws {
        #expect(name("Dev/shop/Sources/a.swift") == "shop")
        #expect(name("Dev/shop/Sources/not/there.swift") == "shop")
        #expect(name("Dev/shop/.build/checkouts/kit/x.swift") == "shop")
        #expect(name("Dev/many/apps/mail/App/main.swift") == "mail")
        #expect(name("Dev/many/README.md") == "many")
        #expect(name("Dev/loose/src/web/index.ts") == "loose")
        #expect(name("Dev") == nil)
        #expect(name(".cache/x/y") == nil)
        #expect(ProjectFinder(home: home).project(of: home) == nil)
        #expect(ProjectFinder(home: home).project(of: "/usr/bin/env") == nil)
    }

    @Test("a worktree is the repository it was made from, also once it is gone")
    func worktrees() throws {
        #expect(try project("Dev/many-wt/fix/apps/mail/App") == project("Dev/many/apps/mail"))
        #expect(try project("Dev/many-wt/deleted/ops/bank/src/x.rs") == project("Dev/many/ops/bank"))
        #expect(try project("Dev/many-wt/deleted") == project("Dev/many"))
    }

    @Test("a command names projects by its absolute paths and by where it steps")
    func words() {
        let found = PlaceReading.words(
            in: "cd ~/Dev/shop && rg x '/a/b.c' | sed -n 1p; git -C many log; cat $HOME/z", folder: "/w", home: "/h")
        #expect(found == ["/h/Dev/shop", "/a/b.c", "/w/many", "/h/z"])
    }

    @Test("a change outweighs reads, notes name a chat only alone, and one project speaks for its repository")
    func weighs() throws {
        let (shop, many, mail, notes) = try (
            project("Dev/shop"), project("Dev/many"), project("Dev/many/apps/mail"), project("notes")
        )
        let background: Set = [notes.path]
        var tally = PlaceTally()
        tally.add([notes: 5], backgrounds: background)
        #expect(tally.place(backgrounds: background)?.name == "notes")
        tally.add([shop: 1], backgrounds: background)
        #expect(tally.place(backgrounds: background) == nil)
        tally.add([shop: 5], backgrounds: background)
        #expect(tally.place(backgrounds: background) == WorkedPlace(path: shop.path, name: "shop", others: nil))
        for _ in 0..<3 { tally.add([many: 5], backgrounds: background) }
        #expect(tally.place(backgrounds: background)?.name == "many")
        tally.add([mail: 5], backgrounds: background)
        #expect(tally.place(backgrounds: background)?.name != "many")
    }

    @Test("another project takes the name only once it is clearly ahead, and is counted beside it before")
    func holds() throws {
        let (shop, loose) = try (project("Dev/shop"), project("Dev/loose"))
        var tally = PlaceTally()
        for _ in 0..<4 { tally.add([shop: 5], backgrounds: []) }
        for _ in 0..<5 { tally.add([loose: 5], backgrounds: []) }
        #expect(tally.place(backgrounds: []) == WorkedPlace(path: shop.path, name: "shop", others: 1))
        for _ in 0..<6 { tally.add([loose: 5], backgrounds: []) }
        #expect(tally.place(backgrounds: [])?.name == "loose")
    }

    private func ledger() -> PlaceLedger {
        PlaceLedger(
            sources: .init(
                home: home, standing: [home, home + "/work"], claudeProjects: home + "/claude",
                ompSessions: home + "/omp", opencodeDatabase: home + "/opencode.db"),
            file: URL(fileURLWithPath: home + "/places.json"))
    }

    private func line(_ tool: String, _ input: [String: Any], type: String = "tool_use", key: String = "input") throws
        -> String
    {
        let row: [String: Any] = [
            "cwd": home + "/work",
            "message": ["role": "assistant", "content": [["type": type, "id": "1", "name": tool, key: input]]],
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self) + "\n"
    }

    @Test("transcripts of every agent are read on from where they were, and only those with no folder")
    func reads() throws {
        let id = UUID().uuidString.lowercased()
        let folder = "claude/" + PlaceLedger.folderName(of: home + "/work") + "/"
        let first = try line("Bash", ["command": "ls ~/Dev/shop"])
        try make(folder + id + ".jsonl", first)
        try make(folder + id + "/subagents/agent-1.jsonl", try line("Edit", ["file_path": home + "/Dev/loose/a"]))
        try make("claude/elsewhere/\(UUID().uuidString).jsonl", first)
        try make(
            "omp/-work/2026_new.jsonl",
            #"{"type":"session","id":"new","cwd":"/w","continuationOf":"old","timestamp":"2026-01-01T00:00:00Z"}"# + "\n"
                + line("edit", ["path": home + "/Dev/shop/a"], type: "toolCall", key: "arguments"))
        let ledger = ledger()
        ledger.look()
        #expect(ledger.places()[id]?.name == "loose")
        #expect(ledger.places()["new"]?.name == "shop")
        #expect(ledger.places()["old"]?.name == "shop")
        #expect(ledger.places().count == 3)

        let more = try (0..<4).map { _ in try line("Edit", ["file_path": home + "/Dev/shop/a"]) }.joined()
        try make(folder + id + ".jsonl", first + more)
        let again = self.ledger()
        again.look()
        ledger.look()
        #expect(ledger.places()[id]?.name == "shop")
        #expect(again.places() == ledger.places())
    }

    @Test("opencode's sessions are read from its database")
    func opencode() throws {
        var database: OpaquePointer?
        #expect(sqlite3_open(home + "/opencode.db", &database) == SQLITE_OK)
        let data = #"{"content":[{"type":"tool","name":"shell","state":{"input":{"command":"ls","workdir":"\#(home)/Dev/shop"}}}]}"#
        let made = """
            CREATE TABLE session_v2 (id TEXT, parent_id TEXT, directory TEXT, time_updated INTEGER);
            CREATE TABLE session_message (session_id TEXT, type TEXT, seq INTEGER, data TEXT);
            INSERT INTO session_v2 VALUES ('a', NULL, '\(home)', 1), ('b', NULL, '\(home)/Dev/loose', 1);
            INSERT INTO session_message VALUES ('a', 'assistant', 1, '\(data)'), ('b', 'assistant', 1, '\(data)');
            """
        #expect(sqlite3_exec(database, made, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(database)
        let ledger = ledger()
        ledger.look()
        #expect(ledger.places().mapValues(\.name) == ["a": "shop"])
    }

    @Test("an app's own icon is preferred over any other picture, and never a dark or a watch one")
    func icons() {
        let order = [
            "/Platforms/ios/A.xcassets/AppIcon.appiconset/AppIcon.png",
            "/Platforms/watch/A.xcassets/AppIcon.appiconset/AppIcon.png",
            "/packaging/icons/hicolor/256x256/apps/io.x.png", "/brand/app-icon-1024.png", "/assets/icon-512.png",
        ].map(ProjectIcons.worth)
        #expect(order == order.sorted(by: >))
        #expect(Set(order).count == order.count)
        #expect(ProjectIcons.worth(of: "/A.xcassets/AppIcon.appiconset/AppIcon-Dark.png") == 0)
        #expect(ProjectIcons.worth(of: "/screenshots/home.png") == 0)
        #expect(ProjectIcons.worth(of: "/public/shown/another-app/icon.png") == 0)
    }

    @Test("a row keeps the folder it was given, and one without gets the project it worked in")
    func stamps() {
        let stamp = PlaceStamp(ledger: ledger(), icons: ProjectIcons(home: home, directory: URL(fileURLWithPath: home)))
        func row(_ id: String, _ directory: String?) -> SessionSummary {
            SessionSummary(
                id: id, title: "", directory: directory, model: "", effort: "", createdAt: .now, updatedAt: .now)
        }
        let place = WorkedPlace(path: home + "/Dev/shop", name: "shop")
        let rows = stamp.stamping(
            [row("a", nil), row("b", home + "/Dev/loose"), row("c", home)], places: ["a": place, "b": place, "c": place])
        #expect(rows.map(\.workedIn) == [place, nil, place])
        #expect(rows.map(\.directory) == [nil, home + "/Dev/loose", home])
    }
}
