import Foundation
import TranscriptKit

/// `tailscode-server clip <video> [from] [to]`: how an agent looks into a video. A moment comes back
/// as that frame at full size, a stretch as its frames laid out in order, and a video named alone as
/// the whole of it, each as the path of a picture its Read tool opens.
enum ClipCommand {
    struct Outcome: Equatable {
        var status: Int32
        var stdout = ""
        var stderr = ""
    }

    static let usage = "usage: \(ServerIdentity.program) clip <video> [from seconds] [to seconds]"

    static func isRequest(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first == "clip"
    }

    /// The command as the agent is told of it, up to where the times go.
    static func invocation(_ path: String) -> String {
        "\(ShellWords.quoted(executable)) clip \(ShellWords.quoted(path))"
    }

    private static let executable: String = {
        #if os(Linux)
            if let real = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
                return real.replacingOccurrences(of: " (deleted)", with: "")
            }
        #endif
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
    }()

    /// Seconds as `3.2`, or a clock as the sheets print it, `1:03.2`.
    static func seconds(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0.map { $0 >= 0 && $0.isFinite } == true })
        else { return nil }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }

    static func run(arguments: [String], folder: URL = Self.folder) -> Outcome {
        let words = Array(arguments.dropFirst(2))
        let times = words.dropFirst().map(seconds)
        guard let path = words.first, words.count <= 3, times.allSatisfy({ $0 != nil }) else {
            return Outcome(status: 2, stderr: usage + "\n")
        }
        guard FileBrowsing.isRegularFile(path) else {
            return Outcome(status: 1, stderr: "There is no file at \(path).\n")
        }
        CacheFolder(directory: folder, keep: 7 * 86400, cap: 512 << 20).prune()
        let stem = MediaConvert.stem(URL(fileURLWithPath: path).standardizedFileURL.path + "|\(FileBrowsing.readableSize(path, cap: Int.max) ?? 0)")
        do {
            guard let from = times.first ?? nil else {
                let reading = try ClipReader.read(path, into: folder, prefix: "\(stem)-")
                return printed(reading.sheets, folder, frames: reading.stills.map(\.at))
            }
            if times.count == 2, let to = times[1], to > from {
                let reading = try ClipReader.read(
                    path, into: folder, from: from, to: to, prefix: String(format: "%@-%.2f-%.2f-", stem, from, to))
                return printed(reading.sheets, folder, frames: reading.stills.map(\.at))
            }
            return printed([try frame(of: path, at: from, folder: folder, stem: stem)], folder)
        } catch let failure as ClipFailure {
            return Outcome(status: 1, stderr: failure.words + "\n")
        } catch {
            return Outcome(status: 1, stderr: "\(error)\n")
        }
    }

    private static func frame(of path: String, at: Double, folder: URL, stem: String) throws -> String {
        let name = "\(stem)-\(ClipReader.stillName(at))"
        try ClipReader.reading(path, work: folder) { try frame(from: $0, at: at, to: folder, name: name) }
        return name
    }

    private static func frame(from source: any ClipSource, at: Double, to folder: URL, name: String) throws {
        let facts = try source.facts()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let small = ClipReader.fitted(facts, longest: ClipReader.thumb)
        let start = max(0, min(at, facts.seconds - 0.1))
        let thumbs = try source.thumbs(facts, from: start, to: start + 0.25, rate: 10, size: small)
        guard let first = thumbs.first else { throw ClipFailure.unreadable }
        let file = folder.appendingPathComponent(name)
        try source.stills(facts, at: [first.at], longest: ClipReader.longest, to: [file])
        guard FileManager.default.fileExists(atPath: file.path) else { throw ClipFailure.unreadable }
    }

    private static func printed(_ names: [String], _ folder: URL, frames: [Double] = []) -> Outcome {
        let said = frames.isEmpty ? "" : "\(frames.count) frames: \(frames.map(AttachedClip.clock).joined(separator: " "))\n"
        return Outcome(status: 0, stdout: names.map { folder.appendingPathComponent($0).path + "\n" }.joined() + said)
    }

    static var folder: URL {
        MediaConvert.directory.deletingLastPathComponent().appendingPathComponent("looks", isDirectory: true)
    }
}
