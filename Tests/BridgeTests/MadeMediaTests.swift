import Foundation
import Testing

@testable import tailscode_server

@Suite("Media a call made, proved on disk")
struct MadeMediaTests {
    private func folder() throws -> String {
        let path = NSTemporaryDirectory() + "made-media-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return (path as NSString).standardizingPath
    }

    private func write(_ path: String) throws {
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: path))
    }

    private func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test("a command's output written during the call is made; its input, older, is not")
    func outputNotInput() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try write("\(dir)/in.png")
        let input = json(["command": "magick \(dir)/in.png -modulate 60 \(dir)/out.png"])
        let before = MadeMedia.files(
            tool: "Bash", input: input, output: "", cwd: nil, toolID: "t1",
            from: Date().addingTimeInterval(10), to: Date().addingTimeInterval(20))
        #expect(before == nil)
        let start = Date()
        try write("\(dir)/out.png")
        let made = MadeMedia.files(
            tool: "Bash", input: input, output: "", cwd: nil, toolID: "t1",
            from: start.addingTimeInterval(-0.1), to: Date())
        let out = made?.first { $0.filename == "out.png" }
        #expect(out?.mime == "image/png")
        #expect(out?.url?.hasSuffix("&rev=t1") == true)
    }

    @Test("a relative name is read in the folder the call ran in, and a printed path counts")
    func relativeAndPrinted() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let start = Date()
        try write("\(dir)/clip.mp4")
        try write("\(dir)/poster.jpg")
        let made = MadeMedia.files(
            tool: "Bash", input: json(["command": "ffmpeg -y -i a.mov -c:v libx264 clip.mp4"]),
            output: "Saved poster to \(dir)/poster.jpg.", cwd: dir, toolID: "t2",
            from: start, to: Date())
        #expect(made?.map(\.filename) == ["clip.mp4", "poster.jpg"])
        #expect(made?.first?.mime == "video/mp4")
    }

    @Test("a reader, a glob, a frame pattern and a missing file show nothing")
    func nothingMade() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let start = Date()
        try write("\(dir)/seen.png")
        #expect(
            MadeMedia.files(
                tool: "Read", input: json(["file_path": "\(dir)/seen.png"]), output: nil, cwd: nil,
                toolID: "r", from: start, to: Date()) == nil)
        #expect(
            MadeMedia.files(
                tool: "Bash",
                input: json(["command": "ffmpeg -i x.mp4 \(dir)/f_%04d.png; ls \(dir)/*.png; rm \(dir)/gone.png"]),
                output: nil, cwd: dir, toolID: "b", from: start, to: Date()) == nil)
    }

    @Test("a file tool's write is made, and the fold seats it on the call")
    func foldSeatsIt() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let start = Date()
        try write("\(dir)/chart.png")
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let lines = [
            json([
                "type": "user", "uuid": "u1", "timestamp": stamp.string(from: start),
                "cwd": dir, "message": ["role": "user", "content": "draw it"],
            ]),
            json([
                "type": "assistant", "uuid": "a1", "timestamp": stamp.string(from: start),
                "cwd": dir,
                "message": [
                    "role": "assistant",
                    "content": [
                        [
                            "type": "tool_use", "id": "toolu_9", "name": "Bash",
                            "input": ["command": "python3 plot.py --out chart.png"],
                        ]
                    ],
                ],
            ]),
            json([
                "type": "user", "uuid": "u2", "timestamp": stamp.string(from: Date()),
                "cwd": dir,
                "message": [
                    "role": "user",
                    "content": [["type": "tool_result", "tool_use_id": "toolu_9", "content": "ok"]],
                ],
            ]),
        ]
        var fold = TranscriptFold()
        _ = fold.consume(Data((lines.joined(separator: "\n") + "\n").utf8))
        let call = fold.snapshot.flatMap(\.parts).compactMap { part -> ToolCall? in
            if case .tool(let call) = part { return call }
            return nil
        }.first
        #expect(call?.made?.map(\.path) == ["\(dir)/chart.png"])
    }
}
