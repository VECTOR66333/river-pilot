import RiverPilotKit
import SwiftUI
import UniformTypeIdentifiers

/// Whether the clipboard holds a picture, for the attach menu's Paste. Asking
/// reads nothing from the clipboard, so the system shows no paste notice; it
/// is asked when the clipboard changes and when the app comes forward, never a frame.
@MainActor
@Observable
final class ClipboardImages {
    private(set) var available = false

    func check() {
        let has = UIPasteboard.general.hasImages
        if has != available { available = has }
    }
}

extension View {
    /// Keeps `clipboard` current while the view shows.
    func watching(_ clipboard: ClipboardImages) -> some View {
        onAppear { clipboard.check() }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in clipboard.check() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in clipboard.check() }
    }
}

extension ComposerAttacher {
    /// Attaches the pictures on the clipboard, as picked photos are attached.
    func uploadPasted(host: String, store: ThreadStore, session: ComposerSession) {
        let board = UIPasteboard.general
        guard board.hasImages else { return }
        // A screenshot or a copied file is on the clipboard as PNG or JPEG already.
        var pasted: [(data: Data, name: String, mediaType: String)] = []
        if board.numberOfItems == 1, let png = board.data(forPasteboardType: UTType.png.identifier) {
            pasted = [(png, "Pasted image.png", "image/png")]
        } else if board.numberOfItems == 1, let jpeg = board.data(forPasteboardType: UTType.jpeg.identifier) {
            pasted = [(jpeg, "Pasted image.jpg", "image/jpeg")]
        }
        let images = pasted.isEmpty ? board.images ?? [] : []
        guard !pasted.isEmpty || !images.isEmpty, let onAttached = session.beginUpload() else { return }
        Task {
            defer { session.endUpload() }
            if pasted.isEmpty {
                pasted = await Task.detached(priority: .userInitiated) {
                    images.enumerated().compactMap { index, image in
                        image.jpegData(compressionQuality: 0.9).map {
                            ($0, images.count == 1 ? "Pasted image.jpg" : "Pasted image \(index + 1).jpg", "image/jpeg")
                        }
                    }
                }.value
            }
            if pasted.isEmpty { session.uploadError = "Couldn’t read the picture on the clipboard." }
            for picture in pasted {
                do {
                    let normalized = try await Task.detached(priority: .userInitiated) {
                        try normalizePickedAttachmentForUpload(data: picture.data, name: picture.name, mediaType: picture.mediaType)
                    }.value
                    let saved = try await store.saveAttachment(
                        host: host, name: normalized.name, mediaType: normalized.mediaType, data: normalized.data)
                    AttachmentPreviewCache.primePickedAttachment(host: host, attachment: saved, data: normalized.data)
                    onAttached(saved)
                } catch is CancellationError {
                    return
                } catch {
                    session.uploadError = error.localizedDescription
                }
            }
        }
    }
}
