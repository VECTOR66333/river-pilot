import AVKit
import PhotosUI
import QuickLook
import RiverPilotKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AttachmentSource: Equatable {
    let store: ThreadStore
    let host: String
    let cwd: String?

    static func == (lhs: AttachmentSource, rhs: AttachmentSource) -> Bool {
        lhs.store === rhs.store && lhs.host == rhs.host && lhs.cwd == rhs.cwd
    }

    func reads(_ path: String) -> Bool {
        cwd?.isEmpty == false || path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")
            || MarkdownParser.isWindowsDrivePath(path)
    }

    @MainActor
    func loadPicture(
        _ path: String, refresh: Bool = false, initial: ChatPicture? = nil, onOriginal: ((HostImage) -> Void)? = nil
    ) async throws -> ChatPicture? {
        guard reads(path) else { return nil }
        if !refresh {
            // An animated thumbnail carries the original, but a mutable path
            // must still be read again when the viewer requests a refresh.
            if let initial, initial.animation != nil { return initial }
            if let cached = AttachmentPreviewCache.image(host: host, cwd: cwd, path: path) { return cached }
        }
        let remote = try await store.readImage(host: host, path: path, cwd: cwd ?? "")
        try Task.checkCancellation()
        onOriginal?(remote)
        let image = await Task.detached(priority: .userInitiated) { ChatPicture(data: remote.data, original: true) }.value
        try Task.checkCancellation()
        if let image { AttachmentPreviewCache.storeImage(image, host: host, cwd: cwd, path: path) }
        return image
    }

    // A reference can point at a file rewritten since the last opening.
    func referencedPicture(_ path: String) async -> ChatPicture? {
        guard reads(path), !Task.isCancelled else { return nil }
        if store.host(host)?.online != false, let fresh = try? await loadPicture(path, refresh: true) {
            return fresh
        }
        return AttachmentPreviewCache.image(host: host, cwd: cwd, path: path)
    }

    // The tile may still be loading when the lightbox opens. Don't retry the
    // same failed original or wait for unrelated transcript thumbnails.
    func fallbackPreview(_ path: String) async throws -> ChatPicture? {
        guard reads(path) else { return nil }
        try Task.checkCancellation()
        if let cached = AttachmentPreviewCache.cachedThumbnail(host: host, cwd: cwd, path: path) { return cached }
        guard case .image(_, let data, _, let tag) = try await store.readAttachmentPreview(
            host: host, path: path, cwd: cwd ?? "") else { return nil }
        try Task.checkCancellation()
        return try await cacheThumbnail(data, path: path, original: false, etag: tag)
    }

    // The transcript is an eager VStack. Serialize automatic reads, but never make a
    // user opening a lightbox wait behind them. A cancelled waiter skips the host call.
    private static let thumbnailReads = AsyncMutex()

    static func mayAnimate(_ path: String, mediaType: String? = nil) -> Bool {
        let mime = mediaType?.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased()
        return mime == "image/gif" || mime == "image/webp" || ["gif", "webp"].contains((path as NSString).pathExtension.lowercased())
    }

    @MainActor
    func thumbnail(_ path: String, mediaType: String? = nil) async throws -> ChatPicture? {
        guard reads(path) else { return nil }
        return try await Self.thumbnailReads.withLock {
            try Task.checkCancellation()
            // Host thumbnails flatten GIFs and WebP. Try the original first, but
            // leave the preview path available if the original is unavailable.
            let originalFirst = Self.mayAnimate(path, mediaType: mediaType)
            if originalFirst {
                if let remote = try? await store.readImage(host: host, path: path, cwd: cwd ?? "") {
                    try Task.checkCancellation()
                    if let picture = try await cacheThumbnail(remote.data, path: path, original: true) { return picture }
                }
                try Task.checkCancellation()
                if let cached = AttachmentPreviewCache.cachedThumbnail(host: host, cwd: cwd, path: path) { return cached }
            }
            let existing = AttachmentPreviewCache.filePreview(host: host, cwd: cwd, path: path)
            let preview = try? await store.readAttachmentPreview(
                host: host, path: path, cwd: cwd ?? "", known: existing?.etag)
            try Task.checkCancellation()
            switch preview {
            case .unchanged where existing != nil:
                if case .pageImage(let image, _) = existing?.shown { return image }
                return nil
            case .image(_, let data, _, let tag):
                return try await cacheThumbnail(data, path: path, original: false, etag: tag)
            default:
                // Older hosts and captured Markdown images may only support read_image.
                guard !originalFirst else { return nil }
                let bytes = try await store.readImage(host: host, path: path, cwd: cwd ?? "").data
                try Task.checkCancellation()
                return try await cacheThumbnail(bytes, path: path, original: true)
            }
        }
    }

    private func cacheThumbnail(_ bytes: Data, path: String, original: Bool, etag: String? = nil) async throws -> ChatPicture? {
        let image = await Task.detached(priority: .userInitiated) {
            ChatPicture(data: bytes, original: original, maxPixelSize: 640)
        }.value
        try Task.checkCancellation()
        if let image {
            AttachmentPreviewCache.storeFilePreview(.pageImage(image, nil), etag: etag, host: host, cwd: cwd, path: path)
        }
        return image
    }

    @MainActor
    func remainingFiles(_ attachments: [Attachment], in text: String) -> [Attachment] {
        guard !attachments.isEmpty else { return [] }
        let blocks = MarkdownCache.blocks(text)
        return attachments.filter { attachment in
            !attachment.isImage || !reads(attachment.path) || !blocks.contains { $0.showsPicture(at: attachment.path) }
        }
    }
}

extension EnvironmentValues {
    @Entry var attachmentSource: AttachmentSource?
    @Entry var pictureStreaming = false
}

nonisolated final class ChatPicture: Sendable {
    let poster: UIImage
    let animation: PictureFrames.Animation?

    init(_ poster: UIImage) {
        self.poster = poster
        self.animation = nil
    }

    init?(data: Data, original: Bool = false, maxPixelSize: Int = 2048) {
        guard let frames = PictureFrames(data: data, maxPixelSize: maxPixelSize) else { return nil }
        poster = UIImage(cgImage: frames.poster)
        // A preview must never stand in for the original when saving to Files.
        animation = original ? frames.animation : nil
    }

    var cost: Int {
        Int(poster.size.width * poster.scale * poster.size.height * poster.scale * 4) + (animation?.original.data.count ?? 0)
    }
}

@MainActor
enum AttachmentPreviewCache {
    fileprivate final class PreviewBox {
        let shown: ShownFilePreview
        let etag: String?
        init(shown: ShownFilePreview, etag: String?) {
            self.shown = shown
            self.etag = etag
        }
    }

