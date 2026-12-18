import AVKit
import PhotosUI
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
        cwd != nil || path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")
    }
}

extension EnvironmentValues {
    @Entry var attachmentSource: AttachmentSource?
}

@MainActor
enum AttachmentPreviewCache {
    fileprivate final class ImageBox {
        let image: UIImage
        init(_ image: UIImage) { self.image = image }
    }

    fileprivate final class PreviewBox {
        let shown: ShownFilePreview
        let etag: String?
        init(shown: ShownFilePreview, etag: String?) {
            self.shown = shown
            self.etag = etag
        }
    }

    enum ShownFilePreview {
        case pageImage(UIImage, Int64?)
        case video(poster: UIImage?, durationMs: Int64?, width: Int?, height: Int?, size: Int64)
        case text(String, Int64?)
        case binary(Int64)
    }

    private static let images: NSCache<NSString, ImageBox> = {
        let cache = NSCache<NSString, ImageBox>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private static let previews: NSCache<NSString, PreviewBox> = {
        let cache = NSCache<NSString, PreviewBox>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static func image(host: String, cwd: String?, path: String) -> UIImage? {
        let exact = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        if let hit = images.object(forKey: exact) { return hit.image }
        let fallback = "\(host)\n\n\(path)" as NSString
        return images.object(forKey: fallback)?.image
    }

    static func storeImage(_ image: UIImage, host: String, cwd: String?, path: String) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        let key = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        images.setObject(ImageBox(image), forKey: key, cost: max(cost, 1))
    }

    fileprivate static func filePreview(host: String, cwd: String?, path: String) -> PreviewBox? {
        let exact = "\(host)\n\(cwd ?? "")\n\(path)" as NSString
        if let hit = previews.object(forKey: exact) { return hit }
        let fallback = "\(host)\n\n\(path)" as NSString
        return previews.object(forKey: fallback)
    }

    static func storeFilePreview(_ shown: ShownFilePreview, etag: String?, host: String, cwd: String?, path: String) {
        let cost: Int
        switch shown {
        case .pageImage(let img, _):
            cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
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
            if let img = decodeDownsampledImage(data) {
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

nonisolated func decodeDownsampledImage(_ data: Data, maxPixelSize: CGFloat = 2048) -> UIImage? {
    let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
        return UIImage(data: data)
    }
    let downsample: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsample as CFDictionary) {
        return UIImage(cgImage: cgImage)
    }
    return UIImage(data: data)
}

/// Trailing-aligned wrapping flow layout for sent message attachments below a user bubble.
struct TrailingFlowLayout: Layout {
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
            var x = bounds.maxX - rowWidth(row)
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
    let image: UIImage
    let label: String
}

/// Sent message attachments rendered outside and below the user chat bubble:
/// pure 120pt-tall image previews (no footer) and 128×120pt file preview cards.
struct MessageAttachmentsView: View {
    let attachments: [Attachment]
    @Environment(\.attachmentSource) private var source

    var body: some View {
        if !attachments.isEmpty {
            TrailingFlowLayout(spacing: 8) {
                ForEach(attachments, id: \.path) { attachment in
                    if attachment.isImage, let source, source.reads(attachment.path) {
                        SentPictureThumbnailView(source: source, attachment: attachment)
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
                                ComposerPictureTileView(source: source, attachment: attachment)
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
    let preview: UIImage?
}

private struct SentPictureThumbnailView: View {
    let source: AttachmentSource
    let attachment: Attachment
    @State private var thumb: UIImage?
    @State private var failed = false
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var opening: OpeningRemotePicture?

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }

    var body: some View {
        let hostState = source.store.host(source.host)
        let canPreview = hostState?.online == true && hostState?.snapshot?.capabilities?.attachmentPreviews == true
        let cachedFull = AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path)
        let cachedPreview: UIImage? = {
            if case .pageImage(let img, _) = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)?.shown {
                return img
            }
            return nil
        }()
        let displayImage = cachedFull ?? thumb ?? cachedPreview

        Group {
            if let image = displayImage {
                let ratio = image.size.height > 0 ? min(max(image.size.width / image.size.height, 0.5), 2.5) : 1.33
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: image)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: min(max(120 * ratio, 56), 300), height: 120)
                        .clipShape(shape)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name.isEmpty ? "Attached image" : attachment.name)
                .accessibilityIdentifier("sent-picture")
            } else if failed || !canPreview {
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
                        .frame(width: 160, height: 120)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("picture-loading")
            }
        }
        .task(id: "\(source.host)\n\(source.cwd ?? "")\n\(attachment.path)\n\(canPreview)") {
            if AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path) != nil {
                return
            }
            let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
            if case .pageImage(let img, _) = existing?.shown {
                thumb = img
                return
            }
            guard canPreview else { return }
            failed = false
            do {
                guard let fetched = try await source.store.readAttachmentPreview(
                    host: source.host,
                    path: attachment.path,
                    cwd: source.cwd ?? "",
                    known: existing?.etag
                ) else { return }
                if case .image(_, let data, let size, let etag) = fetched,
                   let decoded = await Task.detached(priority: .userInitiated, operation: {
                       decodeDownsampledImage(data, maxPixelSize: 640)
                   }).value
                {
                    AttachmentPreviewCache.storeFilePreview(.pageImage(decoded, size), etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                    thumb = decoded
                } else {
                    failed = true
                }
            } catch is CancellationError {
                return
            } catch {
                failed = true
            }
        }
        .fullScreenCover(item: $opening) { item in
            RemotePictureLightboxSheet(source: item.source, attachment: item.attachment, initial: item.preview)
        }
    }
}

private struct ComposerPictureTileView: View {
    let source: AttachmentSource
    let attachment: Attachment
    @State private var thumb: UIImage?
    @Environment(Dictation.self) private var voice: Dictation?
    @State private var opening: OpeningRemotePicture?

    private var shape: RoundedRectangle { Theme.shape(Theme.Radius.block) }

    var body: some View {
        let hostState = source.store.host(source.host)
        let canPreview = hostState?.online == true && hostState?.snapshot?.capabilities?.attachmentPreviews == true
        let cachedFull = AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path)
        let cachedPreview: UIImage? = {
            if case .pageImage(let img, _) = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)?.shown {
                return img
            }
            return nil
        }()
        let displayImage = cachedFull ?? thumb ?? cachedPreview

        Group {
            if let image = displayImage {
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: image)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(shape)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name)
            } else {
                Button {
                    voice?.interrupt()
                    opening = OpeningRemotePicture(source: source, attachment: attachment, preview: nil)
                } label: {
                    shape
                        .fill(Theme.Palette.surface)
                        .frame(width: 56, height: 56)
                        .overlay(shape.stroke(Theme.Palette.border, lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name)
            }
        }
        .task(id: "\(source.host)\n\(source.cwd ?? "")\n\(attachment.path)\n\(canPreview)") {
            if AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path) != nil {
                return
            }
            let existing = AttachmentPreviewCache.filePreview(host: source.host, cwd: source.cwd, path: attachment.path)
            if case .pageImage(let img, _) = existing?.shown {
                thumb = img
                return
            }
            guard canPreview else { return }
            if let fetched = try? await source.store.readAttachmentPreview(
                host: source.host,
                path: attachment.path,
                cwd: source.cwd ?? "",
                known: existing?.etag
            ),
               case .image(_, let data, let size, let etag) = fetched,
               let decoded = decodeDownsampledImage(data, maxPixelSize: 640)
            {
                AttachmentPreviewCache.storeFilePreview(.pageImage(decoded, size), etag: etag, host: source.host, cwd: source.cwd, path: attachment.path)
                thumb = decoded
            }
        }
        .fullScreenCover(item: $opening) { item in
            RemotePictureLightboxSheet(source: item.source, attachment: item.attachment, initial: item.preview)
        }
    }
}

