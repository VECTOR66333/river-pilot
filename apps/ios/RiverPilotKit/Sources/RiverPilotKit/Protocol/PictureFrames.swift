import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Cache the poster and, only for animations, the encoded original. Each visible
/// player owns its ImageIO source and decodes at most one frame ahead.
public struct PictureFrames: Sendable {
    public let poster: CGImage
    public let animation: Animation?

    public init?(data: Data, maxPixelSize: Int) {
        guard let source = Self.source(data) else { return nil }
        let count = CGImageSourceGetCount(source)
        let type = CGImageSourceGetType(source) as String?
        let gif = type == UTType.gif.identifier
        if count > 1, gif || type == UTType.webP.identifier {
            let metadata = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
            let format = metadata?[gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyWebPDictionary] as? [CFString: Any]
            guard let width = format?[gif ? kCGImagePropertyGIFCanvasPixelWidth : kCGImagePropertyWebPCanvasPixelWidth] as? Int,
                  let height = format?[gif ? kCGImagePropertyGIFCanvasPixelHeight : kCGImagePropertyWebPCanvasPixelHeight] as? Int,
                  height > 0, width > 0, width <= 25_165_824 / height else { return nil }
            // ImageIO may composite at canvas size. Limit a one-off poster to
            // 96 MiB of RGBA, and each repeatedly decoded canvas to 64 MiB.
            // Older hosts can't send a separate preview when playback is too costly.
            if count <= 10_000, width <= 16_777_216 / height {
                let loops = format?[gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyWebPLoopCount] as? Int
                // ImageIO reports total plays for both formats. Zero loops forever.
                animation = Animation(data: data, gif: gif, count: count, plays: loops ?? 1)
            } else {
                animation = nil
            }
        } else {
            animation = nil
        }
        if let poster = Self.frame(source, index: 0, maxPixelSize: maxPixelSize) {
            self.poster = poster
        } else {
            // Some files decode directly but cannot produce an ImageIO thumbnail.
            // Only try the full frame when it already fits the requested bounds.
            guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, width <= maxPixelSize,
                  let height = info[kCGImagePropertyPixelHeight] as? Int, height <= maxPixelSize,
                  let poster = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            self.poster = poster
        }
    }

    private static func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func frame(_ source: CGImageSource, index: Int, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    public struct Animation: Sendable {
        fileprivate let data: Data
        fileprivate let gif: Bool
        fileprivate let count: Int
        fileprivate let plays: Int

        public var original: HostImage { HostImage(mediaType: gif ? "image/gif" : "image/webp", data: data) }

        private func delay(_ source: CGImageSource, index: Int) -> Duration {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let format = properties?[gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyWebPDictionary] as? [CFString: Any]
            let seconds = format?[gif ? kCGImagePropertyGIFUnclampedDelayTime : kCGImagePropertyWebPUnclampedDelayTime] as? Double
                ?? format?[gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyWebPDelayTime] as? Double ?? 0
            return .seconds(seconds < 0.011 ? 0.1 : seconds)
        }

        /// Frame zero is already on screen. Decode the next frame during its delay,
        /// without queuing frames when decoding or the main actor falls behind.
        public func play(maxPixelSize: Int, show: @MainActor @Sendable (CGImage) -> Void) async throws {
            guard let source = PictureFrames.source(data) else { return }
            var index = 0
            var completed = 0
            while !Task.isCancelled {
                let deadline = ContinuousClock.now + delay(source, index: index)
                index += 1
                if index == count {
                    completed += 1
                    if completed == plays { return }
                    index = 0
                }
                guard let next = PictureFrames.frame(source, index: index, maxPixelSize: maxPixelSize) else { return }
                try await Task.sleep(until: deadline, clock: .continuous)
                try Task.checkCancellation()
                await show(next)
            }
        }
    }
}