    enum ShownFilePreview {
        case pageImage(ChatPicture, Int64?)
        case video(poster: UIImage?, durationMs: Int64?, width: Int?, height: Int?, size: Int64)
        case text(String, Int64?)
        case binary(Int64)
    }

    private static let images: NSCache<NSString, ChatPicture> = {
        let cache = NSCache<NSString, ChatPicture>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private static let previews: NSCache<NSString, PreviewBox> = {
        let cache = NSCache<NSString, PreviewBox>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func image(host: String, cwd: String?, path: String) -> ChatPicture? {
        let exact = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        if let hit = images.object(forKey: exact) { return hit }
        let fallback = "\(host)\n\n\(path)" as NSString
        return images.object(forKey: fallback)
    }

    static func storeImage(_ image: ChatPicture, host: String, cwd: String?, path: String) {
        let key = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        images.setObject(image, forKey: key, cost: max(image.cost, 1))
    }

    fileprivate static func filePreview(host: String, cwd: String?, path: String) -> PreviewBox? {
        let exact = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        if let hit = previews.object(forKey: exact) { return hit }
        let fallback = "\(host)\n\n\(path)" as NSString
        return previews.object(forKey: fallback)
    }

    static func cachedThumbnail(host: String, cwd: String?, path: String) -> ChatPicture? {
        if case .pageImage(let image, _) = filePreview(host: host, cwd: cwd, path: path)?.shown { return image }
        return image(host: host, cwd: cwd, path: path)
    }

    static func storeFilePreview(_ shown: ShownFilePreview, etag: String?, host: String, cwd: String?, path: String) {
        let cost: Int
        switch shown {
        case .pageImage(let img, _):
            cost = img.cost
        case .video(let poster, _, _, _, _):
            cost = poster.map { Int($0.size.width * $0.scale * $0.size.height * $0.scale * 4) } ?? 128
        case .text(let text, _):
            cost = text.utf8.count + 64
        case .binary:
            cost = 64
        }
        let key = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        previews.setObject(PreviewBox(shown: shown, etag: etag), forKey: key, cost: max(cost, 1))
    }

    static func primePickedAttachment(host: String, attachment: Attachment, data: Data) {
        if attachment.isImage {
            if let img = ChatPicture(data: data, original: true) {
                storeImage(img, host: host, cwd: nil, path: attachment.path)
            }
            return
        }
        guard let local = extractLocalAttachmentPreview(data) else { return }
        switch local {
        case .text(let text, let size, _):
            storeFilePreview(.text(text, size), etag: nil, host: host, cwd: nil, path: attachment.path)
        case .binary(let size, _):
            storeFilePreview(.binary(size), etag: nil, host: host, cwd: nil, path: attachment.path)
        case .image, .unchanged:
            break
        }
    }

    static func primePickedVideo(host: String, attachment: Attachment, prepared: PreparedPickedVideo) {
        let poster = prepared.posterJpeg.flatMap { decodeDownsampledImage($0, maxPixelSize: 640) }
        storeFilePreview(
            .video(
                poster: poster,
                durationMs: prepared.durationMs,
                width: prepared.width,
                height: prepared.height,
                size: Int64(prepared.data.count)
            ),
            etag: nil,
            host: host,
            cwd: nil,
            path: attachment.path
        )
    }
}

nonisolated func decodeDownsampledImage(_ data: Data, maxPixelSize: Int = 2048) -> UIImage? {
    ChatPicture(data: data, maxPixelSize: maxPixelSize)?.poster ?? UIImage(data: data)
}

struct PictureSurface<Content: View>: View {
    let picture: ChatPicture
    let maxPixelSize: Int
    var playing = true
    let content: (UIImage) -> Content
    @Environment(\.scenePhase) private var phase
    @State private var frame: UIImage?

    var body: some View {
        let active = playing && phase == .active && picture.animation != nil
        content(active ? frame ?? picture.poster : picture.poster)
            .task(id: active ? ObjectIdentifier(picture) : nil) {
                frame = nil
                guard active, let animation = picture.animation else { return }
                try? await animation.play(maxPixelSize: maxPixelSize) { next in
                    if !Task.isCancelled { frame = UIImage(cgImage: next) }
                }
            }
    }
}

/// Files follow the alignment of their message, including when the row wraps.
private struct AttachmentFlowLayout: Layout {
    let received: Bool
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrangeRows(maxWidth: maxWidth, subviews: subviews)
        let height = rows.enumerated().reduce(CGFloat(0)) { acc, pair in
            let rowHeight = pair.element.map(\.size.height).max() ?? 0
            return acc + rowHeight + (pair.offset > 0 ? spacing : 0)
        }
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = proposed
        } else {
            width = rows.map { rowWidth($0) }.max() ?? 0
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrangeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let height = row.map(\.size.height).max() ?? 0
            var x = received ? bounds.minX : bounds.maxX - rowWidth(row)
            for item in row {
                item.subview.place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += height + spacing
        }
    }

    private struct Measured {
        let subview: LayoutSubview
        let size: CGSize
    }

    private func rowWidth(_ row: [Measured]) -> CGFloat {
        row.enumerated().reduce(CGFloat(0)) { acc, pair in
            acc + pair.element.size.width + (pair.offset > 0 ? spacing : 0)
        }
    }

    private func arrangeRows(maxWidth: CGFloat, subviews: Subviews) -> [[Measured]] {
        var rows: [[Measured]] = []
        var current: [Measured] = []
        var currentWidth: CGFloat = 0
        for subview in subviews {
            let measured = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            let added = current.isEmpty ? measured.width : currentWidth + spacing + measured.width
            if !current.isEmpty, added > maxWidth {
                rows.append(current)
                current = [Measured(subview: subview, size: measured)]
                currentWidth = measured.width
            } else {
                current.append(Measured(subview: subview, size: measured))
                currentWidth = added
            }
        }
        if !current.isEmpty {
            rows.append(current)
        }
        return rows
    }
}

private struct ZoomedPicture: Identifiable {
    let id = UUID()
    let image: ChatPicture
    let label: String
}

/// A reply's image lives on the thread's computer, never on the phone's filesystem.
struct ChatPictureView: View {
    let source: AttachmentSource
    let path: String
    let label: String
    var attachmentName: String?
    var mediaType: String?

    var body: some View {
        // A streaming edit can replace a picture without changing the Markdown block's ID.
        ChatPictureContent(source: source, path: path, label: label, filename: attachmentName ?? path, mediaType: mediaType)
            .id([source.host, source.cwd, path])
    }
}

/// Keep the row's height, but not its decoded pixels, outside the viewport.
struct ChatPictureState {
    private(set) var visible = false
    private(set) var height: CGFloat = 120
    var image: ChatPicture?

