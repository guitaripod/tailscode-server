import AgentCore
import Foundation
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import tailscode_server

@Suite("Composer prediction asks only settled words of a warm model and stays quiet otherwise")
struct ComposerPredictionTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(_ id: String, _ role: Role, _ parts: [Part]) -> Message {
        Message(id: id, role: role, parts: parts, createdAt: epoch)
    }

    @Test("Only settled user and assistant text travels, with tools, reasoning, notices and secrets left behind")
    func settledTextOnly() throws {
        var notice = message("n1", .user, [.text("Background command finished")])
        notice.notice = Notice(work: .command, outcome: .completed, title: "swift test")
        let messages = [
            message("u1", .user, [.text("Run the tests and fix the failure.")]),
            message(
                "a1", .assistant,
                [
                    .reasoning("hidden chain of thought"),
                    .tool(
                        ToolCall(
                            id: "t1", name: "bash", input: "echo secret", output: "tool output",
                            status: .completed)),
                    .text("Fixed it. token=supersecretvalue1234567890"),
                ]),
            notice,
            message("u2", .user, [.text("hmm")]),
            message("a2", .assistant, [.text("What would you like to change?")]),
        ]
        let turns = try #require(ComposerPredictionPrompt.turns(from: messages))
        #expect(turns.count == 2)
        #expect(turns[0].user == "Run the tests and fix the failure.")
        #expect(turns[0].assistant.contains("Fixed it."))
        #expect(!turns[0].assistant.contains("hidden chain of thought"))
        #expect(!turns[0].assistant.contains("tool output"))
        #expect(!turns[0].assistant.contains("supersecretvalue1234567890"))
        #expect(turns[1].user == "hmm")
    }

    @Test("An open or failed last turn, or one with no answer, offers nothing")
    func unsettledTurnsOfferNothing() {
        #expect(
            ComposerPredictionPrompt.turns(from: [
                message("u1", .user, [.text("Run the tests.")])
            ]) == nil)
        #expect(
            ComposerPredictionPrompt.turns(from: [
                message("u1", .user, [.text("Run the tests.")]),
                message("a1", .assistant, [.reasoning("still thinking")]),
            ]) == nil)
        var failed = message("a1", .assistant, [.text("The turn failed.")])
        failed.error = "boom"
        #expect(
            ComposerPredictionPrompt.turns(from: [
                message("u1", .user, [.text("Run the tests.")]),
                failed,
            ]) == nil)
    }

    @Test("The transcript keeps the last six turns inside the context budget")
    func transcriptBudget() throws {
        var messages: [Message] = []
        for index in 0..<10 {
            messages.append(
                message("u\(index)", .user, [.text("Prompt \(index) " + String(repeating: "x", count: 900))]))
            messages.append(
                message("a\(index)", .assistant, [.text("Answer \(index) " + String(repeating: "y", count: 700))]))
        }
        let turns = try #require(ComposerPredictionPrompt.turns(from: messages))
        #expect(turns.count == ComposerPredictionPrompt.maxTurns)
        #expect(turns.first?.user.hasPrefix("Prompt 4 ") == true)
        #expect(turns.last?.user.hasPrefix("Prompt 9 ") == true)
        let transcript = try #require(ComposerPredictionPrompt.transcript(from: turns))
        #expect(transcript.count <= ComposerPredictionPrompt.maxChars)
        #expect(transcript.contains("user: Prompt 9"))
        #expect(transcript.contains("assistant: Answer 9"))
    }

    @Test("The cleaner drops skips, echo, meta lines and overlong replies")
    func cleaner() {
        #expect(ComposerPredictionRules.clean("Run the tests.", assistant: "Done.") == "Run the tests.")
        #expect(ComposerPredictionRules.clean("SKIP") == nil)
        #expect(ComposerPredictionRules.clean("What would you like to change?", assistant: "I can help — what would you like to change?") == nil)
        #expect(ComposerPredictionRules.clean("assistant: Run the tests.") == nil)
        #expect(ComposerPredictionRules.clean(String(repeating: "a", count: 161)) == nil)
        #expect(ComposerPredictionRules.clean("\"Run the tests\"") == "Run the tests")
    }

    @Test("A cold model is never asked, and a warm guess is cached per turn")
    func warmAndCached() async {
        let stub = ModelStub(loaded: false)
        let desk = ComposerPredictionDesk(
            config: .init(baseURL: "http://test.local/v1", model: "unrager-4b-gguf", apiKey: nil, timeout: 2),
            transport: stub.transport)
        #expect(await desk.ask(session: "s1", turn: "t1", transcript: "user: hi", assistant: "hello") == nil)
        #expect(stub.chatCalls() == 0)

        let warm = ModelStub(loaded: true, reply: "Run the tests.")
        let warmDesk = ComposerPredictionDesk(
            config: .init(baseURL: "http://test.local/v1", model: "unrager-4b-gguf", apiKey: nil, timeout: 2),
            transport: warm.transport)
        let first = await warmDesk.ask(session: "s1", turn: "t1", transcript: "user: hi", assistant: "hello")
        let second = await warmDesk.ask(session: "s1", turn: "t1", transcript: "user: hi", assistant: "hello")
        #expect(first == "Run the tests.")
        #expect(second == "Run the tests.")
        #expect(warm.chatCalls() == 1)
    }

    @Test("A skip, echoed answer or failed ask is silence and never an error")
    func silentFailures() async {
        for reply in ["SKIP", "I can help — what would you like to change?"] {
            let stub = ModelStub(loaded: true, reply: reply)
            let desk = ComposerPredictionDesk(
                config: .init(baseURL: "http://test.local/v1", model: "unrager-4b-gguf", apiKey: nil, timeout: 2),
                transport: stub.transport)
            let answer = await desk.ask(
                session: "s1", turn: "t1", transcript: "user: hmm",
                assistant: "I can help — what would you like to change?")
            #expect(answer == nil)
        }
        let broken = ModelStub(loaded: true, reply: "unused", status: 500)
        let desk = ComposerPredictionDesk(
            config: .init(baseURL: "http://test.local/v1", model: "unrager-4b-gguf", apiKey: nil, timeout: 2),
            transport: broken.transport)
        #expect(await desk.ask(session: "s1", turn: "t1", transcript: "user: hi", assistant: "hello") == nil)
    }
}

private final class ModelStub: @unchecked Sendable {
    private let lock = NSLock()
    private var chats = 0
    private let loaded: Bool
    private let reply: String
    private let status: Int

    init(loaded: Bool, reply: String = "Run the tests.", status: Int = 200) {
        self.loaded = loaded
        self.reply = reply
        self.status = status
    }

    func chatCalls() -> Int {
        lock.withLock { chats }
    }

    var transport: ComposerPredictionDesk.Transport {
        { [self] request in
            let url = request.url!
            if url.path.hasSuffix("/models") {
                let rows: [[String: Any]] = [
                    [
                        "id": "unrager-4b-gguf", "owned_by": "llama-swap",
                        "meta": ["llamaswap": ["type": "model"]],
                        "status": ["value": loaded ? "loaded" : "unloaded"],
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: ["data": rows])
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if url.path.hasSuffix("/chat/completions") {
                lock.withLock { chats += 1 }
                let body: [String: Any] = [
                    "choices": [["message": ["role": "assistant", "content": reply]]]
                ]
                let data = try JSONSerialization.data(withJSONObject: body)
                return (
                    data,
                    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
                )
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
    }
}
