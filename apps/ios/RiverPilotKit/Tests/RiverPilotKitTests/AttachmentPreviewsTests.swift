import CoreGraphics
import Foundation
import ImageIO
@testable import RiverPilotKit
import Testing
import UniformTypeIdentifiers

@Suite(.timeLimit(.minutes(1)))
struct AttachmentPreviewsTests {
    @Test func classifiesFileKindsAndCategories() {
        #expect(Attachment(path: "/a/invoice.pdf", name: "invoice.pdf", mediaType: "application/pdf").fileKind == "PDF")
        #expect(classifyAttachmentFile(name: "invoice.pdf", mediaType: "application/pdf") == .pdf)

        #expect(Attachment(path: "/a/1.png", name: "Image 1", mediaType: "image/png").fileKind == "PNG")
        #expect(Attachment(path: "/a/hello.md", name: "hello.md", mediaType: "text/markdown").fileKind == "MD")
        #expect(classifyAttachmentFile(name: "hello.md", mediaType: "text/markdown") == .markdown)
        #expect(classifyAttachmentFile(name: "metrics.csv", mediaType: "text/csv") == .spreadsheet)
        #expect(classifyAttachmentFile(name: "server.rs", mediaType: "text/plain") == .code)
        #expect(classifyAttachmentFile(name: "Dockerfile", mediaType: "text/plain") == .code)
        #expect(classifyAttachmentFile(name: "config.json", mediaType: "application/json") == .data)
        #expect(classifyAttachmentFile(name: "bundle.zip", mediaType: "application/zip") == .archive)
        #expect(classifyAttachmentFile(name: "demo.mp4", mediaType: "video/mp4") == .media)
    }

    @Test func parsesCsvAndTsvTables() throws {
        let csv = try #require(parseTabularPreview("Service,RPS,P99\n\"api,edge\",1420,11.8ms\nworker,2310,5.0ms\n"))
        #expect(csv.headers == ["Service", "RPS", "P99"])
        #expect(csv.rows == [["api,edge", "1420", "11.8ms"], ["worker", "2310", "5.0ms"]])

        let tsv = try #require(parseTabularPreview("ColA\tColB\nalpha\tbeta\n", delimiter: "\t"))
        #expect(tsv.headers == ["ColA", "ColB"])
        #expect(tsv.rows == [["alpha", "beta"]])
    }

    @Test func extractsLocalPreviewsAndHandlesBomUtf8BoundaryAndPdf() {
        #expect(extractLocalAttachmentPreview(Data("%PDF-1.4\n...".utf8)) == nil)

        let binary = extractLocalAttachmentPreview(Data([0x50, 0x4B, 0x03, 0x04, 0x00]), totalSize: 24_576)
        #expect(binary == .binary(size: 24_576, etag: nil))
        #expect(formatAttachmentSize(24_576) == "24 KB")

        // UTF-8 BOM + split 4-byte emoji right across the 8192-byte head boundary.
        let chunk = Array((String(repeating: "a", count: 99) + "\n").utf8) // 100 bytes per line
        var bytes: [UInt8] = [0xEF, 0xBB, 0xBF]
        for _ in 0..<81 { bytes.append(contentsOf: chunk) } // 8100 bytes -> 8103 total
        bytes.append(contentsOf: Array(repeating: UInt8(ascii: "b"), count: 87)) // 8190 total
        bytes.append(contentsOf: Array("🚀".utf8)) // 4 bytes: 2 inside 8192, 2 past 8192
        let preview = extractLocalAttachmentPreview(Data(bytes))
        guard case .text(let snippet, let size, _) = preview else {
            Issue.record("Expected UTF-8 text preview across 8 KiB boundary, got \(String(describing: preview))")
            return
        }
        #expect(size == Int64(bytes.count))
        #expect(snippet.split(separator: "\n").count == 20)
    }