    mutating func measure(_ measured: CGFloat?) {
        visible = measured != nil
        if let measured, measured > 0 { height = measured }
        if !visible { image = nil }
    }
}

private struct ChatPictureContent: View {
    let source: AttachmentSource
    let path: String
    let label: String
    let filename: String
    let mediaType: String?
    @Environment(Dictation.self) private var voice: Dictation?
    @Environment(\.pictureStreaming) private var streaming
    @State private var picture = ChatPictureState()
    @State private var opening: ZoomedPicture?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        let host = source.store.host(source.host)
        let online = host?.online == true
        VStack(alignment: .leading, spacing: 0) {
            if !picture.visible {
                Color.clear.frame(height: picture.height)
            } else if let image = picture.image ?? AttachmentPreviewCache.cachedThumbnail(host: source.host, cwd: source.cwd, path: path) {
                Button {
                    voice?.interrupt()
                    opening = ZoomedPicture(image: image, label: label)
                } label: {
                    PictureSurface(picture: image, maxPixelSize: 640, playing: opening == nil) { Image(uiImage: $0).resizable() }
                        .scaledToFit()
                        .frame(maxHeight: 260)
                        .clipShape(Theme.shape(Theme.Radius.block))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityIdentifier("chat-picture")
            } else if !online || failed {
                VStack(alignment: .leading, spacing: 4) {
                    Label(label, systemImage: "photo")
                    if online { Button("Try again") { attempt += 1 } }
                }
                .font(.footnote).foregroundStyle(.secondary)
            } else {
                ProgressView(label).font(.footnote).frame(height: picture.height)
            }
        }
        .onGeometryChange(for: CGFloat?.self) { proxy in
            let frame = proxy.frame(in: .scrollView)
            if let viewport = proxy.bounds(of: .scrollView), frame.maxY <= 0 || frame.minY >= viewport.height { return nil }
            return proxy.size.height
        } action: { measured in
            picture.measure(measured)
        }
        .fullScreenCover(item: $opening) { item in
            RemotePictureLightboxSheet(source: source, path: path, label: item.label, initial: item.image, refresh: online, filename: filename)
        }
        // The host may not have captured a generated image until the reply finishes.
        .task(id: [picture.visible && online ? host?.syncGeneration : nil, attempt, streaming ? 1 : 0]) {
            guard picture.visible, online else { return }
            failed = false
            do {
                let image = try await source.thumbnail(path, mediaType: mediaType)
                try Task.checkCancellation()
                guard picture.visible else { return }
                picture.image = image
                failed = image == nil
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct MessageAttachmentsView: View {
    let attachments: [Attachment]
    let text: String
    var received = false
    @Environment(\.attachmentSource) private var source

    var body: some View {
        let files = source?.remainingFiles(attachments, in: text) ?? attachments
        if !files.isEmpty {
            AttachmentFlowLayout(received: received) {
                ForEach(files, id: \.path) { attachment in
                    if attachment.isImage, let source, source.reads(attachment.path) {
                        if received {
                            let name = attachment.name.isEmpty ? attachment.path : attachment.name
                            ChatPictureView(source: source, path: attachment.path, label: name, attachmentName: name, mediaType: attachment.mediaType)
                        } else {
                            PictureTile(source: source, attachment: attachment, compact: false)
                        }
                    } else if attachment.isVideo, let source, source.reads(attachment.path) {
                        SentVideoThumbnailView(source: source, attachment: attachment)
                    } else {
                        AttachmentFileCardView(attachment: attachment, source: source, compact: false)
                    }
                }
            }
            .accessibilityIdentifier("message-attachments")
        }
    }
}

/// Horizontal 56pt-tall composer attachment strip shown above the message box before sending.
struct ComposerAttachmentsStrip: View {
    let attachments: [Attachment]
    let locked: Bool
    let onRemove: (Attachment) -> Void
    @Environment(\.attachmentSource) private var source

    var body: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments, id: \.path) { attachment in
                        ZStack(alignment: .topTrailing) {
                            if attachment.isImage, let source, source.reads(attachment.path) {
                                PictureTile(source: source, attachment: attachment, compact: true)
                            } else if attachment.isVideo, let source, source.reads(attachment.path) {
                                ComposerVideoTileView(source: source, attachment: attachment)
                            } else {
                                AttachmentFileCardView(attachment: attachment, source: source, compact: true)
                            }
                            Button {
                                onRemove(attachment)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 18, height: 18)
                                    .background(Color.black.opacity(0.68), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(locked)
                            .padding(3)
                            .accessibilityLabel("Remove \(attachment.name)")
                            .accessibilityIdentifier("remove-attachment")
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
            .accessibilityIdentifier("composer-attachments")
        }
    }
}

private struct OpeningRemotePicture: Identifiable {
    let id = UUID()
    let source: AttachmentSource
    let attachment: Attachment
    let preview: ChatPicture?
}

private struct PictureTile: View {
    let source: AttachmentSource
    let attachment: Attachment
    let compact: Bool
    @State private var thumb: ChatPicture?
    @State private var visible = false
    @State private var measured: CGSize?
    @State private var failed = false
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var opening: OpeningRemotePicture?

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }

    var body: some View {
        let hostState = source.store.host(source.host)
        let mayAnimate = AttachmentSource.mayAnimate(attachment.path, mediaType: attachment.mediaType)
        let canPreview = hostState?.online == true && (hostState?.snapshot?.capabilities?.attachmentPreviews == true || mayAnimate)
        VStack(spacing: 0) {
            if !visible {
                Color.clear.frame(width: measured?.width ?? (compact ? 56 : 160), height: measured?.height ?? (compact ? 56 : 120))
            } else if let image = thumb ?? AttachmentPreviewCache.cachedThumbnail(host: source.host, cwd: source.cwd, path: attachment.path) {
                let size = image.poster.size
                let ratio = size.height > 0 ? min(max(size.width / size.height, 0.5), 2.5) : 1.33
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: image)
                } label: {
                    PictureSurface(picture: image, maxPixelSize: compact ? 168 : 640, playing: opening == nil) {
                        Image(uiImage: $0).resizable()
                    }
                        .scaledToFill()
                        .frame(width: compact ? 56 : min(max(120 * ratio, 56), 300), height: compact ? 56 : 120)
                        .clipShape(shape)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name.isEmpty ? "Attached image" : attachment.name)
                .accessibilityIdentifier("sent-picture")
            } else if !compact && (failed || !canPreview) {
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: nil)
                } label: {
                    // The fallback card's file gesture must not swallow the picture button's tap.
                    AttachmentFileCardView(attachment: attachment, source: nil, compact: false)
                        .allowsHitTesting(false)
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: nil)
                } label: {
                    shape
                        .fill(Theme.Palette.surface)
                        .frame(width: compact ? 56 : 160, height: compact ? 56 : 120)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name)
                .accessibilityIdentifier("picture-loading")
            }
        }
        .onGeometryChange(for: CGSize?.self) { proxy in
            if let viewport = proxy.bounds(of: .scrollView),
               !proxy.frame(in: .scrollView).intersects(CGRect(origin: .zero, size: viewport.size)) { return nil }
            return proxy.size
        } action: { size in
            visible = size != nil
            if let size { measured = size } else { thumb = nil }
        }
        .task(id: "\(source.host)\n\(source.cwd ?? "")\n\(attachment.path)\n\(canPreview)\n\(visible)") {
            guard visible else { return }
            if let cached = AttachmentPreviewCache.cachedThumbnail(host: source.host, cwd: source.cwd, path: attachment.path) {
                thumb = cached
                if !mayAnimate || cached.animation != nil { return }
            }
            guard canPreview else { return }
            failed = false
            let fetched = try? await source.thumbnail(attachment.path, mediaType: attachment.mediaType)
            guard visible, !Task.isCancelled else { return }
            thumb = fetched
            failed = fetched == nil
        }
        .fullScreenCover(item: $opening) { item in
            RemotePictureLightboxSheet(source: item.source, path: item.attachment.path, label: item.attachment.name, initial: item.preview)
        }
    }
}

