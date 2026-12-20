import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A file attached to a message (`crates/core/src/model.rs`). `path` lives on the owning host.
public struct Attachment: Codable, Hashable, Sendable {
    public var path: String
    public var name: String
    public var mediaType: String

    public init(path: String, name: String, mediaType: String) {
        self.path = path
        self.name = name
        self.mediaType = mediaType
    }

    /// Only raster formats served by `read_image` can open in the inline viewer.
    /// Other image types use a file card and Quick Look on their original bytes.
    public var isImage: Bool {
        guard let mime = mediaType.split(separator: ";", maxSplits: 1).first else { return false }
        return ["image/png", "image/x-png", "image/jpeg", "image/jpg", "image/pjpeg", "image/gif", "image/webp"].contains(
            mime.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// A supported MP4, QuickTime MOV, or WebM video attachment.
    public var isVideo: Bool {
        let clean = mediaType.split(separator: ";", maxSplits: 1).first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? ""
        return ["video/mp4", "video/quicktime", "video/webm", "video/x-m4v"].contains(clean)
    }

    public static func isVideoPath(_ path: String) -> Bool {
        ["mp4", "m4v", "mov", "webm"].contains(extensionOf(path))
    }

    public var fileKind: String {
        let ext = Self.extensionOf(name)
        if !ext.isEmpty, ext.count <= 8, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return ext.uppercased()
        }
        let cleanMime = mediaType.split(separator: ";", maxSplits: 1).first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? ""
        return Self.mimeKinds[cleanMime] ?? "FILE"
    }

    public var visualCategory: AttachmentFileCategory {
        classifyAttachmentFile(name: name, mediaType: mediaType)
    }

    public var tabularDelimiter: Character {
        let ext = Self.extensionOf(name)
        let mime = mediaType.lowercased()
        return (ext == "tsv" || mime.contains("tab-separated-values")) ? "\t" : ","
    }

    fileprivate static func extensionOf(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? trimmed
        guard let dot = base.lastIndex(of: "."), dot > base.startIndex else { return "" }
        let after = base.index(after: dot)
        guard after < base.endIndex else { return "" }
        return String(base[after...]).lowercased()
    }

    private static let mimeKinds: [String: String] = [
        "application/pdf": "PDF",
        "application/json": "JSON",
        "application/zip": "ZIP",
        "application/gzip": "GZ",
        "text/markdown": "MD",
        "text/csv": "CSV",
        "text/tab-separated-values": "TSV",
        "text/plain": "TXT",
        "image/png": "PNG",
        "image/jpeg": "JPEG",
        "image/gif": "GIF",
        "image/webp": "WEBP",
        "image/svg+xml": "SVG",
        "application/svg+xml": "SVG",
        "video/mp4": "MP4",
        "video/x-m4v": "MP4",
        "video/quicktime": "MOV",
        "video/webm": "WEBM",
    ]
}

public struct HostImage: Sendable, Equatable {
    public let mediaType: String
    public let data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }

    // Avoid re-encoding a multi-megabyte data URL as JSON on the store's main actor.
    static func decode(_ result: JSONValue) async throws -> HostImage {
        try Task.checkCancellation()
        guard result["path"]?.stringValue != nil, let url = result["url"]?.stringValue,
              let decoded = AttachmentPreviewReply.decodeDataUrl(url) else { throw CocoaError(.coderReadCorrupt) }
        return HostImage(mediaType: decoded.mime, data: decoded.data)
    }
}

public enum AttachmentFileCategory: String, Hashable, Sendable {
    case pdf
    case markdown
    case code
    case data
    case spreadsheet
    case archive
    case media
    case other
}

public struct TabularPreview: Equatable, Hashable, Sendable {
    public let headers: [String]
    public let rows: [[String]]

    public init(headers: [String], rows: [[String]]) {
        self.headers = headers
        self.rows = rows
    }
}

public enum AttachmentFilePreview: Equatable, Hashable, Sendable {
    case image(mediaType: String, data: Data, size: Int64?, etag: String?)
    case text(text: String, size: Int64?, etag: String?)
    case binary(size: Int64, etag: String?)
    case unchanged(etag: String?)
}

public struct MediaSliceReply: Codable, Hashable, Sendable {
    public var path: String
    public var mediaType: String
    public var totalBytes: Int64
    public var offset: Int64
    public var bytesBase64: String
    public var eof: Bool
}

struct AttachmentPreviewReply: Codable {
    var kind: String?
    var path: String?
    var url: String?
    var text: String?
    var size: Int64?
    var etag: String?
    var unchanged: Bool?

