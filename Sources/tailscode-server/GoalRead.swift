import Foundation

#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// The newest `/goal` record of one transcript, and how far into the file it has been looked for.
///
/// The goal is the only thing a stored conversation is asked of its transcript on every read, and
/// it used to be answered by folding the whole file into messages: a transcript runs to hundreds
/// of megabytes, so opening a chat nobody had read for ten minutes waited over a second for a
/// record nearly every chat does not have. Here the bytes are searched for the record's own name
/// and only a line holding it is parsed, and a later read looks no further back than the last one.
struct GoalRead: Sendable, Equatable {
    /// Every byte before this, always the start of a line, has been searched.
    private(set) var offset = 0
    private(set) var goal: GoalStatus?

    private static let marker = Array("goal_status".utf8)
    private static let chunk = 4 << 20

    /// Searches what the file at `path` has gained since the last look. A file shorter than what
    /// was searched is another file under the same name, and is read from its beginning.
    mutating func advance(atPath path: String) {
        guard let size = TranscriptIndex.statSize(path) else { return }
        if size < offset { self = GoalRead() }
        guard size > offset else { return }
        let file = open(path, O_RDONLY)
        guard file >= 0 else { return }
        defer { close(file) }
        var buffer = [UInt8](repeating: 0, count: min(Self.chunk, size - offset))
        var held = 0
        var position = offset
        while position < size {
            if held == buffer.count { buffer.append(contentsOf: [UInt8](repeating: 0, count: buffer.count)) }
            let room = min(buffer.count - held, size - position)
            let count = buffer.withUnsafeMutableBytes { bytes in
                pread(file, bytes.baseAddress! + held, room, off_t(position))
            }
            guard count > 0 else { return }
            position += count
            held += count
            let complete = searchLines(in: buffer, upTo: held)
            offset += complete
            held -= complete
            guard complete > 0, held > 0 else { continue }
            buffer.withUnsafeMutableBytes { bytes in
                _ = memmove(bytes.baseAddress!, bytes.baseAddress! + complete, held)
            }
        }
    }

    /// Reads every complete line of the first `count` bytes that names the record, and says how
    /// many bytes those lines took.
    private mutating func searchLines(in buffer: [UInt8], upTo count: Int) -> Int {
        buffer.withUnsafeBytes { bytes in
            let base = bytes.baseAddress!
            var complete = count
            while complete > 0, bytes[complete - 1] != 0x0A { complete -= 1 }
            var from = 0
            while from < complete,
                let hit = memmem(base + from, complete - from, Self.marker, Self.marker.count)
            {
                let at = base.distance(to: UnsafeRawPointer(hit))
                var start = at
                while start > 0, bytes[start - 1] != 0x0A { start -= 1 }
                var end = at
                while end < complete, bytes[end] != 0x0A { end += 1 }
                if let found = Self.record(in: Data(bytes[start..<end])) { goal = found }
                from = end + 1
            }
            return complete
        }
    }

    /// The goal a line records, read exactly as the fold reads it; nil when the line only quotes
    /// the record's name.
    private static func record(in line: Data) -> GoalStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            object["type"] as? String == "attachment",
            let attachment = object["attachment"] as? [String: Any]
        else { return nil }
        return GoalStatus(
            attachment: attachment,
            timestamp: (object["timestamp"] as? String).flatMap(TranscriptParser.parseTimestamp))
    }
}