private struct RemotePictureLightboxSheet: View {
    let source: AttachmentSource
    let path: String
    let label: String
    let initial: ChatPicture?
    var refresh = false
    var filename: String?
    @Environment(\.dismiss) private var dismiss
    @State private var fullImage: ChatPicture?
    @State private var original: HostImage?
    @State private var checkedOriginal = false
    @State private var errorText: String?

    var body: some View {
        let shown = fullImage
            ?? (refresh || initial?.animation != nil ? nil : AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: path))
            ?? initial
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let shown {
                ZoomablePicture(image: shown, label: label) { dismiss() }
                    .ignoresSafeArea()
            } else if let errorText {
                VStack(spacing: 12) {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.8))
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 12) {
                if let shown { LightboxShareButton(image: shown.poster, name: label) }
                if original != nil || shown != nil {
                    SaveToFilesButton(lightbox: true, canPrepare: !refresh || checkedOriginal) {
                        let bytes: HostImage
                        if let original = original ?? shown?.animation?.original { bytes = original }
                        else { bytes = try await source.store.readImage(host: source.host, path: path, cwd: source.cwd ?? "") }
                        return try await AttachmentFile.image(bytes, named: filename ?? (label.isEmpty ? path : label))
                    }
                }
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("picture-close")
            }
            .padding(18)
        }
        .task {
            // Do not export a cached animation while checking for a newer revision.
            defer { checkedOriginal = true }
            if shown != nil, source.store.host(source.host)?.online == false { return }
            let failure: String
            do {
                if let decoded = try await source.loadPicture(path, refresh: refresh, initial: shown, onOriginal: { original = $0 }) {
                    fullImage = decoded
                    return
                }
                failure = "Unsupported image format."
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
            guard shown == nil, !Task.isCancelled else { return }
            fullImage = try? await source.fallbackPreview(path)
            if fullImage == nil, !Task.isCancelled { errorText = failure }
        }
    }
}

private struct PlayingVideoItem: Identifiable {
    let id = UUID()
    let source: AttachmentSource
    let attachment: Attachment
}

private struct VideoPlayOverlayView: View {
    let compact: Bool
    let durationMs: Int64?

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.68))
                .frame(width: compact ? 22 : 34, height: compact ? 22 : 34)
                .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 0.75))
                .overlay {
                    Image(systemName: "play.fill")
                        .font(.system(size: compact ? 9 : 13, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                }
            if let durationMs {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(formatVideoDuration(ms: durationMs))
                            .font(.system(size: compact ? 8.5 : 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, compact ? 3.5 : 5.5)
                            .padding(.vertical, compact ? 1 : 2)
                            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(compact ? 3 : 6)
                    }
                }
            }
        }
    }
}

private struct SentVideoThumbnailView: View {
    let source: AttachmentSource
    let attachment: Attachment
    @State private var loaded: AttachmentPreviewCache.ShownFilePreview?
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var playing: PlayingVideoItem?

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }

    var body: some View {
        let hostState = source.store.host(source.host)
        let canPreview = hostState?.online == true && hostState?.snapshot?.capabilities?.attachmentPreviews == true
        let cached = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
        let shown = loaded ?? cached?.shown

        let meta: (poster: UIImage?, durationMs: Int64?, ratio: CGFloat) = {
            if case .video(let poster, let durationMs, let w, let h, _) = shown {
                let rawRatio: CGFloat
                if let w, let h, h > 0 {
                    rawRatio = CGFloat(w) / CGFloat(h)
                } else if let poster, poster.size.height > 0 {
                    rawRatio = poster.size.width / poster.size.height
                } else {
                    rawRatio = 16.0 / 9.0
                }
                return (poster, durationMs, min(max(rawRatio, 0.5), 2.5))
            }
            if case .pageImage(let image, _) = shown {
                let poster = image.poster
                let rawRatio = poster.size.height > 0 ? poster.size.width / poster.size.height : (16.0 / 9.0)
                return (poster, nil, min(max(rawRatio, 0.5), 2.5))
            }
            return (nil, nil, 16.0 / 9.0)
        }()

        Button {
            voice?.interrupt()
            playing = PlayingVideoItem(source: source, attachment: attachment)
        } label: {
            ZStack {
                if let poster = meta.poster {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [Theme.Palette.surface, Theme.Palette.card],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
                VideoPlayOverlayView(compact: false, durationMs: meta.durationMs)
            }
            .frame(width: min(max(120 * meta.ratio, 64), 300), height: 120)
            .clipShape(shape)
            .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play video \(attachment.name)")
        .accessibilityIdentifier("sent-video")
        .task(id: "\(source.host)\n\(source.cwd ?? "")\n\(attachment.path)\n\(canPreview)") {
            if let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path) {
                loaded = existing.shown
                return
            }
            guard canPreview else { return }
            if let fetched = try? await source.store.readAttachmentPreview(
                host: source.host,
                path: attachment.path,
                cwd: source.cwd ?? "",
                known: nil
            ),
               case .image(_, let data, let size, let etag) = fetched,
               let decoded = await Task.detached(priority: .userInitiated, operation: {
                   decodeDownsampledImage(data, maxPixelSize: 640)
               }).value
            {
                let next = AttachmentPreviewCache.ShownFilePreview.video(
                    poster: decoded,
                    durationMs: nil,
                    width: Int(decoded.size.width),
                    height: Int(decoded.size.height),
                    size: size ?? 0
                )
                AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                loaded = next
            }
        }
        .fullScreenCover(item: $playing) { item in
            VideoLightboxSheet(source: item.source, attachment: item.attachment) { openedPreview in
                loaded = openedPreview
            }
        }
    }
}

