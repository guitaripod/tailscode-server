import Foundation
import Testing

@testable import tailscode_server

@Suite("A folder of copies kept small")
struct CacheFolderTests {
    @Test("old copies go, then the least recently asked for until the folder fits its cap")
    func prunes() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory() + "cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        for (name, age) in [("stale", 10 * 86400.0), ("old", 3000.0), ("mid", 2000.0), ("new", 1000.0)] {
            let url = dir.appendingPathComponent(name)
            try Data(count: 100).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        CacheFolder(directory: dir, keep: 7 * 86400, cap: 200).prune(now: now)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == ["mid", "new"])
    }

    @Test("a prune is due once an hour, never on every write")
    func cadence() {
        let folder = CacheFolder(directory: URL(fileURLWithPath: "/nonexistent-\(UUID())"), keep: 1, cap: 1)
        var last: Date?
        let start = Date()
        folder.pruneIfDue(last: &last, now: start)
        #expect(last == start)
        folder.pruneIfDue(last: &last, now: start.addingTimeInterval(60))
        #expect(last == start)
        folder.pruneIfDue(last: &last, now: start.addingTimeInterval(3601))
        #expect(last == start.addingTimeInterval(3601))
    }
}
