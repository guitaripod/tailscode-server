import Foundation
import Testing

@testable import tailscode_server

@Suite("Pictures kept past their files")
struct PictureShelfTests {
    private func room() throws -> (shelf: PictureShelf, dir: String) {
        let dir = NSTemporaryDirectory() + "shelf-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return (PictureShelf(directory: URL(fileURLWithPath: dir + "/kept")), dir)
    }

    private func write(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func read(_ path: String?) -> String? {
        path.flatMap { FileManager.default.contents(atPath: $0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("each call's picture at one path stays the picture that call made, and outlives the file")
    func everyVersion() throws {
        let (shelf, dir) = try room()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = "\(dir)/render.png"
        for version in 1...3 {
            try write("v\(version)", path)
            shelf.keep(path, by: "call-\(version)", at: Date())
        }
        shelf.keep(path, by: "call-1", at: Date())
        try FileManager.default.removeItem(atPath: path)
        #expect((1...3).map { read(shelf.copy(of: path, by: "call-\($0)")) } == ["v1", "v2", "v3"])
        #expect(!shelf.holds(path, by: "call-4"))
        #expect(shelf.copy(of: path, by: "call-1").map(shelf.isOnShelf) == true)
        #expect(!shelf.isOnShelf(path))
    }

    @Test("a film, an old call and a missing file are not taken in; a transcript's own copy is")
    func whatIsTaken() throws {
        let (shelf, dir) = try room()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try write("film", "\(dir)/a.mp4")
        try write("old", "\(dir)/old.png")
        shelf.keep("\(dir)/a.mp4", by: "c", at: Date())
        shelf.keep("\(dir)/old.png", by: "c", at: Date().addingTimeInterval(-3 * 86400))
        shelf.keep("\(dir)/none.png", by: "c", at: Date())
        #expect(!shelf.holds("\(dir)/a.mp4", by: "c"))
        #expect(!shelf.holds("\(dir)/old.png", by: "c"))
        #expect(!shelf.holds("\(dir)/none.png", by: "c"))
        shelf.keep(Data("seen".utf8), of: "\(dir)/none.png", by: "c")
        #expect(read(shelf.copy(of: "\(dir)/none.png", by: "c")) == "seen")
        let left = try FileManager.default.contentsOfDirectory(atPath: dir + "/kept")
        #expect(left.count == 1 && !left[0].hasSuffix(".part"))
    }

    @Test("a link to the newest picture is kept as the picture it led to")
    func aLink() throws {
        let (shelf, dir) = try room()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try write("v1", "\(dir)/v1.png")
        try FileManager.default.createSymbolicLink(atPath: "\(dir)/latest.png", withDestinationPath: "v1.png")
        shelf.keep("\(dir)/latest.png", by: "c", at: Date())
        try FileManager.default.removeItem(atPath: "\(dir)/v1.png")
        #expect(read(shelf.copy(of: "\(dir)/latest.png", by: "c")) == "v1")
    }

    @Test("a model is kept as each call left it, one that leans on files beside it is not")
    func models() throws {
        let (shelf, dir) = try room()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for version in 1...2 {
            try write("v\(version)", "\(dir)/pot.blend")
            shelf.keep("\(dir)/pot.blend", by: "call-\(version)", at: Date())
        }
        #expect((1...2).map { read(shelf.copy(of: "\(dir)/pot.blend", by: "call-\($0)")) } == ["v1", "v2"])
        try write("o", "\(dir)/pot.obj")
        shelf.keep("\(dir)/pot.obj", by: "c", at: Date())
        #expect(!shelf.holds("\(dir)/pot.obj", by: "c"))
    }
}
