import AVFoundation
import SwiftUI

/// What the camera reads, sorted: a pairing link once, however long the code
/// stays in view, and any other code as not ours.
struct PairingScans: Equatable {
    enum Reading: Equatable {
        case link(String)
        case notPairing
        /// The code just read, still in view.
        case seen
    }

    private var last: String?

    /// Whether the code last read was a pairing link, which is not taken again by itself.
    var holdsLink: Bool { last.map(Self.isLink) ?? false }

    mutating func read(_ text: String) -> Reading {
        guard text != last else { return .seen }
        last = text
        return Self.isLink(text) ? .link(text) : .notPairing
    }

    /// Takes the same code again: the user cancelled, or asked to try again.
    mutating func reset() { last = nil }

    private static func isLink(_ text: String) -> Bool { text.lowercased().hasPrefix("river-pilot:") }
}

/// Whether this phone can scan.
enum PairingCamera: Equatable {
    /// The user has not answered iOS's camera question yet.
    case asking
    case ready
    /// The user, or a restriction, keeps the camera from River Pilot.
    case refused
    /// No camera here, as in the simulator.
    case missing

    /// Asks for the camera the first time; after that iOS answers at once.
    static func request() async -> PairingCamera {
        guard AVCaptureDevice.default(for: .video) != nil else { return .missing }
        return await AVCaptureDevice.requestAccess(for: .video) ? .ready : .refused
    }
}

/// The back camera's live picture, reporting each QR code it reads. Frames
/// stay on the phone: nothing is recorded, and only a code's text leaves here.
struct PairingScanner: UIViewRepresentable {
    /// Off while a pairing runs, so the camera stops.
    let running: Bool
    let found: @MainActor (String) -> Void

    func makeCoordinator() -> QRCapture { QRCapture() }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.videoGravity = .resizeAspectFill
        view.preview.session = context.coordinator.session
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        context.coordinator.found = found
        context.coordinator.run(running)
    }

    static func dismantleUIView(_ view: PreviewView, coordinator: QRCapture) {
        coordinator.found = nil
        coordinator.run(false)
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// The capture session behind the scanner. Starting and stopping it blocks,
/// so both run on a queue of their own, in order, never on the main thread.
@MainActor
final class QRCapture: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    /// Configured and started only on `queue`.
    nonisolated(unsafe) let session = AVCaptureSession()
    nonisolated private let queue = DispatchQueue(label: "ai.river.pilot.pairing-scanner")
    var found: (@MainActor (String) -> Void)?
    private var running = false

    func run(_ on: Bool) {
        guard on != running else { return }
        running = on
        queue.async { [self] in
            if on {
                configure()
                session.startRunning()
            } else {
                session.stopRunning()
            }
        }
    }

    nonisolated private func configure() {
        guard session.inputs.isEmpty, let camera = AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: camera)
        else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let output = AVCaptureMetadataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection
    ) {
        let texts = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        // Delivered on the main queue, as asked above.
        MainActor.assumeIsolated {
            guard running else { return }
            texts.forEach { found?($0) }
        }
    }
}
