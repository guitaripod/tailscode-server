import Foundation
import Testing

@testable import tailscode_server

@Suite("Why an opencode run failed")
struct OpencodeRunErrorTests {
    private let now = Date(timeIntervalSince1970: 1_798_689_693)

    private func api(_ records: [[String: Any]]) throws -> OpencodeAPI {
        let body = try JSONSerialization.data(withJSONObject: ["data": records])
        return OpencodeAPI { _, _, _ in OpencodeAPI.Answer(succeeded: true, body: body) }
    }

    private func error(_ message: String, _ reply: [String: Any]) throws -> OpencodeRunError {
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["error": reply]), as: UTF8.self)
        let object: [String: Any] = ["message": message, "response": ["body": body]]
        return try JSONDecoder().decode(
            OpencodeRunError.self, from: try JSONSerialization.data(withJSONObject: object))
    }

    @Test("A full shared pool behind OpenRouter is said in the router's own words, and limits that model alone")
    func sharedPool() async throws {
        let raw = "z-ai/glm-5.3:free is temporarily rate-limited upstream. Please retry shortly."
        let words = try #require(
            try error("Provider returned error", ["message": "Provider returned error", "metadata": ["raw": raw]])
                .words(now: now))
        #expect(words == raw)
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "openrouter/z-ai/glm-5.3:free", failure: words,
            stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "openrouter/z-ai/glm-5.3:free")?.kind == .limit)
        #expect(await refusals.refusal(agent: "opencode", model: "openrouter/other/model") == nil)
    }

    @Test("A provider's reply written into a string is opened for its sentence")
    func nestedReply() throws {
        let raw = #"{"error":{"message":"arguments must be a valid JSON object string"}}"#
        let failure = try error("Provider returned error", ["metadata": ["raw": raw]])
        #expect(failure.words(now: now) == "arguments must be a valid JSON object string")
    }

    @Test("The day's free requests being spent says when they come back")
    func dailyFree() throws {
        let reset = String(Int(now.addingTimeInterval(4 * 3600 + 60).timeIntervalSince1970 * 1000))
        let failure = try error(
            "Rate limit exceeded: free-models-per-day. ", ["metadata": ["headers": ["X-RateLimit-Reset": reset]]])
        let words = try #require(failure.words(now: now))
        #expect(words == "Rate limit exceeded: free-models-per-day. Resets in 4 hours.")
        let refusal = try #require(
            ModelRefusal.read(words, model: "openrouter/a/b:free", agent: "opencode", now: now))
        #expect(refusal.kind == .free)
        #expect(refusal.resetsAt == now.addingTimeInterval(4 * 3600))
    }

    @Test("A sentence that says something is kept, and an error with no words says nothing")
    func plain() throws {
        #expect(try error("Insufficient Balance", [:]).words(now: now) == "Insufficient Balance")
        #expect(try JSONDecoder().decode(OpencodeRunError.self, from: Data("{}".utf8)).words(now: now) == nil)
    }

    @Test("Only the newest run's failure is read, and only when it ended in this turn")
    func newestRun() async throws {
        let ended = ["created": now.timeIntervalSince1970 * 1000]
        let failed = try api([
            ["id": "m1", "type": "idle", "outcome": "failed", "time": ended, "error": ["message": "Insufficient Balance"]]
        ])
        #expect(await failed.failure(in: "s", since: now.addingTimeInterval(-5)) == "Insufficient Balance")
        #expect(await failed.failure(in: "s", since: now.addingTimeInterval(5)) == nil)
        let succeeded = try api([["id": "m2", "type": "idle", "outcome": "succeeded", "time": ended]])
        #expect(await succeeded.failure(in: "s", since: now.addingTimeInterval(-5)) == nil)
        let going = try api([["id": "m3", "type": "user", "time": ended]])
        #expect(await going.failure(in: "s", since: now.addingTimeInterval(-5)) == nil)
    }
}
