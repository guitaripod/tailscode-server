import Foundation
import Testing

@testable import tailscode_server

@Suite("What a running workflow's agents are doing")
struct AcpDelegateProgressTests {
    private static var workflowCall: [String: Any] { [
        "sessionUpdate": "tool_call", "toolCallId": "call_wf", "name": "workflow", "title": "workflow",
        "kind": "other", "status": "in_progress", "rawInput": ["script": "phase(\"Core\")"],
    ] }

    private static func child(_ id: String, _ title: String) -> [String: Any] {
        ["opencode/child-session": ["id": id, "parentID": "ses_root", "depth": 1, "title": title]]
    }

    private static func step(
        _ id: String, child: [String: Any], kind: String, input: [String: Any], update: Bool = false
    ) -> [String: Any] {
        [
            "sessionId": "ses_root",
            "update": [
                "sessionUpdate": update ? "tool_call_update" : "tool_call", "toolCallId": id,
                "kind": kind, "status": "in_progress", "rawInput": input, "_meta": child,
            ] as [String: Any],
        ]
    }

    private func fold(_ updates: [[String: Any]]) -> (outputs: [String?], last: ToolCall?) {
        var translator = AcpTranslator()
        var assembler = Assembler(messageID: "X")
        var seen: [String?] = []
        var last: ToolCall?
        for params in updates {
            for case .object(let object) in translator.translate(params) {
                assembler.ingest(object) { event in
                    guard case .toolUpserted(_, let call) = event, call.id == "call_wf" else { return }
                    if seen.last != call.output { seen.append(call.output) }
                    last = call
                }
            }
        }
        return (seen, last)
    }

    @Test("Each agent's newest step is a line of the running call's output, the agent that moved last on the last line, and no step is the agent's answer")
    func agentsSayWhatTheyDo() {
        let chat = Self.child("ses_chat", "inline: live-chat-core")
        let play = Self.child("ses_play", "inline: live-playback-core")
        let (outputs, last) = fold([
            ["sessionId": "ses_root", "update": Self.workflowCall],
            Self.step("p1", child: play, kind: "read", input: ["path": "/r/WebFormat.swift"]),
            Self.step("c1", child: chat, kind: "execute", input: ["command": "swift build\n--quiet"]),
            Self.step("c1", child: chat, kind: "execute", input: ["command": "swift build\n--quiet"], update: true),
            Self.step("p2", child: play, kind: "edit", input: ["path": "/r/WebVideo.swift", "oldString": "a", "newString": "b"]),
        ])
        #expect(
            outputs == [
                nil,
                "live-playback-core: Read /r/WebFormat.swift",
                "live-playback-core: Read /r/WebFormat.swift\nlive-chat-core: $ swift build --quiet",
                "live-chat-core: $ swift build --quiet\nlive-playback-core: Edit /r/WebVideo.swift",
            ],
            "a step said again unchanged says nothing new")
        #expect(last?.status == .running && last?.name == "workflow")
    }

    @Test("The call's own result replaces its progress, and progress that arrives after it changes nothing")
    func resultReplacesProgress() {
        let chat = Self.child("ses_chat", "inline: live-chat-core")
        let done: [String: Any] = [
            "sessionId": "ses_root",
            "update": [
                "sessionUpdate": "tool_call_update", "toolCallId": "call_wf", "status": "completed",
                "content": [["type": "content", "content": ["type": "text", "text": "both agents finished"]]],
            ] as [String: Any],
        ]
        var translator = AcpTranslator()
        var assembler = Assembler(messageID: "X")
        var calls: [ToolCall] = []
        for params in [
            ["sessionId": "ses_root", "update": Self.workflowCall],
            Self.step("c1", child: chat, kind: "read", input: ["path": "/r/a.swift"]),
            done,
            Self.step("c2", child: chat, kind: "read", input: ["path": "/r/b.swift"]),
        ] {
            for case .object(let object) in translator.translate(params) {
                assembler.ingest(object) { event in
                    if case .toolUpserted(_, let call) = event, call.id == "call_wf" { calls.append(call) }
                }
            }
        }
        #expect(
            calls.map(\.output) == [nil, "live-chat-core: Read /r/a.swift", "both agents finished"],
            "a step taken after the result is not said")
        #expect(calls.last?.status == .completed)
        let settled = assembler.finalMessages().flatMap(\.parts).compactMap { part -> ToolCall? in
            if case .tool(let call) = part, call.id == "call_wf" { return call }
            return nil
        }
        #expect(settled.first?.output == "both agents finished")
    }

    @Test("With several calls handing out work, an agent is placed by the workflow its session is titled with, else the task it is described by")
    func placesAnAgentAmongSeveralCalls() {
        let open: [(id: String, name: String, input: [String: Any])] = [
            ("w1", "workflow", ["name": "recon"]),
            ("t1", "Agent", ["description": "Explore the repo"]),
            ("b1", "Bash", ["command": "ls"]),
            ("w2", "workflow", ["script": "x"]),
        ]
        #expect(AcpDelegateProgress.owner(of: "recon: fonts", among: open) == "w1")
        #expect(AcpDelegateProgress.owner(of: "inline: core", among: open) == "w2")
        #expect(AcpDelegateProgress.owner(of: "Explore the repo (@explore subagent)", among: open) == "t1")
        #expect(AcpDelegateProgress.owner(of: "something else", among: open) == "w2")
        #expect(AcpDelegateProgress.owner(of: "anything", among: [("b1", "Bash", [:])]) == nil)
        #expect(AcpDelegateProgress.label(of: "Explore the repo (@explore subagent)") == "Explore the repo")
    }
}
