import Foundation
import Testing

@testable import tailscode_server

@Suite("A conversation's reply style, end to end", .serialized)
struct ReplyStyleTurnTests {
    private func said(_ session: Session) -> String {
        let answer = session.messages.last { $0.role == .assistant }
        return (answer?.parts ?? []).compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined()
    }

    private func typed(_ session: Session) -> String {
        let prompt = session.messages.last { $0.role == .user }
        return (prompt?.parts ?? []).compactMap { part -> String? in
            if case .text(let value) = part { return value }
            return nil
        }.joined()
    }

    @Test("the agent reads the style with every message until a send clears it, and nobody else sees it")
    func kept() async throws {
        let machine = try await ScriptedAgentMachine()
        let id = await machine.begin()
        await machine.say("WHICH STYLE", in: id, replyStyle: "One line.")
        try await machine.settled(id)
        var session = try await machine.session(id)
        #expect(said(session) == "style=One line.")
        #expect(typed(session) == "WHICH STYLE")
        #expect(session.replyStyle == "One line.")

        await machine.say("WHICH STYLE", in: id)
        try await machine.settled(id)
        #expect(said(try await machine.session(id)) == "style=One line.")

        await machine.say("WHICH STYLE", in: id, replyStyle: "")
        try await machine.settled(id)
        session = try await machine.session(id)
        #expect(said(session) == "style=none")
        #expect(session.replyStyle == nil)
        await machine.cleanUp()
    }
}
