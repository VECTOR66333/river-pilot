@testable import RiverPilot
import RiverPilotKit
import SwiftUI
import Testing
import UIKit

@MainActor
struct AttachmentRenderTests {
    @Test func rendersSentAttachmentsBelowUserBubble() throws {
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
        AttachmentPreviewCache.storeImage(sampleImage, host: "mac", cwd: "/repo", path: "/att/shot.png")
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

        try RenderPreview.write("user-bubble-attachments") {
            UserBubble(
                text: "Here are the project files and screenshot:",
                attachments: attachments
            )
            .environment(\.attachmentSource, source)
        }
    }
}
