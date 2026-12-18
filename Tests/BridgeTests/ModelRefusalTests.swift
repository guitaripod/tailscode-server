import Foundation
import Testing

@testable import tailscode_server

struct ModelRefusalTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func openCodeGoLimitIsBalanceWithItsReset() throws {
        let failure =
            "Internal error: GoUsageLimitError: OpenCode Go usage limit reached (monthly, resets in 14d 3h). To keep going now, turn on Use balance at https://opencode.ai/console/wrk_X/go?use_balance=1 (it bills your balance)"
        let refusal = try #require(ModelRefusal.read(failure, model: "opencode-go/glm-5.3", agent: "opencode", now: now))
        #expect(refusal.kind == .balance)
        #expect(refusal.provider == "opencode-go")
        #expect(refusal.providerName == "OpenCode Go")
        #expect(refusal.resetsAt == now.addingTimeInterval(14 * 86400 + 3 * 3600))
        #expect(refusal.words == "OpenCode Go has no balance or plan left for this model. It takes requests again in 14 days.")
    }

    @Test func deepSeekWithoutAKeyIsKey() throws {
        let failure =
            #"Internal error: turn failed: llm-deepseek: no API key for provider route "deepseek-official"; store DEEPSEEK_API_KEY through the credentials service"#
        let refusal = try #require(ModelRefusal.read(failure, model: "deepseek-v4-flash", agent: "DeepSeek Harness", now: now))
        #expect(refusal.kind == .key)
        #expect(refusal.providerName == "DeepSeek")
        #expect(refusal.resetsAt == nil)
    }

    @Test func deepSeekOutOfBalanceIsBalance() throws {
        let failure = "402 Insufficient Balance (request id: 7f2c)"
        let refusal = try #require(ModelRefusal.read(failure, model: "deepseek/deepseek-v4-pro", agent: "Oh My Pi", now: now))
        #expect(refusal.kind == .balance)
        #expect(refusal.providerName == "DeepSeek")
    }

    @Test func deepSeekHarnessNamesDeepSeekForItsPairedModel() throws {
        let refusal = try #require(
            ModelRefusal.read(
                "Internal error: turn failed: Insufficient Balance (request_id: 4712f75e)",
                model: #"["deepseek-official","deepseek-v4-flash"]"#, agent: "DeepSeek Harness", now: now))
        #expect(refusal.kind == .balance)
        #expect(refusal.provider == "deepseek-official")
        #expect(refusal.providerName == "DeepSeek")
        #expect(refusal.words.hasPrefix("DeepSeek has no balance"))
    }

    @Test func ollamaCloudPaymentIsBalance() throws {
        let refusal = try #require(
            ModelRefusal.read("HTTP 402 from https://ollama.com/api/chat", model: "ollama-cloud/qwen4", agent: "Oh My Pi", now: now))
        #expect(refusal.kind == .balance)
        #expect(refusal.providerName == "Ollama Cloud")
    }

    @Test func providerSignInIsSignIn() throws {
        let words = SessionStore.providerSignedOutWords("opencode", model: "kimi-code/k3")
        let refusal = try #require(ModelRefusal.read(words, model: "kimi-code/k3", agent: "opencode", now: now))
        #expect(refusal.kind == .signIn)
        #expect(refusal.providerName == "Kimi Code")
        #expect(refusal.words == "opencode is not signed in to Kimi Code on this machine. Sign in there, or pick another model.")
    }

    @Test func rateLimitPassesSoon() throws {
        let refusal = try #require(
            ModelRefusal.read("429 Too Many Requests: please try again in 34s", model: "xai/grok-4.7", agent: "opencode", now: now))
        #expect(refusal.kind == .limit)
        #expect(refusal.resetsAt == now.addingTimeInterval(34))
        #expect(refusal.stands(at: now.addingTimeInterval(30)))
        #expect(!refusal.stands(at: now.addingTimeInterval(35)))
    }

    @Test func anOrdinaryFailureIsNoRefusal() {
        #expect(ModelRefusal.read("The run's conversation could not be opened.", model: nil, agent: "opencode", now: now) == nil)
        #expect(ModelRefusal.read("Process exited with code 1", model: "opencode-go/glm-5.3", agent: "opencode", now: now) == nil)
    }

    @Test func resetSpansReadEveryShape() {
        let twoTen = ModelRefusal.resetDelay(in: "resets in 2h 10m")
        #expect(twoTen == 7800)
        #expect(ModelRefusal.resetDelay(in: "please retry after 20 seconds") == 20)
        #expect(ModelRefusal.resetDelay(in: "try again in 1m30s") == 90)
        #expect(ModelRefusal.resetDelay(in: "resets in 3 days and 4 hours") == 273_600)
        #expect(ModelRefusal.resetDelay(in: "no reset said") == nil)
    }

    @Test func theCatalogWearsAStandingRefusalAndAnAnswerClearsIt() async {
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode-go/glm-5.3",
            failure: "OpenCode Go usage limit reached (monthly, resets in 14d 3h).", stopped: false)
        let rows = [
            AgentModelRow(id: "opencode-go/kimi-k3", name: "Kimi K3", provider: "opencode", providerName: "opencode", agent: true),
            AgentModelRow(id: "opencode/flint-v1.1-free", name: "Flint", provider: "opencode", providerName: "opencode", agent: true),
        ]
        let marked = await refusals.annotate(rows)
        #expect(marked[0].refusal?.kind == .balance)
        #expect(marked[1].refusal == nil)
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode-go/kimi-k3", failure: nil, stopped: false)
        #expect(await refusals.annotate(rows)[0].refusal == nil)
    }

    @Test func aStoppedTurnTeachesNothing() async {
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode-go/glm-5.3",
            failure: "OpenCode Go usage limit reached", stopped: true)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode-go/glm-5.3") == nil)
    }

    @Test func aRefusalPastItsResetLapses() async {
        let refusals = ModelRefusals()
        let heard = ModelRefusal(kind: .limit, provider: "xai", providerName: "xAI", resetsAt: now.addingTimeInterval(10), at: now, words: "")
        await refusals.record(heard, agent: "opencode", model: "xai/grok-4.7")
        #expect(await refusals.refusal(agent: "opencode", model: "xai/grok-4.6", now: now) != nil)
        #expect(await refusals.refusal(agent: "opencode", model: "xai/grok-4.6", now: now.addingTimeInterval(11)) == nil)
    }

    @Test func aFreeModelNeitherWearsNorClearsAnEmptyBalance() async {
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode-go/glm-5.3",
            failure: "OpenCode Go usage limit reached (monthly, resets in 14d 3h).", stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode-go/subq-savant-1.4-free") == nil)
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode-go/subq-savant-1.4-free", failure: nil,
            stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode-go/kimi-k3")?.kind == .balance)
    }

    @Test func aSpentFreeAllowanceIsFreeNotBalance() throws {
        let failure =
            "Internal error: Free usage limit reached. This workspace has OpenCode Go, turn on Use balance to keep going."
        let refusal = try #require(ModelRefusal.read(failure, model: "opencode/flint-v1.1-free", agent: "opencode", now: now))
        #expect(refusal.kind == .free)
        #expect(refusal.provider == "opencode")
    }

    @Test func aSpentFreeAllowanceMarksOnlyFreeModels() async {
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode/flint-v1.1-free",
            failure: "Internal error: Free usage limit reached.", stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/nova-free")?.kind == .free)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/claude-sonnet-5-5") == nil)
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode/claude-sonnet-5-5", failure: nil, stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/nova-free")?.kind == .free)
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode/nova-free", failure: nil, stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/flint-v1.1-free") == nil)
    }

    @Test func aFreeAllowanceAndABalanceStandSideBySide() async {
        let refusals = ModelRefusals()
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode/claude-sonnet-5-5",
            failure: "402 Insufficient Balance", stopped: false)
        await refusals.turnEnded(
            agent: "opencode", agentName: "opencode", model: "opencode/flint-v1.1-free",
            failure: "Free usage limit reached.", stopped: false)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/claude-sonnet-5-5")?.kind == .balance)
        #expect(await refusals.refusal(agent: "opencode", model: "opencode/nova-free")?.kind == .free)
    }
}