private struct ComposerVideoTileView: View {
    let source: AttachmentSource
    let attachment: Attachment
    @State private var loaded: AttachmentPreviewCache.ShownFilePreview?
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var playing: PlayingVideoItem?

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }

    var body: some View {
        let hostState = source.store.host(source.host)
        let canPreview = hostState?.online == true && hostState?.snapshot?.capabilities?.attachmentPreviews == true
        let cached = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
        let shown = loaded ?? cached?.shown
        let (poster, durationMs): (UIImage?, Int64?) = {
            if case .video(let p, let d, _, _, _) = shown { return (p, d) }
            if case .pageImage(let p, _) = shown { return (p.poster, nil) }
            return (nil, nil)
        }()

        Button {
            voice?.interrupt()
            playing = PlayingVideoItem(source: source, attachment: attachment)
        } label: {
            ZStack {
                if let poster {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFill()
                } else {
                    Theme.Palette.surface
                }
                VideoPlayOverlayView(compact: true, durationMs: durationMs)
            }
            .frame(width: 56, height: 56)
            .clipShape(shape)
            .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play video \(attachment.name)")
        .accessibilityIdentifier("composer-video")
        .task(id: "\(source.host)\n\(source.cwd ?? "")\n\(attachment.path)\n\(canPreview)") {
            if let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path) {
                loaded = existing.shown
                return
            }
            guard canPreview else { return }
            if let fetched = try? await source.store.readAttachmentPreview(
                host: source.host,
                path: attachment.path,
                cwd: source.cwd ?? "",
                known: nil
            ),
               case .image(_, let data, let size, let etag) = fetched,
               let decoded = decodeDownsampledImage(data, maxPixelSize: 640)
            {
                let next = AttachmentPreviewCache.ShownFilePreview.video(
                    poster: decoded,
                    durationMs: nil,
                    width: Int(decoded.size.width),
                    height: Int(decoded.size.height),
                    size: size ?? 0
                )
                AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                loaded = next
            }
        }
        .fullScreenCover(item: $playing) { item in
            VideoLightboxSheet(source: item.source, attachment: item.attachment) { openedPreview in
                loaded = openedPreview
            }
        }
    }
}

private struct HostedAVPlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

