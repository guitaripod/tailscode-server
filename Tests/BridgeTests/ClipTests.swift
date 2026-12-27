import Foundation
import Testing
import TranscriptKit

@testable import tailscode_server

/// A video handed to an agent becomes the frames that tell what happens in it.
@Suite("Video frames")
struct ClipPickTests {
    private static let width = 16

    private func thumb(_ at: Double, _ grey: UInt8, patch: UInt8? = nil) -> ClipThumb {
        var pixels = [UInt8](repeating: grey, count: Self.width * 16)
        if let patch {
            for y in 0..<8 { for x in 0..<8 { pixels[y * Self.width + x] = patch } }
        }
        return ClipThumb(at: at, pixels: pixels)
    }

    private func screens(_ greys: [UInt8], each: Int) -> [ClipThumb] {
        greys.flatMap { Array(repeating: $0, count: each) }.enumerated().map { thumb(Double($0.offset) / 10, $0.element) }
    }

    @Test("a still screen is one frame and every new screen is one more")
    func keepsScreens() {
        #expect(ClipPicks.choose(screens([40], each: 90), width: Self.width, limit: 24) == [0, 89])
        let picks = ClipPicks.choose(screens([40, 90, 200], each: 30), width: Self.width, limit: 24)
        #expect(picks.count == 4)
        #expect(zip(picks, [0, 30, 60, 89]).allSatisfy { abs($0 - $1) <= 1 }, "\(picks)")
    }

    @Test("a small part of the picture that changed counts as much as all of it")
    func seesASmallChange() {
        let thumbs = (0..<40).map { thumb(Double($0) / 10, 60, patch: $0 >= 20 ? 120 : 60) }
        #expect(ClipPicks.choose(thumbs, width: Self.width, limit: 24) == [0, 20, 39])
    }

    @Test("a picture that never rests is told within the limit and to its end")
    func boundsMotion() {
        let thumbs = (0..<600).map { thumb(Double($0) / 10, UInt8(($0 * 7) % 251)) }
        let picks = ClipPicks.choose(thumbs, width: Self.width, limit: 24)
        #expect(picks.count == 24)
        #expect(picks == picks.sorted() && Set(picks).count == 24)
        #expect(picks.last! == 599)
    }

    @Test("something that shows for a moment is told although a clock ticks all along")
    func seesAFlashBesideAClock() {
        for length in [1, 2, 7] {
            let thumbs = (0..<240).map { index in
                var pixels = [UInt8](repeating: 30, count: Self.width * 16)
                for y in 0..<4 { for x in 0..<4 { pixels[y * Self.width + x] = UInt8(40 + index / 3 * 53 % 200) } }
                if (142..<(142 + length)).contains(index) {
                    for y in 8..<12 { for x in 8..<12 { pixels[y * Self.width + x] = 50 } }
                }
                return ClipThumb(at: Double(index) / 10, pixels: pixels)
            }
            let picks = ClipPicks.choose(thumbs, width: Self.width, limit: 24)
            #expect(picks.contains { (142..<(142 + length)).contains($0) }, "\(length): \(picks)")
            #expect(picks.count == 24)
        }
    }

    @Test("a change of colour alone is a change")
    func seesColour() {
        let thumbs = (0..<20).map { index in
            ClipThumb(
                at: Double(index) / 10, pixels: [UInt8](repeating: 60, count: 256),
                tint: [UInt8](repeating: index < 10 ? 128 : 170, count: 128))
        }
        #expect(ClipPicks.choose(thumbs, width: Self.width, limit: 24) == [0, 10, 19])
    }

    @Test("a stretch somebody asks for is laid out even when nothing moves in it")
    func laysOutAStillStretch() {
        let picks = ClipPicks.choose(screens([40], each: 60), width: Self.width, limit: 12, atLeast: 12)
        #expect(picks.count == 12 && picks.first == 0 && picks.last == 59)
    }

    @Test("noise a camera makes is no change")
    func ignoresNoise() {
        let thumbs = (0..<60).map { thumb(Double($0) / 10, $0 % 2 == 0 ? 100 : 103) }
        #expect(ClipPicks.choose(thumbs, width: Self.width, limit: 24) == [0, 59])
    }

    @Test("longer videos are told in more frames and looked at less often")
    func scales() {
        #expect(ClipPicks.limit(seconds: 3) < ClipPicks.limit(seconds: 30))
        #expect(ClipPicks.limit(seconds: 30) < ClipPicks.limit(seconds: 3600))
        #expect(ClipPicks.rate(seconds: 30) == 10)
        #expect(ClipPicks.rate(seconds: 3600) * 3600 <= 601)
    }
}