    @Test func composerDraftSupportsAttachmentOnlyAndCombinedSubmissions() {
        var draft = ComposerDraft()
        let file = Attachment(path: "/data/attachments/hello.md", name: "hello.md", mediaType: "text/markdown")
        draft.attachments = [file]
        #expect(!draft.isEmpty)
        #expect(draft.hasSendableContent)

        let submitted = draft.takeSubmission()
        #expect(submitted?.prompt == "")
        #expect(submitted?.attachments == [file])
        #expect(draft.isEmpty)
    }

    @Test func clearIfUnchangedPreservesUnsentAttachmentsWhenAnsweringQuestion() {
        var draft = ComposerDraft()
        let file = Attachment(path: "/data/attachments/spec.pdf", name: "spec.pdf", mediaType: "application/pdf")
        draft.attachments = [file]
        let session = draft.generation
        let accepted = draft.update("Use option B", from: session)
        #expect(accepted)

        let cleared = draft.clearIfUnchanged(matchingTrimmed: "Use option B")
        #expect(cleared)
        #expect(draft.text.isEmpty)
        #expect(draft.generation != session)
        #expect(draft.attachments == [file], "answering a docked question must not drop unsent draft attachments")
    }

    @MainActor
    @Test func boundedAttachmentReadAndSaveAttachmentRejectOversizedFilesLocally() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let smallURL = dir.appendingPathComponent("ok.txt")
        try Data("hello".utf8).write(to: smallURL)
        let ok = try readBoundedAttachmentData(from: smallURL, name: "ok.txt", limit: 16)
        #expect(ok == Data("hello".utf8))