private struct VideoLightboxSheet: View {
    let source: AttachmentSource
    let attachment: Attachment
    var onLoadedPreview: ((AttachmentPreviewCache.ShownFilePreview) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var autoplay = true
    @State private var errorText: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let player {
                HostedAVPlayerController(player: player)
                    .ignoresSafeArea()
                    .accessibilityIdentifier("video-player")
            } else if let errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.8))
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            } else {
                ProgressView()
                    .tint(.white)
            }
            HStack(spacing: 12) {
                SaveToFilesButton(lightbox: true, canPrepare: source.store.canDownloadAttachments(host: source.host)) {
                    // Save also pauses a player whose download hasn't finished yet.
                    autoplay = false
                    player?.pause()
                    // The playback cache is not a revision-checked original.
                    guard let file = try await source.store.downloadAttachment(
                        host: source.host, attachment: attachment, cwd: source.cwd ?? ""
                    ) else { throw CocoaError(.fileReadUnknown) }
                    return file
                }
                Button {
                    player?.pause()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .padding(18)
        }
        .task {
            do {
                let localUrl = try await source.store.downloadVideoFile(
                    host: source.host,
                    path: attachment.path,
                    cwd: source.cwd ?? ""
                )
                try Task.checkCancellation()
                let avPlayer = AVPlayer(url: localUrl)
                player = avPlayer
                if autoplay { avPlayer.play() }
                let posterInfo = await extractLocalVideoPoster(from: localUrl)
                let decoded = posterInfo.posterJpeg.flatMap { decodeDownsampledImage($0, maxPixelSize: 640) }
                let size = Int64((try? localUrl.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let next = AttachmentPreviewCache.ShownFilePreview.video(
                    poster: decoded,
                    durationMs: posterInfo.durationMs,
                    width: posterInfo.width,
                    height: posterInfo.height,
                    size: size
                )
                AttachmentPreviewCache.storeFilePreview(next, etag: nil, host: source.host, cwd: source.cwd, path: attachment.path)
                onLoadedPreview?(next)
            } catch is CancellationError {
                return
            } catch {
                errorText = error.localizedDescription
            }
        }
        .onDisappear {
            player?.pause()
        }
    }
}

/// Share, in a picture's lightbox: hands the picture shown to the system's share sheet.
private struct LightboxShareButton: View {
    let image: UIImage
    let name: String

    var body: some View {
        let picture = Image(uiImage: image)
        ShareLink(item: picture, preview: SharePreview(name, image: picture)) {
            Image(systemName: "square.and.arrow.up")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.18), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Share")
        .accessibilityIdentifier("picture-share")
    }
}

struct AttachmentFileCardView: View {
    let attachment: Attachment
    let source: AttachmentSource?
    let compact: Bool
    var onImageLoaded: ((UIImage) -> Void)? = nil
    @State private var loaded: AttachmentPreviewCache.ShownFilePreview?
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var openedSheet = false

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }
    private var cardWidth: CGFloat { compact ? 116 : 128 }
    private var cardHeight: CGFloat { compact ? 56 : 120 }
    private var footerHeight: CGFloat { compact ? 20 : 26 }

    var body: some View {
        let hostState = source.flatMap { $0.store.host($0.host) }
        let canPreview = hostState?.online == true && hostState?.snapshot?.capabilities?.attachmentPreviews == true
        let cached = source.flatMap { AttachmentPreviewCache.filePreview(host: $0.host, cwd: $0.cwd, path: attachment.path) }
        let shown = loaded ?? cached?.shown
        let category = attachment.visualCategory
        let kind = attachment.fileKind
        let canOpen = source != nil && source?.reads(attachment.path) == true && !attachment.path.isEmpty

        VStack(spacing: 0) {
            ZStack {
                Theme.Palette.surface
                previewBody(shown: shown, category: category, kind: kind)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Rectangle()
                .fill(Theme.Palette.border)
                .frame(height: 0.5)

            HStack(spacing: compact ? 4 : 5) {
                FileTypeIconView(category: category, size: compact ? 12 : 14)
                Text(attachment.name)
                    .font(.system(size: compact ? 9.5 : 10.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !compact {
                    Text(kind)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 5 : 7)
            .frame(height: footerHeight)
            .background(Theme.Palette.card)
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(shape)
        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
        .contentShape(shape)
        .onTapGesture {
            if canOpen {
                voice?.interrupt()
                openedSheet = true
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(attachment.name), \(kind)")
        .accessibilityIdentifier("attachment-card")
        .task(id: "\(source?.host ?? "")\n\(source?.cwd ?? "")\n\(attachment.path)\n\(canPreview)") {
            guard let source, canPreview, source.reads(attachment.path), !attachment.path.isEmpty else { return }
            let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
            if let existing, loaded == nil {
                loaded = existing.shown
            }
            guard let fetched = try? await source.store.readAttachmentPreview(
                host: source.host,
                path: attachment.path,
                cwd: source.cwd ?? "",
                known: existing?.etag
            ) else { return }
            switch fetched {
            case .unchanged:
                break
            case .image(_, let data, let size, let etag):
                if let decoded = await Task.detached(priority: .userInitiated, operation: {
                    ChatPicture(data: data, maxPixelSize: 640)
                }).value {
                    let next = AttachmentPreviewCache.ShownFilePreview.pageImage(decoded, size)
                    AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                    loaded = next
                }
            case .text(let text, let size, let etag):
                let next = AttachmentPreviewCache.ShownFilePreview.text(text, size)
                AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                loaded = next
            case .binary(let size, let etag):
                let next = AttachmentPreviewCache.ShownFilePreview.binary(size)
                AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                loaded = next
            }
        }
        .sheet(isPresented: $openedSheet) {
            if let source {
                AttachmentFilePreviewSheet(
                    attachment: attachment,
                    source: source,
                    initial: shown,
                    onImageLoaded: onImageLoaded
                ) { next in
                    loaded = next
                }
                .id([source.host, source.cwd, attachment.path])
            }
        }
    }

    @ViewBuilder
    private func previewBody(
        shown: AttachmentPreviewCache.ShownFilePreview?,
        category: AttachmentFileCategory,
        kind: String
    ) -> some View {
        switch shown {
        case .pageImage(let image, _):
            GeometryReader { geo in
                Image(uiImage: image.poster)
                    .resizable()
                    .scaledToFill()
                    .frame(width: max(geo.size.width - (compact ? 14 : 12), 10), height: max(geo.size.height - (compact ? 6 : 8), 10), alignment: .top)
                    .background(Color.white)
                    .clipShape(Theme.shape(Theme.Radius.block / 3))
                    .overlay(Theme.shape(Theme.Radius.block / 3).stroke(Color.black.opacity(0.08), lineWidth: 0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .text(let text, _):
            if category == .spreadsheet,
               let table = parseTabularPreview(text, delimiter: attachment.tabularDelimiter, maxRows: compact ? 2 : 5, maxCols: compact ? 3 : 4)
            {
                TabularSnippetPreview(table: table, compact: compact)
            } else if category == .markdown {
                MarkdownSnippetPreview(text: text, compact: compact)
            } else {
                CodeSnippetPreview(text: text, compact: compact)
            }
        case .binary(let size):
            BinaryBadgePreview(category: category, kind: kind, size: size, compact: compact)
        case .video(let poster, let durationMs, _, _, let size):
            if let poster {
                ZStack {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFill()
                    VideoPlayOverlayView(compact: compact, durationMs: durationMs)
                }
            } else {
                BinaryBadgePreview(category: category, kind: kind, size: size, compact: compact)
            }
        case nil:
            if category == .archive || category == .media {
                BinaryBadgePreview(category: category, kind: kind, size: nil, compact: compact)
            } else {
                DocumentPlaceholderPreview(category: category, compact: compact)
            }
        }
    }
}

private struct MarkdownSnippetPreview: View {
    let text: String
    let compact: Bool

    var body: some View {
        let lines = text
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .prefix(compact ? 3 : 8)
        VStack(alignment: .leading, spacing: compact ? 1.5 : 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, raw in
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    let isHeading = trimmed.hasPrefix("#")
                    let display: String = {
                        if isHeading {
                            return String(trimmed.drop(while: { $0 == "#" || $0 == " " }))
                        }
                        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                            return "• " + String(trimmed.dropFirst(2))
                        }
                        return trimmed
                    }()
                    Text(display)
                        .font(.system(size: isHeading && !compact ? 7.5 : (compact ? 6 : 7), weight: isHeading ? .bold : .regular))
                        .foregroundStyle(isHeading ? Color.primary : Theme.Palette.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 4 : 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct CodeSnippetPreview: View {
    let text: String
    let compact: Bool

    var body: some View {
        let snippet = text
            .replacingOccurrences(of: "\t", with: "  ")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(compact ? 3 : 9)
            .joined(separator: "\n")
        Text(snippet)
            .font(.system(size: compact ? 5.8 : 6.5, design: .monospaced))
            .foregroundStyle(Theme.Palette.muted)
            .lineSpacing(1)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, compact ? 6 : 7)
            .padding(.vertical, compact ? 3 : 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct TabularSnippetPreview: View {
    let table: TabularPreview
    let compact: Bool

    var body: some View {
        let fontSize: CGFloat = compact ? 5.5 : 6.2
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { _, header in
                    Text(header)
                        .font(.system(size: fontSize, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, compact ? 1 : 2)
            .background(categoryColor(.spreadsheet).opacity(0.14))

            ForEach(Array(table.rows.enumerated()), id: \.offset) { idx, row in
                HStack(spacing: 2) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        Text(cell)
                            .font(.system(size: fontSize, design: .monospaced))
                            .foregroundStyle(Theme.Palette.muted)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 3)
                .padding(.vertical, compact ? 1 : 1.8)
                .background(idx.isMultiple(of: 2) ? Color.clear : Theme.Palette.inset.opacity(0.6))
            }
            Spacer(minLength: 0)
        }
        .clipShape(Theme.shape(Theme.Radius.block / 3))
        .overlay(Theme.shape(Theme.Radius.block / 3).stroke(Theme.Palette.border, lineWidth: 0.5))
        .padding(compact ? 3 : 5)
    }
}

private struct BinaryBadgePreview: View {
    let category: AttachmentFileCategory
    let kind: String
    let size: Int64?
    let compact: Bool

    var body: some View {
        let tint = categoryColor(category)
        VStack(spacing: 4) {
            Text(kind)
                .font(.system(size: compact ? 8 : 10, weight: .bold))
                .foregroundStyle(tint)
                .padding(.horizontal, compact ? 6 : 9)
                .padding(.vertical, compact ? 2 : 4)
                .background(tint.opacity(0.14), in: Theme.shape(Theme.Radius.block / 2))
            if !compact, let size {
                Text(formatAttachmentSize(size))
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.Palette.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DocumentPlaceholderPreview: View {
    let category: AttachmentFileCategory
    let compact: Bool

    var body: some View {
        let tint = categoryColor(category)
        let widths: [CGFloat] = compact ? [0.55, 0.85, 0.7] : [0.5, 0.88, 0.78, 0.84, 0.62]
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: compact ? 3 : 5) {
                ForEach(Array(widths.enumerated()), id: \.offset) { idx, fraction in
                    Capsule()
                        .fill(idx == 0 ? tint.opacity(0.35) : Theme.Palette.muted.opacity(0.2))
                        .frame(width: max(geo.size.width * fraction, 12), height: compact ? 3 : 4)
                }
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 5 : 9)
        }
    }
}

private struct AttachmentFilePreviewSheet: View {
    let attachment: Attachment
    let source: AttachmentSource
    let initial: AttachmentPreviewCache.ShownFilePreview?
    var onImageLoaded: ((UIImage) -> Void)? = nil
    let onLoaded: (AttachmentPreviewCache.ShownFilePreview) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var shown: AttachmentPreviewCache.ShownFilePreview?
    @State private var loading = false
    @State private var errorText: String?
    @State private var original: AttachmentFile?
    @State private var originalText: String?
    @State private var downloading = false
    @State private var downloadFailed = false
    @State private var attempt = 0

    var body: some View {
        let active = originalText.map { AttachmentPreviewCache.ShownFilePreview.text($0, nil) } ?? shown ?? initial
        let host = source.store.host(source.host)
        let canDownload = source.store.canDownloadAttachments(host: source.host)
        NavigationStack {
            Group {
                if let original, originalText == nil, QLPreviewController.canPreview(original.url as NSURL) {
                    AttachmentQuickLook(file: original)
                        .id(original.id)
                } else if (loading || downloading) && active == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText, active == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "doc")
                            .font(.title2)
                            .foregroundStyle(Theme.Palette.muted)
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(Theme.Palette.muted)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch active {
                    case .pageImage(let image, _):
                        ZoomablePicture(image: image, label: attachment.name)
                    case .text(let text, _):
                        ScrollView {
                            Text(text)
                                .font(.system(.footnote, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                                .textSelection(.enabled)
                        }
                    case .binary(let size):
                        BinaryBadgePreview(
                            category: attachment.visualCategory,
                            kind: attachment.fileKind,
                            size: size,
                            compact: false
                        )
                    case .video, .none:
                        BinaryBadgePreview(
                            category: attachment.visualCategory,
                            kind: attachment.fileKind,
                            size: nil,
                            compact: false
                        )
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if downloadFailed && canDownload {
                    HStack {
                        Text("Original file unavailable.")
                        Button("Retry") { attempt += 1 }
                    }
                    .font(.footnote)
                    .padding()
                } else if !canDownload && original == nil {
                    Text(host?.online == true ? "This computer only supports previews." : "Reconnect to the computer to save the original.")
                        .font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
            .navigationTitle(attachment.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let original {
                        SaveToFilesButton { original }
                    } else if downloading {
                        ProgressView().accessibilityLabel("Downloading original file")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: canDownload ? attempt : nil) {
            guard canDownload, original == nil else { return }
            downloading = true
            downloadFailed = false
            defer { downloading = false }
            do {
                let file = try await source.store.downloadAttachment(host: source.host, attachment: attachment, cwd: source.cwd ?? "")
                let text = await file?.text(for: attachment)
                try Task.checkCancellation()
                originalText = text
                original = file
            } catch {
                if !Task.isCancelled { downloadFailed = true }
            }
        }
        .task {
            let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
            if let existing, shown == nil {
                shown = existing.shown
            }
            loading = true
            defer { loading = false }
            do {
                if attachment.isImage {
                    let remote = try await source.store.readImage(host: source.host, path: attachment.path, cwd: source.cwd ?? "")
                    let data = remote.data
                    let decoded = await Task.detached(priority: .userInitiated) {
                        ChatPicture(data: data, original: true)
                    }.value
                    if let decoded {
                        AttachmentPreviewCache.storeImage(decoded, host: source.host, cwd: source.cwd, path: attachment.path)
                        let next = AttachmentPreviewCache.ShownFilePreview.pageImage(decoded, Int64(data.count))
                        shown = next
                        onImageLoaded?(decoded.poster)
                    }
                    return
                }
                guard let fetched = try await source.store.readAttachmentPreview(
                    host: source.host,
                    path: attachment.path,
                    cwd: source.cwd ?? "",
                    known: existing?.etag
                ) else { return }
                switch fetched {
                case .unchanged:
                    break
                case .image(_, let data, let size, let etag):
                    let decoded = await Task.detached(priority: .userInitiated) {
                        ChatPicture(data: data, maxPixelSize: 1600)
                    }.value
                    if let decoded {
                        let next = AttachmentPreviewCache.ShownFilePreview.pageImage(decoded, size)
                        AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                        shown = next
                        onLoaded(next)
                    }
                case .text(let text, let size, let etag):
                    let next = AttachmentPreviewCache.ShownFilePreview.text(text, size)
                    AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                    shown = next
                    onLoaded(next)
                case .binary(let size, let etag):
                    let next = AttachmentPreviewCache.ShownFilePreview.binary(size)
                    AttachmentPreviewCache.storeFilePreview(next, etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                    shown = next
                    onLoaded(next)
                }
            } catch is CancellationError {
                return
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

private func categoryColor(_ category: AttachmentFileCategory) -> Color {
    switch category {
    case .pdf: Color(red: 0xDC / 255, green: 0x26 / 255, blue: 0x26 / 255)
    case .markdown: Color(red: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255)
    case .spreadsheet: Color(red: 0x16 / 255, green: 0xA3 / 255, blue: 0x4A / 255)
    case .code: Color(red: 0x7C / 255, green: 0x3A / 255, blue: 0xED / 255)
    case .data: Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x06 / 255)
    case .archive: Color(red: 0x0D / 255, green: 0x94 / 255, blue: 0x88 / 255)
    case .media: Color(red: 0xDB / 255, green: 0x27 / 255, blue: 0x77 / 255)
    case .other: Color(red: 0x64 / 255, green: 0x74 / 255, blue: 0x8B / 255)
    }
}

struct FileTypeIconView: View {
    let category: AttachmentFileCategory
    var size: CGFloat = 14

    var body: some View {
        let color = categoryColor(category)
        ZStack {
            Theme.shape(Theme.Radius.block / 3)
                .fill(color)
            switch category {
            case .pdf:
                Text("P").font(.system(size: 7.5, weight: .heavy)).foregroundStyle(.white)
            case .markdown:
                Text("M").font(.system(size: 7.5, weight: .heavy)).foregroundStyle(.white)
            case .spreadsheet:
                Image(systemName: "tablecells")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white)
            case .code:
                Text("<>").font(.system(size: 6.5, weight: .heavy)).foregroundStyle(.white)
            case .data:
                Text("{}").font(.system(size: 6.5, weight: .heavy)).foregroundStyle(.white)
            case .archive:
                Image(systemName: "archivebox.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.white)
            case .media:
                Image(systemName: "play.fill")
                    .font(.system(size: 6.5, weight: .bold))
                    .foregroundStyle(.white)
            case .other:
                Image(systemName: "doc.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct PickedPhotoAttachment: Transferable {
    let tempFileURL: URL
    let name: String
    let mediaType: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let url = received.file
            let fallbackName = url.lastPathComponent.isEmpty ? "Media" : url.lastPathComponent
            let utType = UTType(filenameExtension: url.pathExtension)
            let mime = utType?.preferredMIMEType ?? "application/octet-stream"
            let copyURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("river-pilot-picked-\(UUID().uuidString)-\(fallbackName)")
            try FileManager.default.copyItem(at: url, to: copyURL)
            return PickedPhotoAttachment(tempFileURL: copyURL, name: fallbackName, mediaType: mime)
        }
    }
}

/// Manages photo/video library and document picker uploads into a thread composer on iOS.
@MainActor
@Observable
final class ComposerAttacher {
    var pickingPhotos = false
    var pickingFiles = false
    var selectedPhotos: [PhotosPickerItem] = []

    func uploadPhotos(
        _ items: [PhotosPickerItem],
        host: String,
        store: ThreadStore,
        session: ComposerSession
    ) {
        guard !items.isEmpty else { return }
        selectedPhotos = []
        guard let onAttached = session.beginUpload() else { return }
        Task {
            defer { session.endUpload() }
            for (index, item) in items.enumerated() {
                do {
                    guard let picked = try await item.loadTransferable(type: PickedPhotoAttachment.self) else {
                        session.uploadError = "Couldn’t read the selected media."
                        continue
                    }
                    defer { try? FileManager.default.removeItem(at: picked.tempFileURL) }
                    let type = item.supportedContentTypes.first
                    let isVideoItem = (type?.conforms(to: .movie) == true)
                        || picked.mediaType.lowercased().hasPrefix("video/")
                        || Attachment.isVideoPath(picked.name)
                    if isVideoItem {
                        let ext = type?.preferredFilenameExtension
                            ?? (URL(fileURLWithPath: picked.name).pathExtension.isEmpty ? "mp4" : URL(fileURLWithPath: picked.name).pathExtension)
                        let rawName = "Video \(index + 1).\(ext)"
                        let prepared = try await preparePickedVideoForUpload(from: picked.tempFileURL, name: rawName)
                        let saved = try await store.saveAttachment(
                            host: host,
                            name: prepared.name,
                            mediaType: prepared.mediaType,
                            data: prepared.data
                        )
                        AttachmentPreviewCache.primePickedVideo(host: host, attachment: saved, prepared: prepared)
                        onAttached(saved)
                    } else {
                        let rawMime = type?.preferredMIMEType ?? picked.mediaType
                        let ext = type?.preferredFilenameExtension
                            ?? (URL(fileURLWithPath: picked.name).pathExtension.isEmpty ? "jpg" : URL(fileURLWithPath: picked.name).pathExtension)
                        let rawName = "Photo \(index + 1).\(ext)"
                        let normalized = try await Task.detached(priority: .userInitiated) {
                            let rawData = try readBoundedAttachmentData(from: picked.tempFileURL, name: rawName)
                            return try normalizePickedAttachmentForUpload(data: rawData, name: rawName, mediaType: rawMime)
                        }.value
                        let saved = try await store.saveAttachment(
                            host: host,
                            name: normalized.name,
                            mediaType: normalized.mediaType,
                            data: normalized.data
                        )
                        AttachmentPreviewCache.primePickedAttachment(host: host, attachment: saved, data: normalized.data)
                        onAttached(saved)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    session.uploadError = error.localizedDescription
                }
            }
        }
    }

    func uploadFiles(
        _ result: Result<[URL], any Error>,
        host: String,
        store: ThreadStore,
        session: ComposerSession
    ) {
        switch result {
        case .failure(let err):
            session.uploadError = err.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty, let onAttached = session.beginUpload() else { return }
            Task {
                defer { session.endUpload() }
                for url in urls {
                    do {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        let name = url.lastPathComponent.isEmpty ? "Attachment" : url.lastPathComponent
                        let utType = UTType(filenameExtension: url.pathExtension)
                        let rawMime = utType?.preferredMIMEType ?? "application/octet-stream"
                        let isVideoItem = (utType?.conforms(to: .movie) == true)
                            || rawMime.lowercased().hasPrefix("video/")
                            || Attachment.isVideoPath(name)
                        if isVideoItem {
                            let prepared = try await preparePickedVideoForUpload(from: url, name: name)
                            let saved = try await store.saveAttachment(
                                host: host,
                                name: prepared.name,
                                mediaType: prepared.mediaType,
                                data: prepared.data
                            )
                            AttachmentPreviewCache.primePickedVideo(host: host, attachment: saved, prepared: prepared)
                            onAttached(saved)
                        } else {
                            let normalized = try await Task.detached(priority: .userInitiated) {
                                let rawData = try readBoundedAttachmentData(from: url, name: name)
                                return try normalizePickedAttachmentForUpload(data: rawData, name: name, mediaType: rawMime)
                            }.value
                            let saved = try await store.saveAttachment(
                                host: host,
                                name: normalized.name,
                                mediaType: normalized.mediaType,
                                data: normalized.data
                            )
                            AttachmentPreviewCache.primePickedAttachment(host: host, attachment: saved, data: normalized.data)
                            onAttached(saved)
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        session.uploadError = error.localizedDescription
                    }
                }
            }
        }
    }
}
