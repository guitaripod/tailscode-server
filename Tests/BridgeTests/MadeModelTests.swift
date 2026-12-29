import Foundation
import Testing
import TranscriptKit

@testable import tailscode_server

/// A model is made by a script that knows its own folder, so the live turn has to know where the
/// agent stands: Claude Code says it once, the other agents never do.
@Suite("A 3D model made in a turn under way")
struct MadeModelTests {
    private func withFolder(_ body: (String) throws -> Void) throws {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("made-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path + "/car", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try body((path as NSString).standardizingPath)
    }

    /// Runs one command the way Claude Code reports it, making `file` while it runs.
    private func run(
        _ id: String, _ command: String, printed: String, making file: String? = nil, in assembler: inout Assembler
    ) throws -> [String]? {
        let input = String(decoding: try JSONSerialization.data(withJSONObject: ["command": command]), as: UTF8.self)
        func event(_ event: [String: Any]) { assembler.ingest(["type": "stream_event", "event": event], emit: { _ in }) }
        event([
            "type": "content_block_start", "index": 0,
            "content_block": ["type": "tool_use", "id": id, "name": "Bash"],
        ])
        event([
            "type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": input],
        ])
        event(["type": "content_block_stop", "index": 0])
        if let file { try Data("BLENDER".utf8).write(to: URL(fileURLWithPath: file)) }
        var made: [String]?
        assembler.ingest(
            [
                "type": "user",
                "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": printed]]],
            ]
        ) { event in
            if case .toolUpserted(_, let call) = event, call.id == id { made = call.made?.map(\.path) }
        }
        return made
    }

    @Test("Claude's shell moved in one call and Blender ran in the next")
    func shellMoved() throws {
        try withFolder { dir in
            var assembler = Assembler(messageID: "X")
            assembler.ingest(["type": "system", "subtype": "init", "cwd": dir], emit: { _ in })
            let moved = try run("a", "cd car && ls", printed: "", in: &assembler)
            let made = try run(
                "b", "blender -b -P car.py | tail -3", printed: "Saved \"car.blend\"", making: "\(dir)/car/car.blend",
                in: &assembler)
            #expect(moved == nil)
            #expect(made == ["\(dir)/car/car.blend"])
        }
    }

    @Test("a shell put back in the conversation's folder is followed back")
    func shellPutBack() throws {
        try withFolder { dir in
            var assembler = Assembler(messageID: "X", workdir: dir)
            _ = try run("a", "cd car", printed: "Shell cwd was reset to \(dir)", in: &assembler)
            let made = try run(
                "b", "blender -b -P car.py", printed: "Blender quit", making: "\(dir)/car.blend", in: &assembler)
            #expect(made == ["\(dir)/car.blend"])
        }
    }

    @Test("an agent that is not Claude Code is followed from the conversation's folder")
    func anotherAgent() throws {
        try withFolder { dir in
            var translator = AcpTranslator()
            var assembler = Assembler(messageID: "X", workdir: dir)
            var made: [String]?
            func send(_ update: [String: Any]) {
                for case .object(let object) in translator.translate(["sessionId": "s", "update": update]) {
                    assembler.ingest(object) { event in
                        if case .toolUpserted(_, let call) = event { made = call.made?.map(\.path) }
                    }
                }
            }
            send([
                "sessionUpdate": "tool_call", "toolCallId": "c1", "kind": "execute", "status": "in_progress",
                "title": "blender", "rawInput": ["command": "blender -b -P mug.py"],
            ])
            try Data("BLENDER".utf8).write(to: URL(fileURLWithPath: "\(dir)/mug.blend"))
            send([
                "sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed",
                "content": [["type": "content", "content": ["type": "text", "text": "Saved \"mug.blend\""]]],
            ])
            #expect(made == ["\(dir)/mug.blend"])
        }
    }
}
