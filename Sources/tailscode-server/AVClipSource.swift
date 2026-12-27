#if os(macOS)
    import AVFoundation
    import CoreGraphics
    import Foundation
    import ImageIO
    import UniformTypeIdentifiers

    /// A Mac's own way into a video, which needs nothing installed, decodes on the media engine and
    /// shows an HDR recording in the colours it was seen in. It opens what QuickTime does; anything
    /// else is ffmpeg's.
    final class AVClipSource: ClipSource, @unchecked Sendable {
        private let asset: AVURLAsset
        private let track: AVAssetTrack

        init?(path: String) {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            guard
                let track = Self.waited({ try await asset.loadTracks(withMediaType: .video).first }) ?? nil,
                Self.waited({ try await asset.load(.isReadable) }) == true
            else { return nil }
            (self.asset, self.track) = (asset, track)
        }

        /// The readings run on a queue of their own, so waiting here holds nobody else's thread.
        private static func waited<T>(_ work: @escaping @Sendable () async throws -> T) -> T? {
            let done = DispatchSemaphore(value: 0)
            let box = Box<T>()
            Task.detached {
                box.value = try? await work()
                done.signal()
            }
            done.wait()
            return box.value
        }

        private final class Box<T>: @unchecked Sendable { var value: T? }

        func facts() throws -> ClipFacts {
            nonisolated(unsafe) let track = track
            let asset = asset
            guard
                let read = Self.waited({
                    let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
                    let length = try await asset.load(.duration).seconds
                    let sound = try await !asset.loadTracks(withMediaType: .audio).isEmpty
                    let shown = CGRect(origin: .zero, size: size).applying(turn).size
                    return ClipFacts(
                        seconds: length.isFinite ? length : 0, width: Int(abs(shown.width).rounded()),
                        height: Int(abs(shown.height).rounded()), hasSound: sound)
                }), read.width > 0, read.height > 0
            else { throw ClipFailure.unreadable }
            return read
        }

        /// Every frame passes through the decoder and only the ones asked for are looked at, which on
        /// the media engine is faster than seeking to each. The engine hands them over already small,
        /// because averaging a 4K frame down here took three times as long as decoding it.
        func thumbs(
            _ facts: ClipFacts, from start: Double, to end: Double, rate: Double, size: (width: Int, height: Int)
        ) throws -> [ClipThumb] {
            guard end - start <= 1200 else { return try sought(from: start, to: end, rate: rate, size: size) }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferWidthKey as String: 2 * max(size.width, size.height),
                    kCVPixelBufferHeightKey as String: 2 * max(size.width, size.height),
                ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                duration: CMTime(seconds: max(end - start, 0.1), preferredTimescale: 600))
            guard reader.startReading() else { throw ClipFailure.unreadable }
            var taken: [ClipThumb] = []
            var due = start
            while let sample = output.copyNextSampleBuffer() {
                let at = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                guard at.isFinite, at + 0.001 >= due, let picture = CMSampleBufferGetImageBuffer(sample) else { continue }
                taken.append(Self.thumb(of: picture, at: max(at, 0), size: size))
                due = max(due + 1 / rate, at + 0.5 / rate)
            }
            return taken
        }

        private func sought(from start: Double, to end: Double, rate: Double, size: (width: Int, height: Int)) throws
            -> [ClipThumb]
        {
            let generator = generator(longest: max(size.width, size.height) * 2, exact: false, slack: 0.5 / rate)
            return stride(from: start, to: end, by: 1 / rate).compactMap { at in
                guard let image = try? generator.copyCGImage(at: CMTime(seconds: at, preferredTimescale: 600), actualTime: nil),
                    let small = Self.bitmap(image, width: size.width, height: size.height)
                else { return nil }
                return ClipThumb(at: at, picture: small)
            }
        }

        /// A frame averaged down to `size`. One the camera held sideways stays sideways: it is only ever
        /// compared with its neighbours.
        private static func thumb(of picture: CVPixelBuffer, at: Double, size: (width: Int, height: Int)) -> ClipThumb {
            CVPixelBufferLockBaseAddress(picture, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
            let half = (width: size.width / 2, height: size.height / 2)
            return ClipThumb(
                at: at, pixels: averaged(picture, plane: 0, channels: 1, channel: 0, to: size),
                tint: averaged(picture, plane: 1, channels: 2, channel: 0, to: half)
                    + averaged(picture, plane: 1, channels: 2, channel: 1, to: half))
        }

        /// One channel of a plane, averaged down.
        private static func averaged(
            _ picture: CVPixelBuffer, plane: Int, channels: Int, channel: Int, to size: (width: Int, height: Int)
        ) -> [UInt8] {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(picture, plane)?.assumingMemoryBound(to: UInt8.self)
            else { return [] }
            let (width, height) = (CVPixelBufferGetWidthOfPlane(picture, plane), CVPixelBufferGetHeightOfPlane(picture, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
            var pixels = [UInt8](repeating: 0, count: size.width * size.height)
            for y in 0..<size.height {
                let (top, bottom) = (y * height / size.height, max(y * height / size.height + 1, (y + 1) * height / size.height))
                for x in 0..<size.width {
                    let (left, right) = (x * width / size.width, max(x * width / size.width + 1, (x + 1) * width / size.width))
                    var (sum, count) = (0, 0)
                    var row = top
                    while row < bottom {
                        var column = left
                        while column < right {
                            sum += Int(base[row * stride + column * channels + channel])
                            count += 1
                            column += 1
                        }
                        row += 1
                    }
                    pixels[y * size.width + x] = UInt8(sum / max(count, 1))
                }
            }
            return pixels
        }

        private func generator(longest: Int, exact: Bool, slack: Double = 0) -> AVAssetImageGenerator {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: longest, height: longest)
            let slack = exact ? CMTime.zero : CMTime(seconds: slack, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = slack
            generator.requestedTimeToleranceAfter = slack
            return generator
        }

        func stills(_ facts: ClipFacts, at times: [Double], longest: Int, to files: [URL]) throws {
            nonisolated(unsafe) let generator = generator(longest: longest, exact: true)
            let wanted = zip(times.map { CMTime(seconds: $0, preferredTimescale: 60000) }, files).map { (time: $0, file: $1) }
            _ = Self.waited {
                for await taken in generator.images(for: wanted.map(\.time)) {
                    guard let image = try? taken.image else { continue }
                    for still in wanted where still.time == taken.requestedTime { try? Self.write(image, to: still.file) }
                }
            }
        }

        func bitmaps(_ files: [URL], width: Int, height: Int) throws -> [ClipBitmap] {
            try files.map { file in
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                    let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                    let picture = Self.bitmap(image, width: width, height: height)
                else { throw ClipFailure.failed("a frame would not open") }
                return picture
            }
        }

        private static let colours = CGColorSpace(name: CGColorSpace.sRGB)!

        private static func bitmap(_ image: CGImage, width: Int, height: Int) -> ClipBitmap? {
            var four = [UInt8](repeating: 255, count: width * height * 4)
            let drawn = four.withUnsafeMutableBytes { raw -> Bool in
                guard
                    let context = CGContext(
                        data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: colours, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { return nil }
            var picture = ClipBitmap(width: width, height: height)
            for pixel in 0..<(width * height) {
                picture.rgb[pixel * 3] = four[pixel * 4]
                picture.rgb[pixel * 3 + 1] = four[pixel * 4 + 1]
                picture.rgb[pixel * 3 + 2] = four[pixel * 4 + 2]
            }
            return picture
        }

        func write(_ picture: ClipBitmap, to file: URL) throws {
            guard let provider = CGDataProvider(data: Data(picture.rgb) as CFData),
                let image = CGImage(
                    width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 24,
                    bytesPerRow: picture.width * 3, space: Self.colours,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw ClipFailure.failed("the sheet could not be drawn") }
            try Self.write(image, to: file)
        }

        private static func write(_ image: CGImage, to file: URL) throws {
            guard
                let target = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw ClipFailure.failed("\(file.path) cannot be written") }
            CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            guard CGImageDestinationFinalize(target) else { throw ClipFailure.failed("\(file.path) cannot be written") }
        }
    }
#endif
