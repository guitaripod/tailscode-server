import Foundation

/// A folder of copies the bridge can always make again, kept small whatever it is asked for.
///
/// A bridge runs for weeks, so a folder pruned once at start grows for as long as it runs. Each
/// keeper prunes at most once an hour as it writes: copies nobody asked for within `keep` go, then
/// the least recently asked for until the folder holds at most `cap` bytes. A copy is touched each
/// time it is served, so what goes is what nobody looks at.
struct CacheFolder: Sendable {
    let directory: URL
    let keep: TimeInterval
    let cap: Int

    static let every: TimeInterval = 3600

    /// Prunes on a background thread when the last prune is older than `every`.
    func pruneIfDue(last: inout Date?, now: Date = Date()) {
        if let last, now.timeIntervalSince(last) < Self.every { return }
        last = now
        let folder = self
        Task.detached(priority: .background) { folder.prune(now: now) }
    }

    func prune(now: Date = Date()) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys)) ?? []
        var kept: [(url: URL, modified: Date, size: Int)] = []
        let cutoff = now.addingTimeInterval(-keep)
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let modified = values?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                try? FileManager.default.removeItem(at: file)
            } else {
                kept.append((file, modified, values?.fileSize ?? 0))
            }
        }
        var total = kept.reduce(0) { $0 + $1.size }
        for file in kept.sorted(by: { $0.modified < $1.modified }) where total > cap {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }
}