    fileprivate static func decodeDataUrl(_ rawUrl: String) -> (mime: String, data: Data)? {
        guard let comma = rawUrl.firstIndex(of: ",") else { return nil }
        let header = String(rawUrl[..<comma])
        guard header.hasPrefix("data:"), header.hasSuffix(";base64") else { return nil }
        let mime = String(header.dropFirst("data:".count).dropLast(";base64".count))
        let body = String(rawUrl[rawUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: body) else { return nil }
        return (mime, data)
    }

    func toPreview() -> AttachmentFilePreview? {
        if unchanged == true {
            return .unchanged(etag: etag)
        }
        switch kind {
        case "image":
            guard let url, let decoded = Self.decodeDataUrl(url) else { return nil }
            return .image(mediaType: decoded.mime, data: decoded.data, size: size, etag: etag)
        case "text":
            guard let text else { return nil }
            return .text(text: text, size: size, etag: etag)
        case "binary":
            guard let size else { return nil }
            return .binary(size: size, etag: etag)
        default:
            return nil
        }
    }
}

private let previewHeadBytes = 8192
private let maxPreviewLines = 20
private let maxPreviewLineChars = 120

private let codeExtensions: Set<String> = [
    "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "swift", "kt", "kts", "java",
    "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "cs", "rb", "php", "sh", "bash", "zsh", "fish",
    "ps1", "bat", "html", "htm", "svg", "css", "scss", "less", "vue", "svelte", "dart", "lua", "zig",
    "scala", "ex", "exs", "erl", "clj", "hs", "nim", "r", "m", "mm",
]

private let codeFilenames: Set<String> = ["dockerfile", "makefile", "justfile", "cmakelists.txt"]

private let dataExtensions: Set<String> = [
    "json", "jsonl", "ndjson", "yaml", "yml", "toml", "xml", "plist", "ini", "cfg", "conf",
    "env", "properties", "gradle", "sql", "proto", "graphql", "gql", "tf", "tfvars", "lock",
]

private let spreadsheetExtensions: Set<String> = ["csv", "tsv", "xlsx", "xls", "ods", "parquet"]

private let archiveExtensions: Set<String> = [
    "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "dmg", "iso", "whl", "jar",
]

private let mediaExtensions: Set<String> = [
    "mp3", "wav", "ogg", "flac", "m4a", "aac", "mp4", "mov", "webm", "mkv", "avi",
]

public func classifyAttachmentFile(name: String, mediaType: String) -> AttachmentFileCategory {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let lowerName = (trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? trimmed).lowercased()
    let ext = Attachment.extensionOf(name)
    let mime = mediaType.lowercased()
    if ext == "pdf" || mime == "application/pdf" { return .pdf }
    if ext == "md" || ext == "mdx" || ext == "markdown" || mime == "text/markdown" { return .markdown }
    if spreadsheetExtensions.contains(ext) || mime == "text/csv" || mime == "text/tab-separated-values" {
        return .spreadsheet
    }
    if archiveExtensions.contains(ext) || mime.contains("zip") || mime.contains("tar") || mime.contains("compressed") {
        return .archive
    }
    if mediaExtensions.contains(ext) || mime.hasPrefix("audio/") || mime.hasPrefix("video/") {
        return .media
    }
    if dataExtensions.contains(ext) || mime.contains("json") || mime.contains("yaml") || mime.contains("xml") {
        return .data
    }
    if codeExtensions.contains(ext) || codeFilenames.contains(lowerName) {
        return .code
    }
    return .other
}

public func parseTabularPreview(
    _ text: String,
    delimiter: Character = ",",
    maxRows: Int = 5,
    maxCols: Int = 4
) -> TabularPreview? {
    let lines = text
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        .prefix(maxRows + 1)
    guard !lines.isEmpty else { return nil }
    let parsed = lines.map { parseDelimitedLine($0, delimiter: delimiter, maxCols: maxCols) }
    let colCount = min(maxCols, parsed.map(\.count).max() ?? 0)
    guard colCount > 0 else { return nil }
    func pad(_ row: [String]) -> [String] {
        (0..<colCount).map { idx in idx < row.count ? row[idx] : "" }
    }
    return TabularPreview(headers: pad(parsed[0]), rows: parsed.dropFirst().map(pad))
}

private func parseDelimitedLine(_ line: String, delimiter: Character, maxCols: Int) -> [String] {
    var cells: [String] = []
    cells.reserveCapacity(maxCols)
    var current = ""
    var inQuotes = false
    let chars = Array(line)
    var i = 0
    while i < chars.count {
        let ch = chars[i]
        if inQuotes {
            if ch == "\"" {
                if i + 1 < chars.count, chars[i + 1] == "\"" {
                    current.append("\"")
                    i += 2
                    continue
                }
                inQuotes = false
                i += 1
                continue
            }
            current.append(ch)
            i += 1
            continue
        }
        if ch == "\"", current.isEmpty {
            inQuotes = true
            i += 1
            continue
        }
        if ch == delimiter {
            cells.append(current.trimmingCharacters(in: .whitespaces))
            current = ""
            if cells.count >= maxCols { return cells }
            i += 1
            continue
        }
        current.append(ch)
        i += 1
    }
    if cells.count < maxCols {
        cells.append(current.trimmingCharacters(in: .whitespaces))
    }
    return cells
}

public func formatAttachmentSize(_ bytes: Int64) -> String {
    if bytes <= 0 { return "0 B" }
    if bytes < 1024 { return "\(bytes) B" }
    let units = ["KB", "MB", "GB"]
    var value = Double(bytes) / 1024.0
    var unitIdx = 0
    while value >= 1024.0, unitIdx < units.count - 1 {
        value /= 1024.0
        unitIdx += 1
    }
    if value >= 10.0 {
        return "\(Int(value.rounded())) \(units[unitIdx])"
    }
    return String(format: "%.1f %@", locale: Locale(identifier: "en_US_POSIX"), value, units[unitIdx])
}

/// Reads at most `limit` bytes from `url`, refusing oversized files via metadata or bounded
/// `FileHandle.read(upToCount: limit + 1)` before materializing the whole file in memory.
public func readBoundedAttachmentData(
    from url: URL,
    name: String,
    limit: Int = ThreadStore.attachmentLimit
) throws -> Data {
    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
        throw StoreError.attachmentTooLarge(name)
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    if data.count > limit {
        throw StoreError.attachmentTooLarge(name)
    }
    return data
}

private let rasterConvertibleExtensions: Set<String> = [
    "heic", "heif", "avif", "tiff", "tif", "bmp", "icns",
]

private func nativeModelImageMime(_ bytes: Data) -> (mime: String, ext: String)? {
    let head = [UInt8](bytes.prefix(12))
    if head.count >= 8, head[0...7] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
        return ("image/png", "png")
    }
    if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF {
        return ("image/jpeg", "jpg")
    }
    if head.count >= 6,
       head[0...5] == [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]
       || head[0...5] == [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]
    {
        return ("image/gif", "gif")
    }
    if head.count >= 12,
       head[0...3] == [0x52, 0x49, 0x46, 0x46],
       head[8...11] == [0x57, 0x45, 0x42, 0x50]
    {
        return ("image/webp", "webp")
    }
    return nil
}

