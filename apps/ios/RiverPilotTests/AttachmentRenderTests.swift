@testable import RiverPilot
@testable import RiverPilotKit
import ImageIO
import SwiftUI
import Testing
import UIKit
import UniformTypeIdentifiers

private actor PictureRelay: RelayTransport {
    nonisolated let updates = AsyncStream<RelayUpdate> { $0.finish() }
    private var data: Data?
    func start() async {}
    func close() async {}
    func reconnectNow() async {}
    func setImage(_ data: Data?) { self.data = data }
    func call(host: String, _ name: String, args: JSONValue) async throws -> JSONValue {
        if name == "snapshot" {
            return ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["attachmentPreviews": true]]
        }
        if name == "read_attachment_preview" {
            return ["kind": "image", "url": "data:image/gif;base64,R0lGODdhCAAGAIEAAP8AAAAAAAAAAAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIADs="]
        }
        guard name == "read_image", let data else { throw CocoaError(.fileReadNoSuchFile) }
        return ["path": args["path"] ?? .null, "url": .string("data:image/png;base64," + data.base64EncodedString())]
    }
}

@MainActor
struct AttachmentRenderTests {
    @Test func viewerFitsZoomsPansAndResetsWithoutLosingZoomOnThumbnailReplacement() throws {
        let view = PictureScrollView()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        func picture(_ width: CGFloat) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: width, height: width / 2)).image { context in
                context.fill(CGRect(x: 0, y: 0, width: width, height: width / 2))
            }
        }
        view.display(picture(200))
        view.layoutIfNeeded()
        #expect(view.picture.frame.size == CGSize(width: 400, height: 200))
        #expect(view.contentInset.top == 300)
        #expect(view.pinchGestureRecognizer?.isEnabled == true)
        view.toggleZoom(at: CGPoint(x: 200, y: 100), animated: false)
        view.layoutIfNeeded()
        #expect(abs(view.zoomScale - 3) < 0.01)
        #expect(view.contentSize.width > view.bounds.width)
        view.contentOffset.x = 220
        view.display(picture(800))
        view.layoutIfNeeded()
        #expect(abs(view.contentOffset.x - 220) < 1)
        #expect(abs(view.zoomScale - 3) < 0.01)
        view.toggleZoom(at: .zero, animated: false)
        view.layoutIfNeeded()
        #expect(view.zoomScale == 1)
        #expect(view.contentInset.top == 300)
        view.frame.size = CGSize(width: 800, height: 400)
        view.layoutIfNeeded()
        #expect(view.picture.frame.size == view.bounds.size)
        #expect(view.contentInset == .zero)
    }

    @Test func scrollingThroughPicturesReleasesTheRowsCopiesWithoutCollapsingThem() {
        var rows = Array(repeating: ChatPictureState(), count: 100)
        for i in rows.indices {
            if i >= 4 { rows[i - 4].measure(nil) }
            rows[i].measure(200)
            rows[i].image = ChatPicture(UIImage())
            #expect(rows.lazy.compactMap(\.image).count <= 4)
        }
        #expect(rows.allSatisfy { $0.height == 200 })
    }

    @Test func receivedImagesRetryAndRefreshWithoutPinningFullResolutionCopies() async throws {
        let relay = PictureRelay()
        let source = AttachmentSource(store: ThreadStore(relay: relay), host: "thumbnail-test", cwd: "/repo")
        let path = "out/chart.png"
        await #expect(throws: CocoaError.self) { try await source.thumbnail(path) }
        for size in [CGSize(width: 1200, height: 600), CGSize(width: 600, height: 1200)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor.systemBlue.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            await relay.setImage(data)
            let fetched = try await source.thumbnail(path)
            let image = try #require(fetched?.poster)
            #expect(max(image.size.width, image.size.height) <= 640)
            #expect(image.size.width / image.size.height == size.width / size.height)
            #expect(AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: path) == nil)
        }
    }

    @Test func staticHostPreviewUpgradesToAnimatedOriginalAndSurvivesDisconnect() async throws {
        let relay = PictureRelay()
        let store = ThreadStore(relay: relay)
        let source = AttachmentSource(store: store, host: "animation-test", cwd: "/repo")
        let path = "out/demo.GIF"
        await withCheckedContinuation { ready in
            store.onHostSynced = { _ in ready.resume() }
            store.apply(.hosts([HostInfo(id: source.host, name: "Mac", version: "1")]))
        }
        store.onHostSynced = nil
        let preview = try await source.thumbnail(path)
        #expect(preview != nil && preview?.animation == nil)
        let openedWhileLoading = try await source.fallbackPreview("out/loading.webp")
        #expect(openedWhileLoading != nil && openedWhileLoading?.animation == nil)

        let bytes = try #require(Data(base64Encoded: "R0lGODlhCAAGAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIACH5BAEPAAEALAAAAAAIAAYAgQAA/wAAAAAAAAAAAAgOAAEIHEiwoMGDCBMODAgAOw=="))
        await relay.setImage(bytes)
        let inline = try await source.thumbnail(path)
        #expect(inline?.animation?.original.data == bytes)
        #expect(AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: path) == nil)
        let full = try await source.loadPicture(path)
        #expect(full?.animation?.original.data == bytes)
        let byMediaType = try await source.thumbnail("out/no-extension", mediaType: "image/gif")
        #expect(byMediaType?.animation != nil)

        await relay.setImage(nil)
        let fallback = try await source.thumbnail(path)
        #expect(fallback === inline)
        let offline = try await source.loadPicture(path)
        #expect(offline === full)
        let cachedReference = await source.referencedPicture(path)
        #expect(cachedReference === full)

        let replacement = try #require(Data(base64Encoded: "R0lGODdhCAAGAIEAAP8AAAAAAAAAAAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIADs="))
        await relay.setImage(replacement)
        let reopened = await source.referencedPicture(path)
        #expect(reopened != nil && reopened?.animation == nil)
    }

    @Test func legacyHostWithoutPreviewsStillShowsAPosterAboveTheAnimationBudget() async throws {
        let relay = PictureRelay()
        let source = AttachmentSource(store: ThreadStore(relay: relay), host: "legacy-test", cwd: "/repo")
        // Use full-size gradients: ImageIO rejects excessively compressed
        // flat-color frames before it can produce a poster.
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        let context = try #require(CGContext(data: nil, width: 4097, height: 4096, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        for offset in [0, 128] {
            for x in 0..<context.width {
                context.setFillColor(gray: CGFloat((x + offset) % 256) / 255, alpha: 1)
                context.fill(CGRect(x: x, y: 0, width: 1, height: context.height))
            }
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        }
        try #require(CGImageDestinationFinalize(destination))
        let encoded = try #require(CGImageSourceCreateWithData(data, nil))
        #expect(CGImageSourceGetCount(encoded) == 2)
        await relay.setImage(data as Data)
        let path = "out/large.gif"
        let poster = try #require(try await source.thumbnail(path))
        #expect(poster.animation == nil)
        #expect(max(poster.poster.size.width, poster.poster.size.height) <= 640)
        let opened = try #require(try await source.loadPicture(path))
        #expect(opened.animation == nil)
    }

    @Test func reopeningAnAnimatedLightboxRefreshesTheOriginalForPlaybackAndExport() async throws {
        let relay = PictureRelay()
        let source = AttachmentSource(store: ThreadStore(relay: relay), host: "refresh-test", cwd: "/repo")
        let path = "out/changing.gif"
        var bytes = try #require(Data(base64Encoded: "R0lGODlhCAAGAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQABAAAACwAAAAACAAGAAAIDgABCBxIsKDBgwgTDgwIACH5BAEPAAEALAAAAAAIAAYAgQAA/wAAAAAAAAAAAAgOAAEIHEiwoMGDCBMODAgAOw=="))
        await relay.setImage(bytes)
        let initial = try #require(try await source.thumbnail(path))
        #expect(initial.animation != nil)
        bytes.replaceSubrange(13..<16, with: [0, 255, 0]) // Change the first palette color from red to green.
        await relay.setImage(bytes)
        let cached = try await source.loadPicture(path, initial: initial)
        #expect(cached === initial)
        var exported: HostImage?
        let fresh = try await source.loadPicture(path, refresh: true, initial: initial) { exported = $0 }
        #expect(fresh?.animation?.original.data == bytes)
        #expect(exported?.data == bytes)
    }

    @Test func animatedFramesKeepTheZoomAndPanAndExportTheOriginal() async throws {
        let bytes = try #require(Data(base64Encoded: "UklGRoQAAABXRUJQVlA4WAoAAAACAAAABwAABQAAQU5JTQYAAAAAAAAAAQBBTk1GKAAAAAAAAAAAAAcAAAUAACgAAAJWUDhMDwAAAC8HQAEABxD9j/4HIqL/AQBBTk1GKAAAAAAAAAAAAAcAAAUAAJYAAABWUDhMDwAAAC8HQAEABxDR//4HIqL/AQA="))
        let thumbnail = try #require(ChatPicture(data: bytes, original: true, maxPixelSize: 4))
        let animation = try #require(thumbnail.animation)
        let view = PictureScrollView()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        view.display(thumbnail.poster)
        view.layoutIfNeeded()
        view.setZoomScale(3, animated: false)
        view.contentOffset = CGPoint(x: 220, y: 75)
        try await animation.play(maxPixelSize: 2048) { frame in
            view.display(UIImage(cgImage: frame))
            view.layoutIfNeeded()
        }
        #expect(view.picture.image !== thumbnail.poster)
        #expect(view.zoomScale == 3)
        #expect(view.contentOffset == CGPoint(x: 220, y: 75))
        let file = try await AttachmentFile.image(animation.original, named: "demo")
        #expect(file.url.pathExtension == "webp")
        #expect(try Data(contentsOf: file.url) == bytes)
        #expect(ChatPicture(data: bytes)?.animation == nil)
    }

    @Test func rendersSentAndReceivedAttachments() async throws {
        let store = AppModel(
            keys: InMemoryDeviceKeyStore(),
            pairings: InMemoryDirectPairingStore(),
            transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore()
        ).store
        let source = AttachmentSource(store: store, host: "mac", cwd: "/repo")

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 210))
        let sampleImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 210))
        }
        AttachmentPreviewCache.storeImage(ChatPicture(sampleImage), host: "mac", cwd: "/repo", path: "/att/shot.png")
        AttachmentPreviewCache.storeFilePreview(
            .text("# Summary\n\n- Mobile preview cards\n- Sent below bubble", 64),
            etag: "e1",
            host: "mac",
            cwd: "/repo",
            path: "/att/hello.md"
        )
        AttachmentPreviewCache.storeFilePreview(
            .text("Service,RPS,P99\ngateway,1420,11.8ms\nworker,2310,5.0ms", 64),
            etag: "e2",
            host: "mac",
            cwd: "/repo",
            path: "/att/metrics.csv"
        )
        AttachmentPreviewCache.storeFilePreview(
            .binary(24 * 1024),
            etag: "e3",
            host: "mac",
            cwd: "/repo",
            path: "/att/bundle.zip"
        )

        let attachments = [
            Attachment(path: "/att/shot.png", name: "Image 1", mediaType: "image/png"),
            Attachment(path: "/att/hello.md", name: "hello.md", mediaType: "text/markdown"),
            Attachment(path: "/att/metrics.csv", name: "metrics.csv", mediaType: "text/csv"),
            Attachment(path: "/att/bundle.zip", name: "bundle.zip", mediaType: "application/zip"),
        ]

        let reply = "**Results**\n\n![Chart](/att/shot.png)"
        #expect(source.remainingFiles(attachments, in: reply) == Array(attachments.dropFirst()))
        #expect(source.remainingFiles(attachments, in: "[Download](/att/shot.png)") == attachments)
        let unknown = AttachmentSource(store: store, host: "mac", cwd: nil)
        #expect(!unknown.reads("out/chart.png"))
        #expect(unknown.reads("/att/shot.png"))
        #expect(unknown.reads("C:/out/shot.png"))
        #expect(!unknown.reads("C:relative.png"))
        let unavailable = try await unknown.loadPicture("out/chart.png")
        #expect(unavailable == nil)
        let cached = try await source.loadPicture("/att/shot.png")
        #expect(cached?.poster === sampleImage)
        #expect(MarkdownCache.blocks(reply).contains { $0.holds("Chart") })
        try RenderPreview.write("received-chat-picture") {
            MessageView(
                item: Item(id: "answer", threadId: "chat", kind: .assistant, text: reply, state: .complete, attachments: attachments),
                hostId: source.host, store: store, fromTitle: nil, onOpenThread: { _ in }
            )
            .environment(\.attachmentSource, source)
        }

        try RenderPreview.write("user-bubble-attachments") {
            UserBubble(
                text: "Here are the project files and screenshot:",
                attachments: attachments
            )
            .environment(\.attachmentSource, source)
        }
    }
}
