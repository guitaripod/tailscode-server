import Foundation

/// ffmpeg, asked once for everything: one pass over the video gives both the small frames that
/// are compared and the full ones, so a long recording is decoded a single time.
final class FFmpegClipSource: ClipSource, @unchecked Sendable {
    private let path: String
    private let ffmpeg: String
    private let work: URL
    private let lock = NSLock()
    private var frames: [Double: URL] = [:]

    init(path: String, ffmpeg: String, folder: URL) {
        self.path = path
        self.ffmpeg = ffmpeg
        work = folder.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: work) }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            struct Side: Decodable { let rotation: Double? }
            let codec_type: String?
            let width: Int?
            let height: Int?
            let duration: String?
            let sample_aspect_ratio: String?
            let disposition: [String: Int]?
            let side_data_list: [Side]?
        }
        struct Format: Decodable { let duration: String? }
        let streams: [Stream]?
        let format: Format?
    }

    func facts() throws -> ClipFacts {
        let ffprobe = (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe"
        let said = Shell.data(
            ffprobe, ["-v", "error", "-show_streams", "-show_format", "-of", "json", path], timeout: 30)
        guard let probe = try? JSONDecoder().decode(Probe.self, from: said),
            let video = probe.streams?.first(where: {
                $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1
            }), let width = video.width, let height = video.height, width > 0, height > 0
        else { throw ClipFailure.unreadable }
        let turned = video.side_data_list?.compactMap(\.rotation).first.map { Int($0) % 180 != 0 } ?? false
        let ratio = (video.sample_aspect_ratio ?? "").split(separator: ":").compactMap { Double($0) }
        let wide = ratio.count == 2 && ratio[0] > 0 && ratio[1] > 0 ? Double(width) * ratio[0] / ratio[1] : Double(width)
        let shown = (Int(wide.rounded()), height)
        return ClipFacts(
            seconds: Double(probe.format?.duration ?? "") ?? Double(video.duration ?? "") ?? 0,
            width: turned ? shown.1 : shown.0, height: turned ? shown.0 : shown.1,
            hasSound: probe.streams?.contains { $0.codec_type == "audio" } ?? false)
    }

    func thumbs(
        _ facts: ClipFacts, from start: Double, to end: Double, rate: Double, size: (width: Int, height: Int)
    ) throws -> [ClipThumb] {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let sparse = end - start > Self.long && keyframeGap(from: start) <= max(2, 1.5 / rate)
        for fast in [true, false] {
            let taken = pass(facts, from: start, to: end, rate: rate, size: size, fast: fast, sparse: sparse)
            if !taken.isEmpty { return taken }
        }
        return []
    }

    /// From this length on a video whose keyframes are close together is told by them alone, which
    /// takes a tenth of the time.
    private static let long = 180.0

    /// The seconds between two keyframes, as the half minute after `start` has them.
    private func keyframeGap(from start: Double) -> Double {
        let said = Shell.data(
            (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe",
            [
                "-v", "error", "-select_streams", "v:0", "-skip_frame", "nokey", "-read_intervals", "\(start)%+30",
                "-show_entries", "frame=pts_time", "-of", "csv=p=0", path,
            ], timeout: 20)
        let times = String(decoding: said, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { Double($0.prefix { $0 != "," }) }
        guard let first = times.first, let last = times.last, times.count > 1 else { return .infinity }
        return (last - first) / Double(times.count - 1)
    }

    private func pass(
        _ facts: ClipFacts, from start: Double, to end: Double, rate: Double, size: (width: Int, height: Int),
        fast: Bool, sparse: Bool
    ) -> [ClipThumb] {
        let full = ClipReader.fitted(facts, longest: ClipReader.longest)
        var arguments = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
        if fast { arguments += ["-hwaccel", "auto"] }
        if sparse { arguments += ["-skip_frame", "nokey"] }
        if start > 0 { arguments += ["-ss", "\(start)"] }
        if end > start, end < facts.seconds { arguments += ["-t", "\(end - start)"] }
        let filter =
            "[0:v:0]fps=\(rate):start_time=0:round=near,split[a][b];"
            + "[a]scale=\(size.width):\(size.height):flags=area,format=yuv420p[small];"
            + "[b]scale=\(full.width):\(full.height),format=yuvj420p[full]"
        arguments += [
            "-i", path, "-filter_complex", filter, "-map", "[small]", "-f", "rawvideo", "pipe:1",
            "-map", "[full]", "-q:v", "3", work.appendingPathComponent("%06d.jpg").path,
        ]
        let small = Shell.data(ffmpeg, arguments, timeout: 240)
        let bright = size.width * size.height
        let bytes = bright + 2 * (size.width / 2) * (size.height / 2)
        let count = small.count / bytes
        var taken: [ClipThumb] = []
        taken.reserveCapacity(count)
        lock.withLock {
            for index in 0..<count {
                let at = start + Double(index) / rate
                let file = work.appendingPathComponent(String(format: "%06d.jpg", index + 1))
                guard FileManager.default.fileExists(atPath: file.path) else { break }
                frames[at] = file
                let from = small.startIndex + index * bytes
                taken.append(
                    ClipThumb(
                        at: at, pixels: [UInt8](small[from..<(from + bright)]),
                        tint: [UInt8](small[(from + bright)..<(from + bytes)])))
            }
        }
        return taken
    }

    func stills(_ facts: ClipFacts, at times: [Double], longest: Int, to files: [URL]) throws {
        let frames = lock.withLock { self.frames }
        for (at, file) in zip(times, files) {
            guard let frame = frames[at] else { continue }
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.copyItem(at: frame, to: file)
        }
        for frame in frames.values { try? FileManager.default.removeItem(at: frame) }
    }

    func bitmaps(_ files: [URL], width: Int, height: Int) throws -> [ClipBitmap] {
        let page = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: page, withIntermediateDirectories: true)
        for (index, file) in files.enumerated() {
            try FileManager.default.createSymbolicLink(
                at: page.appendingPathComponent(String(format: "%03d.jpg", index + 1)), withDestinationURL: file)
        }
        let data = Shell.data(
            ffmpeg,
            [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-i", page.appendingPathComponent("%03d.jpg").path,
                "-vf", "scale=\(width):\(height):flags=lanczos", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1",
            ], timeout: 60)
        let bytes = width * height * 3
        guard data.count >= bytes * files.count else { throw ClipFailure.failed("a frame would not open") }
        return (0..<files.count).compactMap { index in
            let from = data.startIndex + index * bytes
            return ClipBitmap(width: width, height: height, rgb: data[from..<(from + bytes)])
        }
    }

    func write(_ picture: ClipBitmap, to file: URL) throws {
        let raw = work.appendingPathComponent(UUID().uuidString + ".rgb")
        try Data(picture.rgb).write(to: raw)
        defer { try? FileManager.default.removeItem(at: raw) }
        let complaint = Shell.runCapturingErrors(
            ffmpeg,
            [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s",
                "\(picture.width)x\(picture.height)", "-i", raw.path, "-frames:v", "1", "-q:v", "3", file.path,
            ], timeout: 60)
        guard FileManager.default.fileExists(atPath: file.path) else { throw ClipFailure.failed(complaint) }
    }
}
