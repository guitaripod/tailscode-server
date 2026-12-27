import Foundation

/// A picture as plain bytes, three to a pixel.
struct ClipBitmap: Sendable, Equatable {
    let width: Int
    let height: Int
    var rgb: [UInt8]

    init(width: Int, height: Int, grey: UInt8 = 0) {
        (self.width, self.height) = (width, height)
        rgb = [UInt8](repeating: grey, count: width * height * 3)
    }

    init?(width: Int, height: Int, rgb: some Collection<UInt8>) {
        guard width > 0, height > 0, rgb.count == width * height * 3 else { return nil }
        (self.width, self.height) = (width, height)
        self.rgb = [UInt8](rgb)
    }

    mutating func place(_ other: ClipBitmap, x: Int, y: Int) {
        let columns = min(other.width, width - x) * 3
        guard x >= 0, y >= 0, columns > 0 else { return }
        for row in 0..<max(0, min(other.height, height - y)) {
            let source = row * other.width * 3
            let target = ((y + row) * width + x) * 3
            rgb.replaceSubrange(target..<(target + columns), with: other.rgb[source..<(source + columns)])
        }
    }

    mutating func fill(x: Int, y: Int, width: Int, height: Int, grey: UInt8) {
        for row in max(0, y)..<max(0, y, min(y + height, self.height)) {
            for column in max(0, x)..<max(0, x, min(x + width, self.width)) {
                let at = (row * self.width + column) * 3
                rgb[at] = grey
                rgb[at + 1] = grey
                rgb[at + 2] = grey
            }
        }
    }
}

/// How stills are laid out on one picture: twelve at most, as many beside each other as stay
/// readable for their shape, and no side longer than a model is sent at full size. The time stands over
/// each still and never on it, where it would hide the corner a screen keeps its back button in.
struct ClipSheet: Equatable {
    static let longest = 1920
    static let gap = 8
    static let most = 12
    static let band = 9 * ClipDigits.dot + 1

    let columns: Int
    let rows: Int
    let cellWidth: Int
    let cellHeight: Int

    init(count: Int, width: Int, height: Int) {
        let shape = Double(max(1, width)) / Double(max(1, height))
        let wide = shape < 0.8 ? 6 : shape < 1.3 ? 4 : 3
        let count = max(1, min(count, Self.most))
        columns = min(wide, count)
        rows = (count + columns - 1) / columns
        let across = Double(Self.longest - (columns - 1) * Self.gap) / Double(columns)
        let down = (Double(Self.longest - (rows - 1) * Self.gap) / Double(rows) - Double(Self.band)) * shape
        let cell = min(across, down, Double(max(1, width)))
        cellWidth = max(2, Int(cell) & ~1)
        cellHeight = max(2, Int(cell / shape) & ~1)
    }

    var width: Int { columns * cellWidth + (columns - 1) * Self.gap }
    var height: Int { rows * (Self.band + cellHeight) + (rows - 1) * Self.gap }

    func composed(_ cells: [(at: Double, picture: ClipBitmap)], label: (Double) -> String) -> ClipBitmap {
        var sheet = ClipBitmap(width: width & ~1, height: height & ~1, grey: 40)
        for (index, cell) in cells.prefix(columns * rows).enumerated() {
            let x = index % columns * (cellWidth + Self.gap)
            let y = index / columns * (Self.band + cellHeight + Self.gap)
            sheet.place(cell.picture, x: x, y: y + Self.band)
            ClipDigits.draw(label(cell.at), on: &sheet, x: x, y: y)
        }
        return sheet
    }
}

/// The figures of a clock, drawn dot by dot: an ffmpeg built without a font library prints no text,
/// and a time that is sometimes missing is worse than one that is always plain.
enum ClipDigits {
    /// The side of one dot.
    static let dot = 3

    private static let shapes: [Character: [UInt8]] = [
        "0": [14, 17, 19, 21, 25, 17, 14], "1": [4, 12, 4, 4, 4, 4, 14],
        "2": [14, 17, 1, 2, 4, 8, 31], "3": [31, 2, 4, 2, 1, 17, 14],
        "4": [2, 6, 10, 18, 31, 2, 2], "5": [31, 16, 30, 1, 1, 17, 14],
        "6": [6, 8, 16, 30, 17, 17, 14], "7": [31, 1, 2, 4, 8, 8, 8],
        "8": [14, 17, 17, 14, 17, 17, 14], "9": [14, 17, 17, 15, 1, 2, 12],
        ":": [0, 12, 12, 0, 12, 12, 0], ".": [0, 0, 0, 0, 0, 12, 12],
    ]

    static func draw(_ text: String, on picture: inout ClipBitmap, x: Int, y: Int, scale: Int = dot) {
        let glyphs = text.compactMap { shapes[$0] }
        picture.fill(
            x: x, y: y, width: (glyphs.count * 6 + 1) * scale, height: 9 * scale, grey: 0)
        for (index, glyph) in glyphs.enumerated() {
            for (row, bits) in glyph.enumerated() {
                for column in 0..<5 where bits & (16 >> UInt8(column)) != 0 {
                    picture.fill(
                        x: x + (index * 6 + 1 + column) * scale, y: y + (row + 1) * scale,
                        width: scale, height: scale, grey: 255)
                }
            }
        }
    }
}

extension ClipThumb {
    /// A small picture as brightness and colour, the way a video frame comes.
    init(at: Double, picture: ClipBitmap) {
        let (width, height) = (picture.width, picture.height)
        func mixed(_ x: Int, _ y: Int, _ red: Int, _ green: Int, _ blue: Int, _ base: Int) -> UInt8 {
            let pixel = (y * width + x) * 3
            let sum = red * Int(picture.rgb[pixel]) + green * Int(picture.rgb[pixel + 1]) + blue * Int(picture.rgb[pixel + 2])
            return UInt8(clamping: sum / 256 + base)
        }
        let bright = (0..<(width * height)).map { mixed($0 % width, $0 / width, 77, 150, 29, 0) }
        let half = (width: width / 2, height: height / 2)
        let cells = (0..<(half.width * half.height)).map { ($0 % half.width * 2, $0 / half.width * 2) }
        self.init(
            at: at, pixels: bright,
            tint: cells.map { mixed($0.0, $0.1, -43, -85, 128, 128) } + cells.map { mixed($0.0, $0.1, 128, -107, -21, 128) })
    }
}
