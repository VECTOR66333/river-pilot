import Foundation
import UniformTypeIdentifiers

/// The preview and the system export picker both retain this object. The original
/// disappears from the app's temporary directory when the last user closes it.
public final class AttachmentFile: Sendable, Identifiable {
    public let url: URL
    private let folder: URL

    private init(name: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let clean = leaf.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = clean.isEmpty || clean == "." || clean == ".." ? "Attachment" : clean
        url = folder.appendingPathComponent(safe, isDirectory: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Prefer a selectable, complete text view for small source and data files.
    /// Large documents go through Quick Look instead of a single SwiftUI Text.
    public func text(for attachment: Attachment) async -> String? {
        guard attachment.mediaType.hasPrefix("text/") || [.code, .data, .markdown].contains(attachment.visualCategory)
                || ["CSV", "TSV", "TXT"].contains(attachment.fileKind),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 512 * 1024,
              let data = try? Data(contentsOf: url), !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func image(_ image: HostImage, named name: String) async throws -> AttachmentFile {
        let type = UTType(mimeType: image.mediaType)
        var filename = name
        if let ext = type?.preferredFilenameExtension, UTType(filenameExtension: (name as NSString).pathExtension) != type {
            filename += "." + ext
        }
        if let leaf = filename.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last, leaf.utf8.count > 255 {
            filename = "Image" + (type?.preferredFilenameExtension.map { "." + $0 } ?? "")
        }
        let file = try AttachmentFile(name: filename)
        try image.data.write(to: file.url)
        return file
    }

    private struct Slice: Decodable {
        let path: String
        let totalBytes: Int64
        let offset: Int64
        let bytesBase64: String
        let eof: Bool
        let revision: String
    }

    static func download(_ attachment: Attachment, host: String, cwd: String, relay: any RelayTransport) async throws -> AttachmentFile {
        let file = try AttachmentFile(name: attachment.name)
        guard FileManager.default.createFile(atPath: file.url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let writer = try FileHandle(forWritingTo: file.url)
        defer { try? writer.close() }
        let length = 512 * 1024
        var offset: Int64 = 0
        var identity: (revision: String, size: Int64)?
        while true {
            try Task.checkCancellation()
            let result = try await relay.call(host: host, "read_attachment_slice", args: [
                "path": .string(attachment.path), "cwd": .string(cwd),
                "offset": .number(Double(offset)), "length": .number(Double(length)),
            ])
            try Task.checkCancellation()
            let slice = try result.decode(Slice.self)
            guard slice.totalBytes <= 20 * 1024 * 1024 else { throw StoreError.attachmentTooLarge(attachment.name) }
            // An export must contain one complete revision, even across reconnects.
            let current = (slice.revision, slice.totalBytes)
            if let identity, identity != current { throw CocoaError(.fileReadCorruptFile) }
            identity = current
            guard !slice.revision.isEmpty, slice.path == attachment.path, slice.offset == offset,
                  let chunk = Data(base64Encoded: slice.bytesBase64), chunk.count <= length,
                  !chunk.isEmpty || slice.totalBytes == 0 else { throw CocoaError(.fileReadCorruptFile) }
            offset += Int64(chunk.count)
            guard offset <= slice.totalBytes, slice.eof == (offset == slice.totalBytes) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try writer.write(contentsOf: chunk)
            if slice.eof {
                try writer.close()
                return file
            }
        }
    }
}
