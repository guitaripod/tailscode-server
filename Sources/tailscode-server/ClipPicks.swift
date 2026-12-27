import Foundation

/// A frame seen small, which is all it takes to tell whether the picture moved.
struct ClipThumb: Sendable {
    let at: Double
    /// Its brightness.
    let pixels: [UInt8]
    /// Its two colour planes one under the other, at half the width: red words on a dark screen are
    /// hardly any brighter than the screen.
    let tint: [UInt8]

    init(at: Double, pixels: [UInt8], tint: [UInt8] = []) {
        (self.at, self.pixels, self.tint) = (at, pixels, tint)
    }
}

/// Which frames of a video tell what happens in it.
///
/// Frames at even steps show a still screen ten times and miss the moment it changed. The frames
/// kept are the ones where the picture is no longer the one kept before it, each taken once the
/// change has settled, so a screen recording comes out as its screens and a film as its motion. The
/// change that counts is the largest in any one patch, because a button that turned grey moves the
/// average of a whole screen by nothing. When there are more changes than frames to tell them in, a
/// patch counts for less the more often it changes: a clock that ticks all along must not crowd out
/// the error that stood under it for half a second.
enum ClipPicks {
    static let patch = 4
    /// What compression alone does to a patch of a picture that did not change.
    static let noise = 5
    /// How long a change is waited out before a frame in the middle of it will do.
    static let settling = 0.45

    /// The most frames a video of this length is told in.
    static func limit(seconds: Double) -> Int {
        switch seconds {
        case ..<4: return 12
        case ..<90: return 24
        case ..<600: return 36
        default: return 48
        }
    }

    /// How many frames a second are looked at.
    static func rate(seconds: Double) -> Double {
        guard seconds > 60 else { return 10 }
        return max(600 / seconds, 0.05)
    }

    /// The frames to tell a video in, its first and its last among them. `atLeast` is for somebody
    /// who asked for this very stretch, and is owed frames of it whether anything moved or not.
    static func choose(_ thumbs: [ClipThumb], width: Int, limit: Int, atLeast: Int = 0) -> [Int] {
        guard thumbs.count > 1, limit > 1 else { return thumbs.isEmpty ? [] : [0] }
        let room = limit - 1
        var best = kept(thumbs, past: 0) { plain(thumbs[$0], thumbs[$1], width: width) }
        if best.count > room {
            let weights = weights(thumbs, width: width)
            var (low, high) = (1, 255 * unit)
            while low < high {
                let middle = (low + high) / 2
                let tried = kept(thumbs, past: middle) { weighed(thumbs[$0], thumbs[$1], width: width, weights) }
                if tried.count > room {
                    low = middle + 1
                } else {
                    (high, best) = (middle, tried)
                }
            }
            best = best.count > room ? evenly(best, room) : best
        }
        let last = thumbs.count - 1
        if let end = best.last, end != last, thumbs[last].at - thumbs[end].at > 0.5 || plain(thumbs[end], thumbs[last], width: width) > 0 {
            best.append(last)
        }
        best = filled(best, upTo: limit) { plain(thumbs[$0], thumbs[$1], width: width) > 0 }
        return filled(best, upTo: min(atLeast, limit)) { _, _ in true }
    }

    private static func kept(_ thumbs: [ClipThumb], past threshold: Int, change: (Int, Int) -> Int) -> [Int] {
        var kept = [0]
        var index = 1
        while index < thumbs.count {
            let before = kept[kept.count - 1]
            var most = change(index, before)
            guard most > threshold else {
                index += 1
                continue
            }
            var (furthest, now) = (index, most)
            let began = thumbs[index].at
            while index + 1 < thumbs.count, thumbs[index + 1].at - began <= settling,
                change(index, index + 1) > threshold / 3
            {
                index += 1
                now = change(index, before)
                if now > most { (furthest, most) = (index, now) }
            }
            kept.append(now > threshold ? index : furthest)
            index += 1
        }
        return kept
    }

    /// Spends what is left of the limit on the longest stretches in which the picture moved, so a
    /// slow pan after a hard cut is not told by the cut alone.
    private static func filled(_ kept: [Int], upTo limit: Int, moved: (Int, Int) -> Bool) -> [Int] {
        var kept = kept
        var still: Set<Int> = []
        while kept.count < limit {
            let gaps = zip(kept, kept.dropFirst()).filter { $1 - $0 > 1 && !still.contains($0) }
            guard let widest = gaps.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }) else { break }
            let middle = (widest.0 + widest.1) / 2
            guard moved(middle, widest.0) else {
                still.insert(widest.0)
                continue
            }
            kept.insert(middle, at: kept.firstIndex(of: widest.0)! + 1)
        }
        return kept
    }

    private static func evenly(_ kept: [Int], _ limit: Int) -> [Int] {
        guard limit > 1 else { return Array(kept.prefix(1)) }
        return (0..<limit).map { kept[$0 * (kept.count - 1) / (limit - 1)] }
    }

    /// What a weight of one is written as.
    private static let unit = 256

    /// How much a change in each patch says: all of it where the video changes once, less the more
    /// often it does.
    private static func weights(_ thumbs: [ClipThumb], width: Int) -> [Int] {
        var times: [Int] = []
        for (before, after) in zip(thumbs, thumbs.dropFirst()) {
            var index = 0
            patches(before, after, width: width) { change in
                if index == times.count { times.append(0) }
                if change > noise { times[index] += 1 }
                index += 1
            }
        }
        return times.map { max(1, unit / max($0, 1)) }
    }

    private static func weighed(_ a: ClipThumb, _ b: ClipThumb, width: Int, _ weights: [Int]) -> Int {
        var (most, index) = (0, 0)
        patches(a, b, width: width) { change in
            if change > noise, index < weights.count { most = max(most, change * weights[index]) }
            index += 1
        }
        return most
    }

    /// The mean difference of the patch that changed the most, 0 to 255, and 0 for noise.
    static func plain(_ a: ClipThumb, _ b: ClipThumb, width: Int) -> Int {
        var most = 0
        patches(a, b, width: width) { most = max(most, $0) }
        return most > noise ? most : 0
    }

    /// The mean difference of every patch in turn, the brightness first and then the colours.
    private static func patches(_ a: ClipThumb, _ b: ClipThumb, width: Int, each: (Int) -> Void) {
        patches(a.pixels, b.pixels, width: width, each: each)
        patches(a.tint, b.tint, width: width / 2, each: each)
    }

    private static func patches(_ a: [UInt8], _ b: [UInt8], width: Int, each: (Int) -> Void) {
        let count = min(a.count, b.count)
        guard width > 0, count >= width else { return }
        let height = count / width
        a.withUnsafeBufferPointer { left in
            b.withUnsafeBufferPointer { right in
                for top in stride(from: 0, to: height, by: patch) {
                    for start in stride(from: 0, to: width, by: patch) {
                        let (bottom, end) = (min(top + patch, height), min(start + patch, width))
                        var sum = 0
                        for y in top..<bottom {
                            for x in (y * width + start)..<(y * width + end) {
                                sum += abs(Int(left[x]) - Int(right[x]))
                            }
                        }
                        each(sum / ((bottom - top) * (end - start)))
                    }
                }
            }
        }
    }
}
