import Foundation
import Testing

@testable import tailscode_server

/// Oh My Pi delivers the end of a background job against the call that started it, in whatever turn
/// the job finishes — which is often not the turn that made the call. Delivered to a fresh turn's
/// translator, that ending used to open a call of its own, errored, because the translator holds
/// only the turn it is building: a killed watcher then read as a failure the agent hit, and the
/// client's live card said so out loud on a turn that was working fine.
@Suite("What an ending for a call this turn never saw is")
struct StaleCallEndingTests {
    private static func update(_ id: String, _ status: String, text: String) -> [String: Any] {
        [
            "sessionId": "ses_root",
            "update": [
                "sessionUpdate": "tool_call_update", "toolCallId": id, "status": status,
                "content": [["type": "content", "content": ["type": "text", "text": text]]],
            ] as [String: Any],
        ]
    }

    private static func announcedToolUse(_ outputs: [AcpTranslator.Output], _ id: String) -> Bool {
        outputs.contains { output in
            guard case .object(let object) = output,
                let event = object["event"] as? [String: Any],
                event["type"] as? String == "content_block_start",
                let block = event["content_block"] as? [String: Any],
                block["type"] as? String == "tool_use", block["id"] as? String == id
            else { return false }
            return true
        }
    }

    @Test("A killed job's follow-up opens no call of its own in the turn that receives it")
    func killedJobFollowUp() {
        var translator = AcpTranslator()
        var assembler = Assembler(messageID: "X")
        var announced = false
        var calls: [ToolCall] = []
        for params in [Self.update("call_old", "failed", text: "[Command cancelled]")] {
            let outputs = translator.translate(params)
            announced = Self.announcedToolUse(outputs, "call_old") || announced
            for case .object(let object) in outputs {
                assembler.ingest(object) { event in
                    if case .toolUpserted(_, let call) = event { calls.append(call) }
                }
            }
        }
        #expect(!announced, "the follow-up does not announce a call")
        #expect(calls.isEmpty, "and the turn holds no errored call of its own")
    }

    @Test("An update that opens a call this turn has not seen still announces it")
    func unknownOpeningStillAnnounces() {
        var translator = AcpTranslator()
        let params: [[String: Any]] = [
            [
                "sessionId": "ses_root",
                "update": [
                    "sessionUpdate": "tool_call_update", "toolCallId": "call_new",
                    "status": "in_progress", "kind": "execute", "rawInput": ["command": "ls"],
                ] as [String: Any],
            ],
        ]
        let outputs = params.flatMap { translator.translate($0) }
        #expect(Self.announcedToolUse(outputs, "call_new"), "an opening update is still a call")
    }
}