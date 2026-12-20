import Foundation

/// A picture cut down to the size a chat draws it, made once and kept.
///
/// An agent's render is a 2520-pixel PNG of several megabytes, and a phone on a cellular tailnet
/// waits seconds for bytes it then throws away to draw a 1080-pixel tile. A read of
/// `/files/raw?path=…&fit=N` is answered with a copy whose longer side is at most N: a JPEG, or,
/// for a picture with an alpha channel a JPEG would paint black, a HEIC on a Mac and a WebP (or a
/// PNG, where ffmpeg has no WebP encoder) elsewhere. The copy is named by the
/// file's path, size, modification time and N, so a picture that changed is cut again, and copies
/// nobody asked for in a week are removed. A machine with neither `sips` nor ffmpeg, or a picture
/// either fails on, is served whole, so asking for a preview never costs a picture.
actor MediaPreview {
    static let shared = MediaPreview()

    /// Below this a picture is served as it is: the copy would save less than it costs.
    static let smallest = 300 * 1024
    static let fits = 128...4096
    /// Pictures a preview is made of. A GIF moves and an SVG has no pixels, so both go whole.
    static let cuttable: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff",
    ]

    private var running: [String: Task<String?, Never>] = [:]
    private var pruned = false

    /// The longest side asked for, rounded up to a step so near sizes share one copy.
    nonisolated static func fit(_ raw: String?) -> Int? {
        guard let raw, let asked = Int(raw), asked > 0 else { return nil }
        let stepped = ((asked + 255) / 256) * 256
        return min(max(stepped, fits.lowerBound), fits.upperBound)
    }

    nonisolated static func wants(path: String, size: Int) -> Bool {
        size >= smallest && cuttable.contains((path as NSString).pathExtension.lowercased())
    }

    /// The path of the cut-down copy, or nil when the picture is better served whole.
    func preview(of path: String, size: Int, fit: Int) async -> String? {
        guard Self.wants(path: path, size: size) else { return nil }
        let modified =
            ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let stem = MediaConvert.stem("\(path)|\(size)|\(Int(modified))|\(fit)")
        for ext in ["jpg", "heic", "webp", "png"] {
            let made = Self.directory.appendingPathComponent("\(stem).\(ext)").path
            if FileManager.default.fileExists(atPath: made) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: made)
                return made
            }
        }
        if let underway = running[stem] { return await underway.value }
        pruneOnce()
        let task = Task<String?, Never> {
            await Self.cut(path, stem: stem, fit: fit)
        }
        running[stem] = task
        defer { running[stem] = nil }
        return await task.value
    }

    nonisolated static var directory: URL {
        MediaConvert.directory.deletingLastPathComponent()
            .appendingPathComponent("previews", isDirectory: true)
    }

    private static func cut(_ source: String, stem: String, fit: Int) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: cutNow(source, stem: stem, fit: fit))
            }
        }
    }

    /// `sips` on a Mac reads every picture ImageIO does at once; ffmpeg anywhere else.
    private static func cutNow(_ source: String, stem: String, fit: Int) -> String? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sips = "/usr/bin/sips"
        let usesSips = FileManager.default.isExecutableFile(atPath: sips)
        let clear =
            usesSips ? sipsHasAlpha(source, sips: sips) : ffmpegHasAlpha(source)
        let ext = !clear ? "jpg" : usesSips ? "heic" : (ffmpegWritesWebP ? "webp" : "png")
        let target = directory.appendingPathComponent("\(stem).\(ext)").path
        let partial = target + ".part." + ext
        try? FileManager.default.removeItem(atPath: partial)
        let complaint: String
        if usesSips {
            let arguments = [
                "-Z", "\(fit)", "-s", "format", clear ? "heic" : "jpeg", "-s", "formatOptions",
                clear ? "70" : "82",
            ]
            complaint = Shell.runCapturingErrors(
                sips, arguments + [source, "--out", partial], timeout: 60)
        } else if let ffmpeg = MediaConvert.ffmpeg() {
            complaint = Shell.runCapturingErrors(
                ffmpeg, ffmpegArguments(source: source, target: partial, fit: fit, format: ext),
                timeout: 60)
        } else {
            return nil
        }
        let written = (try? FileManager.default.attributesOfItem(atPath: partial))?[.size] as? Int
        guard written.map({ $0 > 0 }) == true, complaint.isEmpty else {
            try? FileManager.default.removeItem(atPath: partial)
            return nil
        }
        do {
            try FileManager.default.moveItem(atPath: partial, toPath: target)
        } catch {
            try? FileManager.default.removeItem(atPath: partial)
            return FileManager.default.fileExists(atPath: target) ? target : nil
        }
        return target
    }

    nonisolated static func ffmpegArguments(source: String, target: String, fit: Int, format: String)
        -> [String]
    {
        let scale =
            "scale='min(\(fit),iw)':'min(\(fit),ih)':force_original_aspect_ratio=decrease"
        var arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", source, "-frames:v", "1",
            "-vf", scale,
        ]
        switch format {
        case "jpg": arguments += ["-q:v", "3"]
        case "webp": arguments += ["-c:v", "libwebp", "-quality", "80"]
        default: break
        }
        return arguments + [target]
    }

    /// Whether this machine's ffmpeg was built with an encoder for WebP, asked once.
    private static let ffmpegWritesWebP: Bool = {
        guard let ffmpeg = MediaConvert.ffmpeg() else { return false }
        return Shell.run(ffmpeg, ["-hide_banner", "-encoders"], timeout: 10).contains(" libwebp ")
    }()

    private static func sipsHasAlpha(_ source: String, sips: String) -> Bool {
        let said = Shell.run(sips, ["-g", "hasAlpha", source], timeout: 10)
        return said.contains("hasAlpha: yes")
    }

    private static func ffmpegHasAlpha(_ source: String) -> Bool {
        guard let ffmpeg = MediaConvert.ffmpeg() else { return false }
        let ffprobe = (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe"
        guard FileManager.default.isExecutableFile(atPath: ffprobe) else {
            return (source as NSString).pathExtension.lowercased() == "png"
        }
        let format =
            Shell.run(
                ffprobe,
                [
                    "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=pix_fmt",
                    "-of", "csv=p=0", source,
                ], timeout: 10)
        return format.contains("a") && !format.hasPrefix("gray") || format.contains("pal8")
    }

    private func pruneOnce() {
        guard !pruned else { return }
        pruned = true
        let directory = Self.directory
        Task.detached(priority: .background) {
            let cutoff = Date().addingTimeInterval(-7 * 86400)
            let files =
                (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                if let modified, modified < cutoff { try? FileManager.default.removeItem(at: file) }
            }
        }
    }
}
