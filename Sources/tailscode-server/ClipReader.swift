import Foundation
import TranscriptKit

/// What a video turned out to be.
struct ClipFacts: Codable, Sendable, Equatable {
    var seconds: Double
    /// The size it is shown at, turned the way the camera was held.
    var width: Int
    var height: Int
    var hasSound: Bool
}

/// A video read for an agent, kept beside it as `reading.json` with the pictures it names.
struct ClipReading: Codable, Sendable, Equatable {
    struct Still: Codable, Sendable, Equatable {
        var at: Double
        var name: String
    }

    var facts: ClipFacts?
    var sheets: [String] = []
    var stills: [Still] = []
    var words: [ClipWords]?
    var trouble: String?
    /// Set while the frames are still being taken out.
    var pending: Bool?

    static let file = "reading.json"

    static func load(_ folder: URL) -> ClipReading? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(file)) else { return nil }
        return try? JSONDecoder().decode(ClipReading.self, from: data)
    }

    func save(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.file), options: .atomic)
    }

    /// The folder of a video's reading.
    static func folder(of clip: String) -> URL { URL(fileURLWithPath: clip + ".stills", isDirectory: true) }

    static func isFolder(_ url: URL) -> Bool { url.pathExtension == "stills" }

    /// What stands in for a reading that is not done yet.
    static func awaited(in folder: URL, words: [ClipWords]?) -> ClipReading {
        ClipReading(
            words: words,
            trouble:
                "Its frames are still being taken out, which for a video this long takes a while. They will be in \(folder.path)/, `sheet-1.jpg` onwards.",
            pending: true)
    }

    /// How the agent is told of a video this server keeps.
    static func attached(_ path: String) -> AttachedClip {
        let folder = folder(of: path)
        let reading = load(folder) ?? .awaited(in: folder, words: nil)
        return AttachedClip(
            path: path, seconds: reading.facts?.seconds, width: reading.facts?.width,
            height: reading.facts?.height, hasSound: reading.facts?.hasSound ?? false,
            sheets: reading.sheets.map { folder.appendingPathComponent($0).path },
            stills: reading.stills.map {
                .init(at: $0.at, path: folder.appendingPathComponent($0.name).path)
            },
            words: reading.words ?? [],
            closer: reading.facts == nil && reading.pending != true ? nil : ClipCommand.invocation(path), trouble: reading.trouble)
    }
}

enum ClipFailure: Error, Equatable {
    /// This machine has nothing that opens a video.
    case noReader
    case unreadable
    case failed(String)

    /// Said to the agent, which can put the first of them right by itself.
    var words: String {
        switch self {
        case .noReader:
            return
                "This computer has no ffmpeg, so its frames could not be taken out for you. Say so, or put an ffmpeg on the PATH and take them out yourself."
        case .unreadable: return "It could not be opened as a video."
        case .failed(let why): return "Its frames could not be taken out: \(why)"
        }
    }
}

/// Something that opens a video: ffmpeg anywhere, and a Mac's own frameworks where they can.
protocol ClipSource: Sendable {
    func facts() throws -> ClipFacts
    /// The frames from `start` to `end` at `rate` a second, small, `width` across.
    func thumbs(_ facts: ClipFacts, from start: Double, to end: Double, rate: Double, size: (width: Int, height: Int))
        throws -> [ClipThumb]
    /// Writes the frames at `times` as JPEGs whose longer side is at most `longest`.
    func stills(_ facts: ClipFacts, at times: [Double], longest: Int, to files: [URL]) throws
    /// The pictures at `files`, each `width` by `height`.
    func bitmaps(_ files: [URL], width: Int, height: Int) throws -> [ClipBitmap]
    func write(_ picture: ClipBitmap, to file: URL) throws
}

/// Turns a video into what a model reads: the frames that tell what happens, laid out in order.
enum ClipReader {
    static let thumb = 160
    static let longest = 1920

    /// Reads a video with what this machine has, and with ffmpeg where a Mac's own frameworks open it
    /// and then show nothing of it. `work` is where a source may put what it needs only while it reads.
    static func reading<T>(_ path: String, work: URL, _ read: (any ClipSource) throws -> T) throws -> T {
        #if os(macOS)
            if let native = AVClipSource(path: path), let done = try? read(native) { return done }
        #endif
        guard let ffmpeg = MediaConvert.ffmpeg() else { throw ClipFailure.noReader }
        return try read(FFmpegClipSource(path: path, ffmpeg: ffmpeg, folder: work))
    }

