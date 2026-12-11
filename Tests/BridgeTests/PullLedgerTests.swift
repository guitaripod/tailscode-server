import Foundation
import Testing

@testable import tailscode_server

@Suite("A pull request is the conversation's that ran gh pr create and was answered with it")
struct PullLedgerTests {
    private static func line(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    private static func call(_ id: String, _ command: String) -> String {
        line([
            "type": "assistant", "timestamp": "2026-12-01T10:00:00.000Z",
            "message": ["content": [["type": "tool_use", "id": id, "name": "Bash", "input": ["command": command]]]],
        ])
    }

    private static func result(_ id: String, _ output: String, error: Bool = false) -> String {
        line([
            "type": "user", "timestamp": "2026-12-01T10:00:05.000Z",
            "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": output, "is_error": error]]],
        ])
    }

    private static func transcripts(_ lines: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let session = "5a9d965e-9b6d-4cbd-b750-d3859c9e53c6"
        try (lines.joined(separator: "\n") + "\n").write(
            to: project.appendingPathComponent("\(session).jsonl"), atomically: true, encoding: .utf8)
        return root
    }

    @Test("gh pr create typed as a command, never as words inside one")
    func command() {
        #expect(PullScan.creates("gh pr create --fill"))
        #expect(PullScan.creates("cd ~/Dev/oss/frames-cli && gh pr create -R viticci/frames-cli --head guitaripod:x"))
        #expect(!PullScan.creates("rg -l -F 'gh pr create' ~/.claude/projects"))
        #expect(!PullScan.creates("gh pr view 12"))
        #expect(!PullScan.creates("echo \"gh pr create\""))
        #expect(!PullScan.creates("echo gh pr create"))
        #expect(PullScan.creates("git push -u origin x; gh pr create --fill"))
    }

    @Test("the address gh printed last, and its repository and number")
    func address() {
        let output = "https://github.com/viticci/frames-cli/pull/21\nhint: use gh event listen"
        #expect(PullScan.address(in: output) == "https://github.com/viticci/frames-cli/pull/21")
        #expect(PullScan.address(in: "a pull request for branch x already exists:\nhttps://github.com/a/b.c/pull/7") == "https://github.com/a/b.c/pull/7")
        #expect(PullScan.address(in: "https://github.com/a/b/issues/3") == nil)
        #expect(PullScan.parts(of: "https://github.com/a/b.c/pull/7")! == ("a/b.c", 7))
    }

    @Test("a call answered with an address opens it; a failed or unanswered one opens nothing")
    func pass() throws {
        let root = try Self.transcripts([
            Self.call("t1", "gh pr create -R a/b --fill"),
            Self.result("t1", "Exit code 1\npull request create failed: No commits between", error: true),
            Self.call("t2", "cd /repo && gh pr create --fill"),
            Self.call("t3", "rg 'gh pr create' https://github.com/x/y/pull/1"),
            Self.result("t3", "https://github.com/x/y/pull/1"),
            Self.result("t2", "https://github.com/a/b/pull/21\n"),
            Self.call("t4", "gh pr create --draft"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let pass = PullScan.pass(root: root, files: [:], now: Date())
        #expect(pass.opened.map(\.url) == ["https://github.com/a/b/pull/21"])
        #expect(pass.opened.first?.session == "5a9d965e-9b6d-4cbd-b750-d3859c9e53c6")
        #expect(pass.files.values.first?.open == ["t4"])
        let again = PullScan.pass(root: root, files: pass.files, now: Date())
        #expect(again.opened.isEmpty && !again.changed)
    }

    @Test("a transcript a month quiet when first seen is passed over")
    func reach() throws {
        let root = try Self.transcripts([
            Self.call("t1", "gh pr create"), Self.result("t1", "https://github.com/a/b/pull/2"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let later = Date().addingTimeInterval(PullLedger.reach + 86_400)
        #expect(PullScan.pass(root: root, files: [:], now: later).opened.isEmpty)
    }

    @Test("GitHub's answer in the words a list reads")
    func standing() {
        let json = Data(
            """
            {"number":21,"title":"Rotate","state":"OPEN","isDraft":false,"reviewDecision":"CHANGES_REQUESTED",
             "statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},
                                  {"__typename":"StatusContext","state":"PENDING"}]}
            """.utf8)
        let read = PullScan.standing(url: "https://github.com/a/b/pull/21", json: json)
        #expect(
            read
                == PullRequestSummary(
                    url: "https://github.com/a/b/pull/21", repository: "a/b", number: 21, title: "Rotate",
                    state: "open", draft: nil, checks: "pending", review: "changes"))
        #expect(PullScan.standing(url: "https://github.com/a/b/pull/21", json: Data("{}".utf8)) == nil)
    }

    @Test("a failure outweighs a run, and a run outweighs the passes")
    func checks() {
        let pass: [String: Any] = ["status": "COMPLETED", "conclusion": "SUCCESS"]
        let skip: [String: Any] = ["status": "COMPLETED", "conclusion": "SKIPPED"]
        let run: [String: Any] = ["status": "IN_PROGRESS"]
        let fail: [String: Any] = ["status": "COMPLETED", "conclusion": "FAILURE"]
        #expect(PullScan.checks([]) == nil)
        #expect(PullScan.checks([pass, skip]) == "passing")
        #expect(PullScan.checks([pass, run]) == "pending")
        #expect(PullScan.checks([run, fail]) == "failing")
        #expect(PullScan.checks([["state": "ERROR"]]) == "failing")
    }

    @Test("each transcript lists what GitHub answered for, once, oldest first; a merged one is never asked again")
    func ledger() async throws {
        let root = try Self.transcripts([
            Self.call("t1", "gh pr create"), Self.result("t1", "https://github.com/a/b/pull/2"),
            Self.call("t2", "gh pr create"), Self.result("t2", "https://github.com/a/b/pull/2"),
            Self.call("t3", "gh pr create"), Self.result("t3", "https://github.com/a/c/pull/9"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let asks = Asks()
        let ledger = PullLedger(root: root, stateURL: nil) {
            { url in
                asks.note(url)
                let merged = url.hasSuffix("/2")
                return PullRequestSummary(
                    url: url, repository: "a/b", number: merged ? 2 : 9, title: nil,
                    state: merged ? "merged" : "open")
            }
        }
        let start = Date()
        #expect(await ledger.sweep(now: start))
        let listed = await ledger.byTranscript()
        #expect(listed["5a9d965e-9b6d-4cbd-b750-d3859c9e53c6"]?.map(\.number) == [2, 9])
        #expect(asks.count == 2)
        #expect(!(await ledger.sweep(now: start.addingTimeInterval(60))))
        #expect(asks.count == 2)
        _ = await ledger.sweep(now: start.addingTimeInterval(PullLedger.openEvery + 1))
        #expect(asks.urls.filter { $0.hasSuffix("/2") }.count == 1)
        #expect(asks.urls.filter { $0.hasSuffix("/9") }.count == 2)
    }

    @Test("a machine without gh still reads the transcripts and lists nothing it cannot vouch for")
    func withoutGH() async throws {
        let root = try Self.transcripts([
            Self.call("t1", "gh pr create"), Self.result("t1", "https://github.com/a/b/pull/2"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = PullLedger(root: root, stateURL: nil) { nil }
        #expect(await ledger.sweep())
        #expect(await ledger.byTranscript().isEmpty)
    }
}

private final class Asks: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    func note(_ url: String) { lock.withLock { asked.append(url) } }
    var urls: [String] { lock.withLock { asked } }
    var count: Int { urls.count }
}
