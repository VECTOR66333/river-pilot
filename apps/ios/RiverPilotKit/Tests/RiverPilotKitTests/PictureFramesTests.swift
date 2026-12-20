import Foundation
import ImageIO
@testable import RiverPilotKit
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PictureFramesTests {
    // 8×6, red then blue. The GIF repeats once, the WebP plays once.
    @Test(arguments: [
        ("image/gif", "R0lGODlhCAAGAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEBAAAh+QQABAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIACH5BAEPAAEALAAAAAAIAAYAgQAA/wAAAAAAAAAAAAgOAAEIHEiwoMGDCBMODAgAOw==", 3),
        ("image/webp", "UklGRoQAAABXRUJQVlA4WAoAAAACAAAABwAABQAAQU5JTQYAAAAAAAAAAQBBTk1GKAAAAAAAAAAAAAcAAAUAACgAAAJWUDhMDwAAAC8HQAEABxD9j/4HIqL/AQBBTk1GKAAAAAAAAAAAAAcAAAUAAJYAAABWUDhMDwAAAC8HQAEABxDR//4HIqL/AQA=", 1),
    ])
    func playsDownsampledFramesInOrder(mime: String, encoded: String, changes: Int) async throws {
        let bytes = try #require(Data(base64Encoded: encoded))
        let original = try await HostImage.decode(["path": "out/demo", "url": .string("data:\(mime);base64,\(encoded)")])
        #expect(original.mediaType == mime && original.data == bytes)
        let frames = try #require(PictureFrames(data: original.data, maxPixelSize: 4))
        let animation = try #require(frames.animation)
        #expect(animation.original == original)
        let poster = try #require(frames.poster.dataProvider?.data as Data?)
        #expect(frames.poster.width == 4 && frames.poster.height == 3)
        var count = 0
        try await animation.play(maxPixelSize: 4) { frame in
            count += 1
            #expect(frame.width == 4 && frame.height == 3)
            #expect((frame.dataProvider?.data as Data? == poster) == count.isMultiple(of: 2))
        }
        #expect(count == changes)
    }

    @Test func cancellingAnInfiniteLoopStopsDelivery() async throws {
        let bytes = try #require(Data(base64Encoded: "R0lGODlhCAAGAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIACH5BAEPAAEALAAAAAAIAAYAgQAA/wAAAAAAAAAAAAgOAAEIHEiwoMGDCBMODAgAOw=="))
        let animation = try #require(PictureFrames(data: bytes, maxPixelSize: 4)?.animation)
        var count = 0
        let player = Task {
            try await animation.play(maxPixelSize: 4) { _ in
                count += 1
                if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        try await player.value
        #expect(count == 2)
    }

    @Test func rejectsOversizedCanvasEvenWithTinyFrames() throws {
        var bytes = try #require(Data(base64Encoded: "R0lGODlhCAAGAIEAAP8AAAAAAAAAAAAAACH5BAAEAAAALAAAAAAIAAYAAAgOAAEIHEiwoMGDCBMODAgAIfkEAQ8AAQAsAAAAAAgABgCBAAD/AAAAAAAAAAAACA4AAQgcSLCgwYMIEw4MCAA7"))
        #expect(PictureFrames(data: bytes, maxPixelSize: 4)?.animation != nil)
        bytes.replaceSubrange(6..<10, with: [0, 32, 0, 32]) // 8192 × 8192 logical screen
        #expect(PictureFrames(data: bytes, maxPixelSize: 4) == nil)
    }

    @Test func singleFrameIsOnlyAPoster() throws {
        let bytes = try #require(Data(base64Encoded: "R0lGODdhCAAGAIEAAP8AAAAAAAAAAAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIADs="))
        let frames = try #require(PictureFrames(data: bytes, maxPixelSize: 4))
        #expect(frames.animation == nil)
        #expect(PictureFrames(data: Data(), maxPixelSize: 4) == nil)
    }
}
