import Foundation
import Testing

@testable import tailscode_server

@Suite("A picture cut to the size a chat draws it")
struct MediaPreviewTests {
    @Test("the size asked for is stepped and bounded so near sizes share one copy")
    func fits() {
        #expect(MediaPreview.fit("1170") == 1280)
        #expect(MediaPreview.fit("1") == 256)
        #expect(MediaPreview.fit("99999") == 4096)
        #expect(MediaPreview.fit("nope") == nil)
        #expect(MediaPreview.fit(nil) == nil)
    }

    @Test("ffmpeg is asked for the format the copy is written in")
    func ffmpegFormats() {
        let webp = MediaPreview.ffmpegArguments(source: "/a.png", target: "/b.webp", fit: 1280, format: "webp")
        #expect(webp.contains("libwebp"))
        #expect(webp.last == "/b.webp")
        let jpeg = MediaPreview.ffmpegArguments(source: "/a.png", target: "/b.jpg", fit: 1280, format: "jpg")
        #expect(jpeg.contains("-q:v"))
        #expect(jpeg.contains { $0.contains("min(1280,iw)") })
    }

    @Test("small pictures, GIFs and anything not a picture are served whole")
    func whole() {
        #expect(!MediaPreview.wants(path: "/tmp/a.png", size: 10_000))
        #expect(!MediaPreview.wants(path: "/tmp/a.gif", size: 10_000_000))
        #expect(!MediaPreview.wants(path: "/tmp/a.mp4", size: 10_000_000))
        #expect(MediaPreview.wants(path: "/tmp/a.PNG", size: 10_000_000))
    }

    @Test("a big picture comes back no longer than the fit, and is made once")
    func cuts() async throws {
        let dir = NSTemporaryDirectory() + "preview-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let source = "\(dir)/big.png"
        guard let ffmpeg = MediaConvert.ffmpeg() ?? (FileManager.default.isExecutableFile(atPath: "/usr/bin/sips") ? "" : nil) else { return }
        if !ffmpeg.isEmpty {
            _ = Shell.runCapturingErrors(
                ffmpeg,
                ["-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=2520x1544:d=1", "-frames:v", "1", source],
                timeout: 60)
        }
        guard let size = FileBrowsing.readableSize(source, cap: Int.max) else { return }
        let first = await MediaPreview.shared.preview(of: source, size: max(size, MediaPreview.smallest), fit: 1280)
        let path = try #require(first)
        let again = await MediaPreview.shared.preview(of: source, size: max(size, MediaPreview.smallest), fit: 1280)
        #expect(again == path)
        let made = FileBrowsing.readableSize(path, cap: Int.max) ?? .max
        #expect(made < size)
        #expect(["jpg", "heic", "webp"].contains((path as NSString).pathExtension))
        try? FileManager.default.removeItem(atPath: path)
    }
}
