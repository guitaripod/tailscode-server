import Foundation
import TranscriptKit

/// The pictures of the conversations here, each as the call that made it or looked at it left it.
///
/// An agent draws a picture, looks at it, draws it again at the same path, and clears its scratch
/// folder when it is done. The conversation still names every one of them, and served from the disk
/// they were all the last one, or none: a chat read again lost the pictures whose files had moved
/// on, and a picture pressed to be seen whole was gone. A copy is put here as the call ends, or, for
/// a file only words name, the first time somebody is shown it, and that copy is what its address
/// (`/files/raw?path=…&rev=…`) answers with from then on, whatever became of the file.
///
/// A copy nobody was shown for `keep` goes, then the least recently shown until the folder holds at
/// most `cap`. A 3D model that carries all it needs inside its one file is kept the same way, since an
/// agent makes one over and over at one path too. A film is not: it is too large to hold twice.
final class PictureShelf: PictureKeeper, @unchecked Sendable {
    static let shared = PictureShelf(
        directory: MediaConvert.directory.deletingLastPathComponent()
            .appendingPathComponent("pictures", isDirectory: true))

    static let keep: TimeInterval = 14 * 86400
    static let cap = 1 << 30
    static let largest = 40 << 20
    /// How long after a call ended its picture may still be taken in. A transcript of last month is
    /// read as well, and its pictures are on the disk or they are not.
    static let recent: TimeInterval = 86400
    static let kinds: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff",
        "blend", "usdz", "usdc", "glb", "stl", "ply",
    ]

    let directory: URL
    private let lock = NSLock()
    private var lastPrune: Date?

    init(directory: URL) {
        self.directory = directory
    }

    func keep(_ path: String, by toolID: String, at end: Date) {
        guard Date().timeIntervalSince(end) < Self.recent, let target = place(path, toolID),
            !FileManager.default.fileExists(atPath: target),
            FileBrowsing.readableSize(path, cap: Self.largest).map({ $0 > 0 }) == true
        else { return }
        let file = Self.end(of: path)
        settle(at: target) { try FileManager.default.copyItem(atPath: file, toPath: $0) }
    }

    /// The file a link leads to: a copy of the link would lead wherever it is pointed next.
    private static func end(of path: String) -> String {
        guard let end = realpath(path, nil) else { return path }
        defer { free(end) }
        return String(cString: end)
    }

    /// Takes in what a transcript kept of a picture whose file has gone or moved on.
    func keep(_ data: Data, of path: String, by toolID: String) {
        guard let target = place(path, toolID), !data.isEmpty else { return }
        settle(at: target) { try data.write(to: URL(fileURLWithPath: $0)) }
    }

    func holds(_ path: String, by toolID: String) -> Bool {
        place(path, toolID).map(FileManager.default.fileExists(atPath:)) ?? false
    }

    /// The copy to serve, marked as shown now, or nil when there is none.
    func copy(of path: String, by toolID: String) -> String? {
        guard let held = place(path, toolID), FileManager.default.fileExists(atPath: held) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: held)
        pruneIfDue()
        return held
    }

    /// Whether a path is a copy on this shelf: its bytes never change, though its date does.
    func isOnShelf(_ path: String) -> Bool { path.hasPrefix(directory.path + "/") }

    private func place(_ path: String, _ toolID: String) -> String? {
        let path = (path as NSString).standardizingPath
        let ext = (path as NSString).pathExtension.lowercased()
        guard !toolID.isEmpty, Self.kinds.contains(ext) else { return nil }
        return directory.appendingPathComponent(
            "\(MediaConvert.stem(toolID))-\(MediaConvert.stem(path)).\(ext)").path
    }

    /// Writes beside the place and moves in whole, so nobody is ever served half a picture.
    private func settle(at target: String, _ write: (String) throws -> Void) {
        let partial = target + ".\(UUID().uuidString.prefix(8)).part"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(partial)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: partial)
            try FileManager.default.moveItem(atPath: partial, toPath: target)
        } catch {
            try? FileManager.default.removeItem(atPath: partial)
        }
        pruneIfDue()
    }

    private func pruneIfDue() {
        lock.withLock {
            CacheFolder(directory: directory, keep: Self.keep, cap: Self.cap).pruneIfDue(last: &lastPrune)
        }
    }
}