private struct RemotePictureLightboxSheet: View {
    let source: AttachmentSource
    let attachment: Attachment
    let initial: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var fullImage: UIImage?
    @State private var errorText: String?

    var body: some View {
        let shown = fullImage
            ?? AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path)
            ?? initial
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(attachment.name)
                    .accessibilityIdentifier("picture-whole")
                    .onTapGesture { dismiss() }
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
                if let shown { LightboxShareButton(image: shown, name: attachment.name) }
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
            if let hit = AttachmentPreviewCache.image(host: source.host, cwd: source.cwd, path: attachment.path) {
                fullImage = hit
                return
            }
            do {
                let remote = try await source.store.readImage(host: source.host, path: attachment.path, cwd: source.cwd ?? "")
                let decoded = await Task.detached(priority: .userInitiated) {
                    decodeDownsampledImage(remote.data)
                }.value
                if let decoded {
                    AttachmentPreviewCache.storeImage(decoded, host: source.host, cwd: source.cwd, path: attachment.path)
                    fullImage = decoded
                } else {
                    errorText = "Unsupported image format."
                }
            } catch is CancellationError {
                return
            } catch {
                errorText = error.localizedDescription
            }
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
            if case .pageImage(let poster, _) = shown {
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
            if case .pageImage(let p, _) = shown { return (p, nil) }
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
            .padding(18)
            .accessibilityLabel("Close")
        }
        .task {
            do {
                let localUrl = try await source.store.downloadVideoFile(
                    host: source.host,
                    path: attachment.path,
                    cwd: source.cwd ?? ""
                )
                let avPlayer = AVPlayer(url: localUrl)
                player = avPlayer
                avPlayer.play()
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

private struct PictureLightboxView: View {
    let image: UIImage
    let label: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(label)
                .accessibilityIdentifier("picture-whole")
                .onTapGesture { dismiss() }
            HStack(spacing: 12) {
                LightboxShareButton(image: image, name: label)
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
                    decodeDownsampledImage(data, maxPixelSize: 640)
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
                Image(uiImage: image)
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

    var body: some View {
        let active = shown ?? initial
        NavigationStack {
            Group {
                if loading && active == nil {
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
                        ScrollView([.horizontal, .vertical]) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .padding(16)
                        }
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
            .navigationTitle(attachment.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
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
                        decodeDownsampledImage(data)
                    }.value
                    if let decoded {
                        AttachmentPreviewCache.storeImage(decoded, host: source.host, cwd: source.cwd, path: attachment.path)
                        let next = AttachmentPreviewCache.ShownFilePreview.pageImage(decoded, Int64(data.count))
                        shown = next
                        onImageLoaded?(decoded)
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
                        decodeDownsampledImage(data, maxPixelSize: 1600)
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
