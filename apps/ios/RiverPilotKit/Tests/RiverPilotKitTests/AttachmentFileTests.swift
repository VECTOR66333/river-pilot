import Foundation
@testable import RiverPilotKit
import Testing
import UniformTypeIdentifiers

private actor FileRelay: RelayTransport {
    nonisolated let updates = AsyncStream<RelayUpdate> { $0.finish() }
    var requests: [JSONValue] = []
    var replies: [JSONValue]
    init(_ replies: [JSONValue]) { self.replies = replies }
    func start() async {}
    func close() async {}
    func reconnectNow() async {}
    func call(host: String, _ name: String, args: JSONValue) throws -> JSONValue {
        requests.append(args)
        #expect(host == "mac")
        #expect(name == "read_attachment_slice")
        guard !replies.isEmpty else { throw CocoaError(.fileReadUnknown) }
        return replies.removeFirst()
    }
}

struct AttachmentFileTests {
    private let file = Attachment(path: "/old/original.pdf", name: #"..\files/report.pdf"#, mediaType: "application/pdf")
    private func slice(_ offset: Int, _ bytes: [UInt8], total: Int = 4, revision: String = "v1", path: String = "/old/original.pdf", eof: Bool) -> JSONValue {
        ["offset": .number(Double(offset)), "totalBytes": .number(Double(total)), "path": .string(path),
         "revision": .string(revision), "bytesBase64": .string(Data(bytes).base64EncodedString()), "eof": .bool(eof)]
    }

    @Test func keepsOriginalBytesAndNameOnlyForTheLifetimeOfThePreview() async throws {
        let relay = FileRelay([slice(0, [0, 255], eof: false), slice(2, [2, 3], eof: true)])
        var original: AttachmentFile? = try await .download(file, host: "mac", cwd: "/repo", relay: relay)
        let url = try #require(original?.url)
        #expect(url.lastPathComponent == "report.pdf")
        #expect(try Data(contentsOf: url) == Data([0, 255, 2, 3]))
        let requests = await relay.requests
        #expect(requests.map { $0["offset"] } == [.number(0), .number(2)])
        #expect(requests.allSatisfy { $0["path"] == .string(file.path) && $0["cwd"] == .string("/repo") })
        original = nil
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    @Test func previewUsesTheWholeCSVAndKeepsTheOriginalBytes() async throws {
        let csv = Attachment(path: file.path, name: "metrics.csv", mediaType: "text/csv")
        let text = (0..<500).map { "\($0),résumé\r\n" }.joined()
        let bytes = Array(text.utf8)
        let relay = FileRelay([slice(0, bytes, total: bytes.count, eof: true)])
        let original = try await AttachmentFile.download(csv, host: "mac", cwd: "", relay: relay)
        #expect(await original.text(for: csv) == text)
        #expect(try Data(contentsOf: original.url) == Data(bytes))
        #expect(await original.text(for: file) == nil)
    }

    @Test func acceptsEmptyFilesButRejectsIncompleteMixedOrOversizedTransfers() async throws {
        let empty = try await AttachmentFile.download(file, host: "mac", cwd: "", relay: FileRelay([slice(0, [], total: 0, eof: true)]))
        #expect(try Data(contentsOf: empty.url).isEmpty)
        let start = slice(0, [1, 2], eof: false)
        for sequence in [
            [start, slice(2, [3, 4], revision: "v2", eof: true)],
            [start, slice(2, [3, 4], path: "/new/second.pdf", eof: true)],
            [slice(0, [1, 2, 3, 4], path: "/other.pdf", eof: true)],
            [start, slice(2, [3], total: 3, eof: true)],
            [start, slice(1, [3, 4], eof: true)],
            [start, slice(2, [], eof: false)],
            [slice(0, [1], eof: true)], [slice(0, [1, 2, 3, 4], eof: false)],
            [slice(0, [1], total: 20 * 1024 * 1024 + 1, eof: false)],
        ] {
            let relay = FileRelay(sequence)
            await #expect(throws: (any Error).self) { try await AttachmentFile.download(file, host: "mac", cwd: "", relay: relay) }
            #expect(await relay.requests.count == sequence.count)
        }
    }

    @MainActor @Test func olderComputersDoNotReceiveTheNewCall() async throws {
        let relay = FileRelay([])
        let store = ThreadStore(relay: relay)
        let unavailable = try await store.downloadAttachment(host: "mac", attachment: file, cwd: "")
        #expect(unavailable == nil)
        #expect(await relay.requests.isEmpty)
        let old = try JSONDecoder().decode(Capabilities.self, from: Data(#"{"attachmentPreviews":true}"#.utf8))
        #expect(old.attachmentPreviews == true && old.attachmentSlices == nil)
    }

    @Test func unsupportedInlineImagesUseDocumentCards() {
        for type in ["image/heic", "image/tiff", "image/bmp", "image/svg+xml"] {
            #expect(!Attachment(path: file.path, name: "sample", mediaType: type).isImage)
        }
        for type in ["image/png", "image/x-png", "image/jpeg", "image/jpg", "image/pjpeg", "image/gif", "image/webp", "Image/JPEG; charset=binary"] {
            #expect(Attachment(path: file.path, name: "sample", mediaType: type).isImage)
        }
    }

    @Test func preservesOriginalImageEncodingAndVideoFileName() async throws {
        let bytes = Data([0xff, 0xd8, 0xff, 0x00, 0x5c])
        let image = try await AttachmentFile.image(HostImage(mediaType: "image/jpeg", data: bytes), named: "Photo")
        #expect(image.url.deletingPathExtension().lastPathComponent == "Photo")
        #expect(UTType(filenameExtension: image.url.pathExtension) == .jpeg)
        #expect(try Data(contentsOf: image.url) == bytes)
        let long = try await AttachmentFile.image(HostImage(mediaType: "image/jpeg", data: bytes), named: String(repeating: "é", count: 150))
        #expect(UTType(filenameExtension: long.url.pathExtension) == .jpeg)
        #expect(try Data(contentsOf: long.url) == bytes)
        let attachment = Attachment(path: file.path, name: "film.mov", mediaType: "video/quicktime")
        let relay = FileRelay([slice(0, Array(bytes), total: bytes.count, eof: true)])
        let video = try await AttachmentFile.download(attachment, host: "mac", cwd: "", relay: relay)
        #expect(video.url.lastPathComponent == "film.mov")
        #expect(try Data(contentsOf: video.url) == bytes)
    }
}