private func isIsoBmffHeifMagic(_ bytes: Data) -> Bool {
    let head = [UInt8](bytes.prefix(12))
    guard head.count >= 12, head[4...7] == [0x66, 0x74, 0x79, 0x70] else { return false }
    let brand = String(decoding: head[8...11], as: UTF8.self)
    return ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis"].contains(brand)
}

private func replaceFileExtension(_ name: String, with newExt: String) -> String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallback = trimmed.isEmpty ? "Image" : trimmed
    if let dot = fallback.lastIndex(of: "."), dot > fallback.startIndex {
        return "\(fallback[..<dot]).\(newExt)"
    }
    return "\(fallback).\(newExt)"
}

/// Ensures raster image uploads use one of the model-supported wire formats
/// (`image/png`, `image/jpeg`, `image/gif`, `image/webp`), transcoding
/// HEIC/HEIF/TIFF/BMP photos to bounded JPEG (or rejecting corrupt/untranscodable
/// raster images explicitly instead of uploading unsupported image bytes).
public func normalizePickedAttachmentForUpload(
    data: Data,
    name: String,
    mediaType: String,
    limit: Int = ThreadStore.attachmentLimit
) throws -> (data: Data, name: String, mediaType: String) {
    let ext = Attachment.extensionOf(name)
    let cleanMime = mediaType.split(separator: ";", maxSplits: 1).first.map {
        $0.trimmingCharacters(in: .whitespaces).lowercased()
    } ?? ""

    if cleanMime == "image/svg+xml" || cleanMime == "application/svg+xml" || ext == "svg" {
        guard data.count <= limit else { throw StoreError.attachmentTooLarge(name) }
        // Stage SVGs as XML documents (`application/svg+xml`) rather than `image/*` so older
        // daemons route them through regular-file staging instead of raster `InputImage` blocks.
        return (data, name, "application/svg+xml")
    }

    if let supported = nativeModelImageMime(data) {
        guard data.count <= limit else { throw StoreError.attachmentTooLarge(name) }
        return (data, name, supported.mime)
    }

    let isRasterCandidate = cleanMime.hasPrefix("image/")
        || rasterConvertibleExtensions.contains(ext)
        || isIsoBmffHeifMagic(data)
    guard isRasterCandidate else {
        guard data.count <= limit else { throw StoreError.attachmentTooLarge(name) }
        return (data, name, mediaType)
    }

    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
        throw StoreError.unsupportedImageFormat(name)
    }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 4096,
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
        throw StoreError.unsupportedImageFormat(name)
    }

    for quality in [0.88, 0.72, 0.55] {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            break
        }
        CGImageDestinationAddImage(
            dest,
            cgImage,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        if CGImageDestinationFinalize(dest) {
            let converted = out as Data
            if converted.count <= limit {
                return (converted, replaceFileExtension(name, with: "jpg"), "image/jpeg")
            }
        }
    }
    throw StoreError.attachmentTooLarge(name)
}