        let bigURL = dir.appendingPathComponent("huge.mov")
        try Data(repeating: 0x41, count: 32).write(to: bigURL)
        #expect(throws: StoreError.attachmentTooLarge("huge.mov")) {
            _ = try readBoundedAttachmentData(from: bigURL, name: "huge.mov", limit: 16)
        }

        let countingRelay = CountingMockRelay()
        let store = ThreadStore(relay: countingRelay)
        await #expect(throws: StoreError.attachmentTooLarge("film.mov")) {
            _ = try await store.saveAttachment(
                host: "mac",
                name: "film.mov",
                mediaType: "video/quicktime",
                data: Data(count: ThreadStore.attachmentLimit + 1)
            )
        }
        #expect(await countingRelay.callCount == 0, "oversized attachments must fail before calling the relay")
    }

    @Test func outboxIsolatesAttachmentSendsFromPreAttachmentRollbackDecoders() async throws {
        struct LegacyItem: Codable {
            var id: String
            var threadId: String
            var kind: ItemKind
            var text: String
            var state: ItemState
        }
        struct LegacySend: Codable {
            var item: LegacyItem
            var command: SendCommand?
            var attempted: Bool?
            var sentAsQueue: Bool?
        }
        struct LegacyEntry: Codable {
            var host: String
            var send: LegacySend
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let outbox = Outbox(file: dir.appendingPathComponent("river-pilot-outbox.json"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let plain1 = Outbox.Entry(
            host: "mac",
            send: PendingSend(
                item: Item(id: "p1", threadId: "t1", kind: .user, text: "plain first", state: .complete),
                command: SendCommand(id: "c1", at: now)
            )
        )
        let attachedFile = Attachment(path: "/att/spec.pdf", name: "spec.pdf", mediaType: "application/pdf")
        let attachedSend = Outbox.Entry(
            host: "mac",
            send: PendingSend(
                item: Item(id: "a1", threadId: "t1", kind: .user, text: "with pdf", state: .complete, attachments: [attachedFile]),
                command: SendCommand(id: "c2", at: now)
            )
        )
        let plain2 = Outbox.Entry(
            host: "mac",
            send: PendingSend(
                item: Item(id: "p2", threadId: "t1", kind: .user, text: "plain second", state: .complete),
                command: SendCommand(id: "c3", at: now)
            )
        )

        outbox.save([plain1, attachedSend, plain2]) { _ in }
        await outbox.flushed()

        // A rolled-back pre-attachment build reads `outbox.file` alone and never sees `attachedSend`.
        let legacyDecoded = try JSONDecoder().decode([LegacyEntry].self, from: Data(contentsOf: outbox.file))
        #expect(legacyDecoded.map(\.send.item.id) == ["p1", "p2"])

        // Simulate the rolled-back build delivering `p1` and queueing a new plain message `p3`.
        let plain3 = LegacyEntry(
            host: "mac",
            send: LegacySend(
                item: LegacyItem(id: "p3", threadId: "t1", kind: .user, text: "from rollback", state: .complete),
                command: SendCommand(id: "c4", at: now)
            )
        )
        try JSONEncoder().encode([legacyDecoded[1], plain3]).write(to: outbox.file)

        // Upgrading again restores `attachedSend` in order with its attachments intact, followed by `p2` and `p3`.
        let restored = try outbox.load()
        #expect(restored.map(\.send.id) == ["a1", "p2", "p3"])
        #expect(restored[0].send.item.attachments == [attachedFile])
    }

    @MainActor
    @Test func outboxPreservesValidCompanionQueueWhenEitherFileIsCorrupt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let attachedFile = Attachment(path: "/att/spec.pdf", name: "spec.pdf", mediaType: "application/pdf")

        // Case 1: Plain file is corrupt while attachment sidecar is valid -> attachment send survives startup & subsequent send!
        let outbox1 = Outbox(file: dir.appendingPathComponent("case1-outbox.json"))
        let attachedEntry = Outbox.Entry(
            host: "mac",
            send: PendingSend(
                item: Item(id: "att-1", threadId: "t1", kind: .user, text: "with pdf", state: .complete, attachments: [attachedFile]),
                command: SendCommand(id: "cmd-att", at: now)
            )
        )
        outbox1.save([attachedEntry]) { _ in }
        await outbox1.flushed()
        try Data("corrupt plain json".utf8).write(to: outbox1.file)

        let store1 = ThreadStore(relay: CountingMockRelay(), outbox: outbox1)
        #expect(store1.error?.contains("case1-outbox.json.unreadable-") == true)
        #expect(store1.pending[ThreadKey(host: "mac", thread: "t1")]?.map(\.id) == ["att-1"])
        _ = store1.send(host: "mac", threadId: "t1", prompt: "follow-up", request: "plain-new")
        await outbox1.flushed()
        let reloaded1 = try outbox1.load()
        #expect(reloaded1.map(\.send.id) == ["att-1", "plain-new"])
        #expect(reloaded1[0].send.item.attachments == [attachedFile])

        // Case 2: Attachment sidecar is corrupt while plain file is valid -> plain send survives startup & subsequent send!
        let outbox2 = Outbox(file: dir.appendingPathComponent("case2-outbox.json"))
        let plainEntry = Outbox.Entry(
            host: "mac",
            send: PendingSend(
                item: Item(id: "plain-1", threadId: "t1", kind: .user, text: "plain kept", state: .complete),
                command: SendCommand(id: "cmd-plain", at: now)
            )
        )
        outbox2.save([plainEntry]) { _ in }
        await outbox2.flushed()
        try Data("corrupt sidecar json".utf8).write(to: outbox2.attachmentsFile)

        let store2 = ThreadStore(relay: CountingMockRelay(), outbox: outbox2)
        #expect(store2.error?.contains("case2-outbox-2.json.unreadable-") == true)
        #expect(store2.pending[ThreadKey(host: "mac", thread: "t1")]?.map(\.id) == ["plain-1"])
        _ = store2.send(host: "mac", threadId: "t1", prompt: "with attachment", attachments: [attachedFile], request: "att-new")
        await outbox2.flushed()
        let reloaded2 = try outbox2.load()
        #expect(reloaded2.map(\.send.id) == ["plain-1", "att-new"])
    }

    @MainActor
    @Test func transcodesHeicToBoundedJpegAndDeliversSupportedMimeType() async throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(
            CGContext(
                data: nil,
                width: 32,
                height: 24,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        )
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let cgImage = try #require(ctx.makeImage())

        let heicOut = NSMutableData()
        let heicDest = try #require(
            CGImageDestinationCreateWithData(heicOut, UTType.heic.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(heicDest, cgImage, nil)
        #expect(CGImageDestinationFinalize(heicDest))
        let heicBytes = heicOut as Data

        let normalized = try normalizePickedAttachmentForUpload(
            data: heicBytes,
            name: "IMG_0042.HEIC",
            mediaType: "image/heic"
        )
        #expect(normalized.name == "IMG_0042.jpg")
        #expect(normalized.mediaType == "image/jpeg")
        #expect(Array(normalized.data.prefix(3)) == [0xFF, 0xD8, 0xFF])

        let relay = CountingMockRelay()
        let store = ThreadStore(relay: relay)
        let saved = try await store.saveAttachment(
            host: "mac",
            name: normalized.name,
            mediaType: normalized.mediaType,
            data: normalized.data
        )
        #expect(saved.name == "IMG_0042.jpg")
        #expect(saved.mediaType == "image/jpeg")
        #expect(await relay.lastArgs?["mediaType"] == .string("image/jpeg"))

        #expect(throws: StoreError.unsupportedImageFormat("broken.heic")) {
            _ = try normalizePickedAttachmentForUpload(
                data: Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63]),
                name: "broken.heic",
                mediaType: "image/heic"
            )
        }

        let svgBytes = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)
        let normalizedSvg = try normalizePickedAttachmentForUpload(
            data: svgBytes,
            name: "diagram.svg",
            mediaType: "image/svg+xml"
        )
        #expect(normalizedSvg.mediaType == "application/svg+xml")
        #expect(normalizedSvg.data == svgBytes)
    }

    @Test func videoClassificationFormattingAndSliceDecoding() throws {
        let mp4 = Attachment(path: "/att/demo.mp4", name: "demo.mp4", mediaType: "video/mp4")
        let mov = Attachment(path: "/att/clip.mov", name: "clip.mov", mediaType: "video/quicktime")
        let png = Attachment(path: "/att/shot.png", name: "shot.png", mediaType: "image/png")
        #expect(mp4.isVideo)
        #expect(mov.isVideo)
        #expect(!png.isVideo)
        #expect(Attachment.isVideoPath("walkthrough.webm"))
        #expect(!Attachment.isVideoPath("notes.md"))
        #expect(formatVideoDuration(ms: 14_200) == "0:14")
        #expect(formatVideoDuration(ms: 3_725_000) == "1:02:05")

        let sliceJson = """
        {
          "path": "/att/demo.mp4",
          "mediaType": "video/mp4",
          "totalBytes": 1200,
          "offset": 0,
          "bytesBase64": "AAAAFGZ0eXBpc29t",
          "eof": false
        }
        """
        let slice = try JSONDecoder().decode(MediaSliceReply.self, from: Data(sliceJson.utf8))
        #expect(slice.mediaType == "video/mp4")
        #expect(slice.totalBytes == 1200)
        #expect(!slice.eof)
    }
}

private actor CountingMockRelay: RelayTransport {
    var callCount = 0
    var lastArgs: JSONValue?
    nonisolated let updates = AsyncStream<RelayUpdate> { $0.finish() }
    func start() async {}
    func close() async {}
    func reconnectNow() async {}
    func call(host: String, _ name: String, args: JSONValue) async throws -> JSONValue {
        callCount += 1
        lastArgs = args
        if name == "save_attachment" {
            return [
                "path": "/att/IMG_0042.jpg",
                "name": args["name"] ?? "IMG_0042.jpg",
                "mediaType": args["mediaType"] ?? "image/jpeg",
            ]
        }
        return .null
    }
}
