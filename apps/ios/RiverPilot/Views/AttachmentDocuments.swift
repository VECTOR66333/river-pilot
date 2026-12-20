import QuickLook
import RiverPilotKit
import SwiftUI
import UIKit

/// Let Files choose the destination, including On My iPhone. Always copy: a
/// cancelled picker must leave the file available to the still-open preview.
struct SaveToFilesButton: View {
    var lightbox = false
    var canPrepare = true
    let prepare: () async throws -> AttachmentFile
    @State private var exporting: AttachmentFile?
    @State private var preparing = false
    @State private var failed = false

    var body: some View {
        Button { preparing = true } label: {
            Label("Save to Files", systemImage: "arrow.down.to.line")
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .foregroundStyle(lightbox ? Color.white : Color.primary)
                .frame(width: 36, height: 36)
                .background(lightbox ? Color.white.opacity(0.18) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("attachment-save")
        // Losing the connection must not dismiss a picker that already owns a local file.
        .disabled(preparing || !canPrepare)
        .opacity(canPrepare || preparing ? 1 : 0)
        .accessibilityHidden(!canPrepare && !preparing)
        .overlay { if preparing { ProgressView() } }
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            do {
                let file = try await prepare()
                try Task.checkCancellation()
                exporting = file
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .sheet(item: $exporting) { file in ExportPicker(file: file).ignoresSafeArea() }
        .alert("Couldn’t prepare the original file", isPresented: $failed) {
            Button("Try Again") { preparing = true }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct ExportPicker: UIViewControllerRepresentable {
    let file: AttachmentFile
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

/// The enclosing sheet owns navigation and Save, including for file types that
/// Quick Look can't display. The data source must outlive the controller's reads.
struct AttachmentQuickLook: UIViewControllerRepresentable {
    let file: AttachmentFile

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: AttachmentFile
        init(file: AttachmentFile) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            file.url as NSURL
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}