/// Extracts a bounded local preview from newly picked file data without waiting for the host:
/// text/code/CSV files yield their opening lines, binaries record their byte count, and PDFs
/// return `nil` so the host can supply a rendered first-page thumbnail when supported.
public func extractLocalAttachmentPreview(_ data: Data, totalSize: Int64? = nil) -> AttachmentFilePreview? {
    let size = totalSize ?? Int64(data.count)
    let head = [UInt8](data.prefix(previewHeadBytes))
    if head.count >= 5, head[0] == 0x25, head[1] == 0x50, head[2] == 0x44, head[3] == 0x46, head[4] == 0x2D {
        return nil
    }
    if head.contains(0) {
        return .binary(size: size, etag: nil)
    }
    let truncatedAtLimit = head.count == previewHeadBytes
    let start = (head.count >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF) ? 3 : 0
    let end = truncatedAtLimit ? trimIncompleteUtf8End(head, start: start, end: head.count) : head.count
    guard let decoded = String(bytes: head[start..<end], encoding: .utf8),
          let snippet = normalizeSnippet(decoded)
    else {
        return .binary(size: size, etag: nil)
    }
    return .text(text: snippet, size: size, etag: nil)
}

public func formatVideoDuration(ms: Int64) -> String {
    let totalSecs = max(0, Int((Double(ms) / 1000.0).rounded()))
    let hours = totalSecs / 3600
    let mins = (totalSecs % 3600) / 60
    let secs = totalSecs % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%d:%02d", mins, secs)
}

public struct PreparedPickedVideo: Sendable {
    public let data: Data
    public let name: String
    public let mediaType: String
    public let posterJpeg: Data?
    public let durationMs: Int64?
    public let width: Int?
    public let height: Int?
}

private func sniffSupportedVideoMime(_ head: Data) -> String? {
    let bytes = [UInt8](head.prefix(96))
    if bytes.count >= 12, bytes[4...7] == [0x66, 0x74, 0x79, 0x70] {
        let brand = String(decoding: bytes[8...11], as: UTF8.self)
        if brand == "qt  " { return "video/quicktime" }
        if ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis"].contains(brand) {
            return nil
        }
        return "video/mp4"
    }
    if bytes.count >= 16, bytes[0...3] == [0x1A, 0x45, 0xDF, 0xA3] {
        if String(decoding: bytes, as: UTF8.self).contains("webm") {
            return "video/webm"
        }
    }
    return nil
}

public struct LocalVideoPoster: Sendable {
    public let posterJpeg: Data?
    public let durationMs: Int64?
    public let width: Int?
    public let height: Int?
}

public func extractLocalVideoPoster(from url: URL) async -> LocalVideoPoster {
    let asset = AVURLAsset(url: url)
    var durationMs: Int64?
    if let cmDuration = try? await asset.load(.duration), cmDuration.isNumeric, cmDuration.seconds > 0 {
        durationMs = Int64((cmDuration.seconds * 1000.0).rounded())
    }
    var posterJpeg: Data?
    var width: Int?
    var height: Int?
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 640, height: 640)
    if let cgImg = try? generator.copyCGImage(at: .zero, actualTime: nil) {
        width = cgImg.width
        height = cgImg.height
        let out = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(
                dest,
                cgImg,
                [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
            )
            if CGImageDestinationFinalize(dest) {
                posterJpeg = out as Data
            }
        }
    }
    return LocalVideoPoster(
        posterJpeg: posterJpeg,
        durationMs: durationMs,
        width: width,
        height: height
    )
}