@Suite("Video sheets")
struct ClipSheetTests {
    @Test("no sheet is larger than a model is sent at full size", arguments: [(1920, 1080), (1206, 2622), (1000, 1000), (352, 264), (3840, 1600)])
    func fits(size: (Int, Int)) {
        for count in 1...ClipSheet.most {
            let sheet = ClipSheet(count: count, width: size.0, height: size.1)
            #expect(sheet.width <= ClipSheet.longest && sheet.height <= ClipSheet.longest, "\(count) of \(size): \(sheet)")
            #expect(sheet.columns * sheet.rows >= count)
            #expect(sheet.cellWidth <= max(2, size.0))
        }
    }

    @Test("the time stands over a still and hides none of it")
    func labelsBesideTheStill() {
        let sheet = ClipSheet(count: 2, width: 200, height: 200)
        let cell = ClipBitmap(width: sheet.cellWidth, height: sheet.cellHeight, grey: 128)
        let whole = sheet.composed([(at: 1.5, picture: cell), (at: 63.2, picture: cell)], label: AttachedClip.clock)
        for y in ClipSheet.band..<(ClipSheet.band + sheet.cellHeight) {
            #expect(whole.rgb[(y * whole.width) * 3] == 128)
        }
        #expect(whole.rgb[0..<(ClipSheet.band * whole.width * 3)].contains(255))
    }

    @Test("stills are shared out so that no sheet is left with one")
    func pages() {
        #expect(ClipReader.paged(Array(0..<13)).map(\.count) == [6, 7])
        #expect(ClipReader.paged(Array(0..<24)).map(\.count) == [12, 12])
        #expect(ClipReader.paged([1]).map(\.count) == [1])
    }
}

@Suite("Video command")
struct ClipCommandTests {
    @Test("times are seconds or the clock a sheet prints")
    func readsTimes() {
        #expect(ClipCommand.seconds("3.2") == 3.2)
        #expect(ClipCommand.seconds("1:03.5") == 63.5)
        #expect(ClipCommand.seconds("1:00:01") == 3601)
        #expect(ClipCommand.seconds("-1") == nil)
        #expect(ClipCommand.seconds("abc") == nil)
        #expect(ClipCommand.seconds("") == nil)
    }

    @Test("a wrong call says how it is used and a missing file says so")
    func explains() {
        #expect(ClipCommand.run(arguments: ["s", "clip"]).status == 2)
        #expect(ClipCommand.run(arguments: ["s", "clip", "/no/such.mp4", "x"]).status == 2)
        let missing = ClipCommand.run(arguments: ["s", "clip", "/no/such.mp4"])
        #expect(missing.status == 1 && missing.stderr.contains("/no/such.mp4"))
    }

    @Test("a real video gives its sheets, one moment and a stretch")
    func looksIntoAVideo() throws {
        guard let video = try ClipFixture.video(seconds: 3) else { return }
        defer { video.remove() }
        let folder = video.folder.appendingPathComponent("looks", isDirectory: true)
        let whole = ClipCommand.run(arguments: ["s", "clip", video.file.path], folder: folder)
        #expect(whole.status == 0 && whole.stdout.contains("sheet-1.jpg"), "\(whole.stderr)")
        let moment = ClipCommand.run(arguments: ["s", "clip", video.file.path, "1.5"], folder: folder)
        #expect(moment.status == 0, "\(moment.stderr)")
        let stretch = ClipCommand.run(arguments: ["s", "clip", video.file.path, "0:01", "0:02"], folder: folder)
        #expect(stretch.status == 0 && stretch.stdout.contains("12 frames: 0:01.0"), "\(stretch.stdout)\(stretch.stderr)")
        for path in (whole.stdout + moment.stdout + stretch.stdout).split(separator: "\n") where path.hasPrefix("/") {
            #expect(FileBrowsing.isRegularFile(String(path)), "\(path)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix("work-") })
    }

    @Test("a file that is no video says so instead of failing")
    func refusesWhatIsNoVideo() async throws {
        let folder = ClipFixture.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.mp4")
        try Data("not a video".utf8).write(to: file)
        let stills = ClipReading.folder(of: file.path)
        let reading = await ClipQueue.read(file.path, into: stills)
        #expect(reading.sheets.isEmpty && reading.trouble != nil)
        #expect(ClipReading.attached(file.path).note.contains(reading.trouble!))
    }
}

struct ClipFixture {
    let folder: URL
    let file: URL

    func remove() { try? FileManager.default.removeItem(at: folder) }

    static func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("clip-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A moving test picture, or nil on a machine with no ffmpeg to make it.
    static func video(seconds: Int) throws -> ClipFixture? {
        guard let ffmpeg = MediaConvert.ffmpeg() else { return nil }
        let folder = folder()
        let file = folder.appendingPathComponent("moving picture.mp4")
        let made = Shell.runCapturingErrors(
            ffmpeg,
            ["-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30",
             "-t", "\(seconds)", "-pix_fmt", "yuv420p", file.path], timeout: 120)
        try #require(made.isEmpty, "\(made)")
        return ClipFixture(folder: folder, file: file)
    }
}