    /// Reads a video, or a stretch of one, into `folder`.
    static func read(
        _ path: String, into folder: URL, from start: Double = 0, to end: Double? = nil, prefix: String = ""
    ) throws -> ClipReading {
        try reading(path, work: folder) { try read($0, into: folder, from: start, to: end, prefix: prefix) }
    }

    private static func read(
        _ source: any ClipSource, into folder: URL, from start: Double, to end: Double?, prefix: String
    ) throws -> ClipReading {
        let facts = try source.facts()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let end = min(end ?? facts.seconds, max(facts.seconds, start))
        let length = max(end - start, 0)
        let small = fitted(facts, longest: thumb)
        let rate = prefix.isEmpty ? ClipPicks.rate(seconds: length) : max(ClipPicks.rate(seconds: length), min(60, 60 / max(length, 1)))
        let thumbs = try source.thumbs(facts, from: start, to: end, rate: rate, size: small)
        guard !thumbs.isEmpty else { throw ClipFailure.unreadable }
        let picks = ClipPicks.choose(
            thumbs, width: small.width, limit: ClipPicks.limit(seconds: length),
            atLeast: prefix.isEmpty ? 0 : ClipSheet.most)
        let times = picks.map { thumbs[$0].at }
        let names = times.map { prefix + stillName($0) }
        let files = names.map { folder.appendingPathComponent($0) }
        try source.stills(facts, at: times, longest: longest, to: files)
        let there = zip(zip(times, names), files).filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !there.isEmpty else { throw ClipFailure.unreadable }
        var reading = ClipReading(facts: facts)
        reading.stills = there.map { .init(at: $0.0.0, name: $0.0.1) }
        for (index, page) in paged(there.map { ($0.0.0, $0.1) }).enumerated() {
            let sheet = ClipSheet(count: page.count, width: facts.width, height: facts.height)
            let cells = try source.bitmaps(page.map(\.1), width: sheet.cellWidth, height: sheet.cellHeight)
            let name = "\(prefix)sheet-\(index + 1).jpg"
            try source.write(
                sheet.composed(Array(zip(page.map(\.0), cells)).map { (at: $0.0, picture: $0.1) }, label: AttachedClip.clock),
                to: folder.appendingPathComponent(name))
            reading.sheets.append(name)
        }
        return reading
    }

    /// Stills shared out over as few sheets as hold them, evenly, so the last is never one frame.
    static func paged<T>(_ items: [T]) -> [[T]] {
        let pages = max(1, (items.count + ClipSheet.most - 1) / ClipSheet.most)
        return (0..<pages).map { page in
            Array(items[(items.count * page / pages)..<(items.count * (page + 1) / pages)])
        }
    }

    static func fitted(_ facts: ClipFacts, longest: Int) -> (width: Int, height: Int) {
        let scale = min(1, Double(longest) / Double(max(facts.width, facts.height, 1)))
        return (
            max(2, Int((Double(facts.width) * scale).rounded()) & ~1),
            max(2, Int((Double(facts.height) * scale).rounded()) & ~1)
        )
    }

    static func stillName(_ at: Double) -> String { String(format: "%06.2f.jpg", at) }
}

/// Reads videos off the cooperative pool, two at a time: a reading takes seconds of every core, and
/// a turn somebody else is waiting for must not wait for it.
enum ClipQueue {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: work()) }
        }
    }

    /// A video's reading, saved beside it whatever came of it.
    static func read(_ path: String, into folder: URL) async -> ClipReading {
        await run {
            var reading: ClipReading
            do {
                reading = try ClipReader.read(path, into: folder)
            } catch let failure as ClipFailure {
                reading = ClipReading(trouble: failure.words)
            } catch {
                reading = ClipReading(trouble: ClipFailure.failed("\(error)").words)
            }
            reading.words = ClipReading.load(folder)?.words
            reading.save(folder)
            return reading
        }
    }
}