/// Prepares a picked video URL for upload within `limit` (`8 MiB` by default):
/// extracts a rotation-aware poster JPEG + duration via `AVFoundation`, keeps already-small
/// MP4/MOV/WebM clips untouched, and compresses larger clips on-device to H.264 `.mp4` via
/// `AVAssetExportSession` (throwing `StoreError.attachmentTooLarge` if still over `limit`).
public func preparePickedVideoForUpload(
    from url: URL,
    name: String,
    limit: Int = ThreadStore.attachmentLimit
) async throws -> PreparedPickedVideo {
    let maxSourceBytes = 256 * 1024 * 1024
    let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    if values?.isRegularFile == false {
        throw CocoaError(.fileReadUnknown)
    }
    let rawSize = values?.fileSize ?? 0
    if rawSize > maxSourceBytes {
        throw StoreError.attachmentTooLarge(name)
    }

    let localPoster = await extractLocalVideoPoster(from: url)
    let posterJpeg = localPoster.posterJpeg
    let durationMs = localPoster.durationMs
    let width = localPoster.width
    let height = localPoster.height
    let asset = AVURLAsset(url: url)

    if let handle = try? FileHandle(forReadingFrom: url) {
        let head = (try? handle.read(upToCount: 96)) ?? Data()
        try? handle.close()
        if let sniffed = sniffSupportedVideoMime(head),
           let direct = try? readBoundedAttachmentData(from: url, name: name, limit: limit)
        {
            return PreparedPickedVideo(
                data: direct,
                name: name,
                mediaType: sniffed,
                posterJpeg: posterJpeg,
                durationMs: durationMs,
                width: width,
                height: height
            )
        }
    }

    let presets = [AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]
    for preset in presets {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
        let outUrl = FileManager.default.temporaryDirectory
            .appendingPathComponent("river-pilot-upload-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: outUrl) }
        session.shouldOptimizeForNetworkUse = true
        do {
            if #available(iOS 18.0, macOS 15.0, *) {
                try await session.export(to: outUrl, as: .mp4)
            } else {
                session.outputURL = outUrl
                session.outputFileType = .mp4
                await withCheckedContinuation { continuation in
                    session.exportAsynchronously {
                        continuation.resume()
                    }
                }
                guard session.status == .completed else { continue }
            }
            if let exported = try? readBoundedAttachmentData(from: outUrl, name: name, limit: limit) {
                return PreparedPickedVideo(
                    data: exported,
                    name: replaceFileExtension(name, with: "mp4"),
                    mediaType: "video/mp4",
                    posterJpeg: posterJpeg,
                    durationMs: durationMs,
                    width: width,
                    height: height
                )
            }
        } catch {
            continue
        }
    }

    throw StoreError.attachmentTooLarge(name)
}

private func trimIncompleteUtf8End(_ bytes: [UInt8], start: Int, end: Int) -> Int {
    if end <= start { return start }
    var i = end - 1
    let minIdx = max(start, end - 4)
    while i >= minIdx, (bytes[i] & 0xC0) == 0x80 {
        i -= 1
    }
    if i < minIdx { return end }
    let lead = bytes[i]
    if lead < 0x80 { return end }
    let needed: Int
    if (lead & 0xE0) == 0xC0 {
        needed = 2
    } else if (lead & 0xF0) == 0xE0 {
        needed = 3
    } else if (lead & 0xF8) == 0xF0 {
        needed = 4
    } else {
        needed = 1
    }
    return (end - i < needed) ? i : end
}

private func normalizeSnippet(_ raw: String) -> String? {
    var total = 0
    var controls = 0
    for scalar in raw.unicodeScalars {
        total += 1
        let v = scalar.value
        if (v < 0x20 || v == 0x7F), v != 0x0A, v != 0x0D, v != 0x09, v != 0x0C {
            controls += 1
        }
    }
    if total > 0, controls * 50 > total {
        return nil
    }
    let lines = raw
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
    var out: [String] = []
    var started = false
    var prevBlank = false
    for line in lines {
        let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
        if !started, blank { continue }
        started = true
        if blank, prevBlank { continue }
        prevBlank = blank
        out.append(String(line.prefix(maxPreviewLineChars)))
        if out.count == maxPreviewLines { break }
    }
    while let last = out.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
        out.removeLast()
    }
    return out.joined(separator: "\n")
}
