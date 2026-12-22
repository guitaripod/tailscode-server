import Testing

@testable import tailscode_server

@Suite("Ultracode keyword")
struct UltracodeTests {
    @Test("The word opts a turn in, wherever and however cased")
    func keywordMatches() {
        #expect(SessionStore.invokesUltracode("ultracode: audit this repo"))
        #expect(SessionStore.invokesUltracode("Fix the bug. ULTRACODE."))
        #expect(SessionStore.invokesUltracode("please Ultracode this"))
    }

    @Test("Substrings and plain prompts do not")
    func keywordRejects() {
        #expect(!SessionStore.invokesUltracode("the ultracoder wrote this"))
        #expect(!SessionStore.invokesUltracode("run the multiagent sweep"))
        #expect(!SessionStore.invokesUltracode(""))
    }

    @Test("A turn runs at ultracode by its level or by the word, whichever agent answers it")
    func turnRuns() {
        #expect(SessionStore.runsUltracode(effort: "ultracode", prompt: "count the files"))
        #expect(SessionStore.runsUltracode(effort: "max", prompt: "ultracode: count the files"))
        #expect(SessionStore.runsUltracode(effort: "", prompt: "ultracode: count the files"))
        #expect(!SessionStore.runsUltracode(effort: "max", prompt: "count the files"))
    }

    @Test("A conversation from before bridges kept it reads its last prompt, never the harness's lines")
    func backfilledFromTheLastPrompt() {
        var session = Session(
            id: "s", title: "t", model: "opus", effort: "max", createdAt: .distantPast, updatedAt: .distantPast,
            messages: [
                Message(id: "u", role: .user, parts: [.text("audit it\n\nultracode")], createdAt: .distantPast),
                Message(
                    id: "n", role: .user, parts: [.text("Background work finished")], createdAt: .distantPast,
                    notice: Notice(work: .agent, outcome: .completed, title: "x")),
            ])
        #expect(session.ranUltracode)
        #expect(session.summary.ultracode == true)
        session.ultracode = false
        #expect(session.summary.ultracode == nil)
    }

    @Test("The transcript's xhigh confirms ultracode rather than erasing it")
    func transcriptCannotDemoteUltracode() {
        #expect(SessionStore.reconciledEffort(stored: "ultracode", observed: "xhigh") == "ultracode")
        #expect(SessionStore.reconciledEffort(stored: "ultracode", observed: nil) == "ultracode")
        #expect(SessionStore.reconciledEffort(stored: "ultracode", observed: "") == "ultracode")
    }

    @Test("An effort actually changed elsewhere still wins")
    func terminalPickWins() {
        #expect(SessionStore.reconciledEffort(stored: "ultracode", observed: "high") == "high")
        #expect(SessionStore.reconciledEffort(stored: "ultracode", observed: "max") == "max")
        #expect(SessionStore.reconciledEffort(stored: "medium", observed: "xhigh") == "xhigh")
        #expect(SessionStore.reconciledEffort(stored: "medium", observed: nil) == "medium")
    }
}
