import AgentCore
import Foundation
import Testing

@testable import tailscode_server

@Suite("A push about finished work says what came of it")
struct FinishedWorkPushTests {
    private typealias Message = tailscode_server.Message
    private typealias Part = tailscode_server.Part
    private typealias ToolCall = tailscode_server.ToolCall

    private actor Outbox: DevicePushTransport {
        nonisolated let bundleTopic = "app"
        private(set) var sent: [String: [String: Any]] = [:]

        func send(
            body: Data, token: String, environment: String, topic: String, pushType: String, priority: String,
            collapseID: String?
        ) async -> (status: Int, reason: String?) {
            sent[token] = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return (200, nil)
        }

        func words(_ token: String) -> (gist: String?, text: String?, alert: String?)? {
            guard let payload = sent[token] else { return nil }
            let notice = payload["notice"] as? [String: Any]
            let alert = (payload["aps"] as? [String: Any])?["alert"] as? [String: Any]
            return (notice?["gist"] as? String, notice?["text"] as? String, alert?["body"] as? String)
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let writer = NoticeWriter(address: "http://arch:8081", model: "big")

    private func message(_ role: Role, _ parts: [Part], at seconds: TimeInterval) -> Message {
        Message(id: UUID().uuidString, role: role, parts: parts, createdAt: start.addingTimeInterval(seconds))
    }

    private var stretch: [Message] {
        let call = ToolCall(
            id: "1", name: "Bash", input: #"{"command":"swift test","description":"Run the tests"}"#, status: .completed)
        let edit = ToolCall(id: "2", name: "Edit", input: #"{"file_path":"/a/b/Page.swift"}"#, status: .completed)
        return [
            message(.user, [.text("an older ask")], at: -900),
            message(.assistant, [.text("an older answer")], at: -800),
            message(.user, [.text("the page jumps")], at: 0),
            message(.assistant, [.text("The strip grows with its words."), .tool(call), .tool(edit)], at: 5),
            message(.assistant, [.text("Installed, pid 42.")], at: 60),
        ]
    }

    private func pusher(_ outbox: Outbox, says gist: String?) -> DevicePusher {
        DevicePusher(
            client: outbox, devicesURL: nil,
            teller: FinishedWorkTeller { request in
                guard let gist else { throw URLError(.cannotConnectToHost) }
                let isAsk = request.httpMethod == "POST"
                guard isAsk || request.url?.path == "/v1/models" else { return (Data(), 404) }
                let object: [String: Any] =
                    isAsk ? ["choices": [["message": ["content": gist]]]] : ["data": [["id": "big"]]]
                return (try JSONSerialization.data(withJSONObject: object), 200)
            })
    }

    private func push(_ pusher: DevicePusher, settled: CardDetail = .finished) async {
        let notice = NoticePush.additions(
            sessionID: "S", messages: stretch, settled: settled, duration: 60, toolCount: 2, prompt: nil, server: "arch")
        await pusher.pushTurnEnd(
            sessionID: "S", title: "Now line", toolCount: 2, failed: false, duration: 60, notice: notice,
            occasion: settled == .question ? .turnClosed : .workSettled,
            work: FinishedWork(title: "Now line", messages: stretch, since: start))
    }

    @Test func theWholeStretchIsReadAndNothingBeforeIt() {
        let work = FinishedWork(title: "Now line", messages: stretch, since: start)
        #expect(work.prompts == ["the page jumps"])
        #expect(work.notes == ["The strip grows with its words."])
        #expect(work.steps == ["Run the tests", "Changed Page.swift"])
        #expect(work.answer == "Installed, pid 42.")
    }

    @Test func aDeviceWithAModelHearsTheSummaryAndOneWithoutTheAnswer() async {
        let outbox = Outbox()
        let pusher = pusher(outbox, says: "The page holds still.")
        await pusher.register(token: "a", environment: "production", writer: writer)
        await pusher.register(token: "b", environment: "production")
        await push(pusher)
        let told = await outbox.words("a")
        #expect(told?.gist == "The page holds still." && told?.alert == "The page holds still.")
        #expect(told?.text == "Installed, pid 42.")
        let plain = await outbox.words("b")
        #expect(plain?.text == "Installed, pid 42." && plain?.gist == nil && plain?.alert != nil)
    }

    @Test func aModelThatIsAwayLeavesTheAnswer() async {
        let outbox = Outbox()
        let pusher = pusher(outbox, says: nil)
        await pusher.register(token: "a", environment: "production", writer: writer)
        await push(pusher)
        let words = await outbox.words("a")
        #expect(words?.text == "Installed, pid 42." && words?.gist == nil)
    }

    @Test func aQuestionIsNeverSummedUp() async {
        let outbox = Outbox()
        let pusher = pusher(outbox, says: "The page holds still.")
        await pusher.register(token: "a", environment: "production", writer: writer)
        await push(pusher, settled: .question)
        let words = await outbox.words("a")
        #expect(words != nil && words?.gist == nil)
    }

    @Test func workThatWentOnWhileItWasSummedUpIsNotAnnounced() async {
        let outbox = Outbox()
        let pusher = pusher(outbox, says: "The page holds still.")
        await pusher.setNewsCheck { _, _, _ in false }
        await pusher.register(token: "a", environment: "production", writer: writer)
        await push(pusher)
        #expect(await outbox.words("a") == nil)
    }

    @Test func onlyAModelThisServerCanReachIsKept() {
        func kept(_ address: String) -> Bool {
            DevicePusher.reachable(NoticeWriter(address: address, model: "big")) != nil
        }
        #expect(kept("http://arch:8081") && kept("http://100.90.1.2:11434") && kept("https://a.b.ts.net"))
        #expect(!kept("http://127.0.0.1:8081") && !kept("http://localhost:8081") && !kept("https://api.openai.com"))
    }

    /// `FINISHED_WORK_LIVE=http://arch:8081|model` and `FINISHED_WORK_SESSION=<sessions file>` have a real
    /// model sum up real chats, to read what it writes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FINISHED_WORK_LIVE"] != nil))
    func aRealModelSumsUpRealWork() async throws {
        let environment = ProcessInfo.processInfo.environment
        let door = try #require(environment["FINISHED_WORK_LIVE"]).split(separator: "|").map(String.init)
        let file = try #require(environment["FINISHED_WORK_SESSION"])
        let cases = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        for entry in cases {
            let work = FinishedWork(
                title: entry[0], prompts: [entry[1]], notes: entry[2].components(separatedBy: "\u{1}").filter { !$0.isEmpty },
                steps: entry[3].components(separatedBy: "\u{1}").filter { !$0.isEmpty }, answer: entry[4])
            let began = Date()
            let gist = await FinishedWorkTeller().summary(of: work, by: NoticeWriter(address: door[0], model: door[1]))
            print("LIVE \(String(format: "%.1f", Date().timeIntervalSince(began)))s | was: \(entry[4].prefix(130)) | now: \(gist ?? "nil")")
            #expect(gist != nil || !work.isWorthTelling)
        }
    }
}
