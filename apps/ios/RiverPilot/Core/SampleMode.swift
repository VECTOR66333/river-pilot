import Foundation
import Observation
import UIKit
import RiverPilotKit

/// Trying the app with no computer, which only the demo link opens: a second `AppModel`, paired with a
/// `SampleComputer` in memory. It shares nothing with the user's own model,
/// which stays connected meanwhile: its keys and pairing are in memory, its
/// settings, cache and outbox are its own, and all of it goes on leaving.
@MainActor
@Observable
final class SampleMode {
    /// The sample's model while the user is in it.
    private(set) var model: AppModel?
    /// The user left the sample to pair a computer: pairing opens on its first step, not the welcome.
    var pairing = false
    /// Taking App Store screenshots: the computer has a plain name and no page offers the way out.
    let capturing: Bool

    /// The demo link, in a pairing link's place. No page mentions it: App Review's notes
    /// give it to a reviewer, who has no computer to pair with.
    static let link = "river-pilot://pair?demo"

    /// Whether `text`, opened, pasted or scanned, is the demo link.
    static func isLink(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == link
    }

    private static let suite = "river-pilot-sample"
    static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true) }

    init() {
        #if DEBUG
            capturing = CommandLine.arguments.contains("-app-store-screenshots")
        #else
            capturing = false
        #endif
        if capturing { enter() }
    }

    func enter() {
        guard model == nil else { return }
        clear()
        let computer = SampleComputer(name: capturing ? "Studio Mac" : "Sample computer")
        if let game = UIImage(named: "SampleGame") {
            AttachmentPreviewCache.storeImage(ChatPicture(game), host: SampleComputer.hostId, cwd: nil, path: SampleComputer.gamePicturePath)
        }
        let opener = computer.opener
        let defaults = UserDefaults(suiteName: Self.suite) ?? .standard
        // It opens as light or dark, and in the theme, the app is; a change made in it stays in it.
        if let appearance = UserDefaults.standard.string(forKey: Appearance.key) { defaults.set(appearance, forKey: Appearance.key) }
        if let palette = UserDefaults.standard.string(forKey: PaletteID.key) { defaults.set(palette, forKey: PaletteID.key) }
        if UserDefaults.standard.bool(forKey: Theme.pureBlackKey) { defaults.set(true, forKey: Theme.pureBlackKey) }
        pairing = false
        let sample = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(computer.pairing),
            transportKeys: InMemoryTransportKeyStore(), removals: InMemoryPendingRemovalStore(),
            transport: { _ in opener }, defaults: defaults,
            cacheDirectory: Self.folder.appendingPathComponent("sync", isDirectory: true),
            outboxFile: Self.folder.appendingPathComponent("outbox.json"), isSample: true, autoDirectPair: false)
        model = sample
        sample.start()
    }

    /// Leaves the sample for the steps that pair a computer, past the welcome.
    func leaveToPair() {
        pairing = true
        leave()
    }

    func leave() {
        guard let left = model else { return }
        model = nil
        left.store.stop()
        clear()
    }

    private func clear() {
        UserDefaults.standard.removePersistentDomain(forName: Self.suite)
        try? FileManager.default.removeItem(at: Self.folder)
    }
}
