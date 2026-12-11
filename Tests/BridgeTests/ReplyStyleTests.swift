import Foundation
import Testing

@testable import tailscode_server

@Suite("How long the person wants replies")
struct ReplyStyleTests {
    private let style = "Reply length chosen in Tailscode: telegram. Answer in at most two sentences."

    @Test("a style rides after the words and comes off whatever reads the prompt back")
    func roundTrip() {
        let sent = ReplyStyle.attach("why does the build fail?", style)
        #expect(sent.hasPrefix("why does the build fail?\n\n<reply-style>\n"))
        #expect(sent.hasSuffix("</reply-style>"))
        #expect(ReplyStyle.strip(sent) == "why does the build fail?")
        #expect(TranscriptParser.typedText(sent) == "why does the build fail?")
        #expect(TranscriptFold.userParts(sent) == [.text("why does the build fail?")])
    }

    @Test("a command is handed over as typed, and words that only mention the tag are left alone")
    func untouched() {
        #expect(ReplyStyle.attach("/compact", style) == "/compact")
        let quoted = "what does <reply-style> do? see </reply-style> in the docs"
        #expect(ReplyStyle.strip(quoted) == quoted)
        #expect(ReplyStyle.attach("hi", nil) == "hi")
    }

    @Test("a send that says nothing keeps the conversation's style and an empty one clears it")
    func stored() {
        #expect(ReplyStyle.stored(nil) == .none)
        #expect(ReplyStyle.stored("  ") == .some(nil))
        #expect(ReplyStyle.stored(style) == .some(style))
        #expect(ReplyStyle.stored(String(repeating: "a", count: 5_000))??.count == ReplyStyle.limit)
    }

    @Test("an attachment line and the style both come off a prompt read back")
    func withAttachment() {
        let prompt = "look\n\nAttached image (use the Read tool to view it): /tmp/attachments/s/a.png"
        let parts = TranscriptFold.userParts(ReplyStyle.attach(prompt, style))
        #expect(parts.count == 2)
        #expect(parts.last == .text("look"))
    }
}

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
