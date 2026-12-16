import Foundation
import Testing

@testable import tailscode_server

@Suite("opencode background work")
struct OpencodeBackgroundTests {
    private static func data(_ records: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["data": records])
    }

    private static func launch(command: String, shell: String, at: Double) -> [String: Any] {
        [
            "id": "msg_a", "type": "assistant",
            "time": ["created": at],
            "content": [
                [
                    "type": "tool", "id": "call_1", "name": "shell",
                    "state": [
                        "status": "completed",
                        "input": ["command": command, "background": true],
                        "content": [
                            [
                                "type": "text",
                                "text":
                                    "Command moved to the background (shell ID: \(shell)).\nOutput is streaming to: /tmp/\(shell).out",
                            ]
                        ],
                    ],
                ]
            ],
        ]
    }

    private static func notice(shell: String, state: String, at: Double) -> [String: Any] {
        [
            "id": "msg_b", "type": "synthetic",
            "time": ["created": at],
            "metadata": [
                "source": "shell", "shellID": shell, "jobID": shell, "state": state, "exit": 0,
            ],
            "text": "<shell id=\"\(shell)\" state=\"\(state)\">\n(no output)\n</shell>",
        ]
    }

    @Test("A background shell call is a live job named by its command")
    func launchIsLive() throws {
        let jobs = OpencodeBackground.read(
            messagesData: Self.data([
                Self.launch(command: "sleep 25; echo bg-ok > /tmp/out.txt", shell: "sh_1", at: 1_000)
            ]))
        let job = try #require(jobs?.first)
        #expect(jobs?.count == 1)
        #expect(job.id == "sh_1")
        #expect(job.label == "sleep 25; echo bg-ok > /tmp/out.txt")
        #expect(job.isLive)
        #expect(job.startedAt == Date(timeIntervalSince1970: 1))
    }

    @Test("The synthetic shell notice ends the job with its state")
    func noticeEndsJob() throws {
        let jobs = OpencodeBackground.read(
            messagesData: Self.data([
                Self.notice(shell: "sh_1", state: "completed", at: 26_000),
                Self.launch(command: "sleep 25", shell: "sh_1", at: 1_000),
            ]))
        let job = try #require(jobs?.first)
        #expect(jobs?.count == 1)
        #expect(job.outcome == "completed")
        #expect(!job.isLive)
        #expect(job.finishedAt == Date(timeIntervalSince1970: 26))
    }

    @Test("A failed shell keeps its outcome and a malformed body is no answer")
    func failedAndMalformed() throws {
        let jobs = OpencodeBackground.read(
            messagesData: Self.data([
                Self.launch(command: "false", shell: "sh_2", at: 1_000),
                Self.notice(shell: "sh_2", state: "failed", at: 2_000),
            ]))
        #expect(jobs?.first?.outcome == "failed")
        #expect(OpencodeBackground.read(messagesData: Data("not json".utf8)) == nil)
        #expect(OpencodeBackground.read(messagesData: Data("{}".utf8)) == nil)
    }
}
