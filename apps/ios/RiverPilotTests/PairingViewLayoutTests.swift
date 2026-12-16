import RiverPilotKit
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import RiverPilot

private let layoutV2Code = Data(repeating: 0x7E, count: 32).base64URL
private let layoutV2Link = "river-pilot://pair?v=2&node=\(fakeDaemon.endpointId)&code=\(layoutV2Code)&host=h1&name=Ada%27s%20Mac"

/// The pairing wizard: an attempt under way fits an iPhone 17's screen
/// (402×874 pt), the toy desktop walks its steps in order, and the scanner
/// takes a code once.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PairingViewLayoutTests {
    private static let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
    /// Margin reserved at the bottom of the screen for the home indicator.
    private static let bottomInset: CGFloat = 54

    private func makeModel(client: FakeClient) -> AppModel {
        let core = PhoneCore(
            parseLink: { text in
                guard text == layoutV2Link else { return .v1(try PairingLink(parsing: text)) }
                return .v2(IrohPairingLink(daemon: fakeDaemon, code: layoutV2Code, host: "h1", name: "Ada's Mac"))
            },
            newTransportSecret: { Data(repeating: 0x11, count: 32) },
            makeClient: { _, _, _ in client })
        return AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: InMemoryDirectPairingStore(),
            transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(),
            core: core,
            device: PhoneDeviceInfo(platform: "ios", model: "iPhone 17", os: "iOS 27.2", appVersion: "1.0"),
            sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
    }

    /// How tall an attempt's page stands at its least, its picture given no room.
    private func progressHeight(_ model: AppModel) -> CGFloat {
        UIHostingController(rootView: PairingProgress(model: model))
            .sizeThatFits(in: CGSize(width: Self.viewport.width, height: 0)).height
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
            await Task.yield()
        }
        return true
    }

    /// The digits, what to do with them, and Cancel are on screen without scrolling.
    @Test func anAttemptFitsOnScreenInEveryState() async throws {
        let client = FakeClient()
        let model = makeModel(client: client)
        defer { model.cancelPairing() }
        // Below the status bar and an inline navigation bar.
        let room = Self.viewport.height - 116 - Self.bottomInset

        model.pair(link: layoutV2Link)
        var dials = client.dials.makeAsyncIterator()
        var dial = try #require(await dials.next())
        try #require(await waitUntil { model.pairingState == .pairing(name: "Ada's Mac", offline: nil) })
        #expect(progressHeight(model) < room)

        dial.fail(.unreachable("No route"))
        try #require(await waitUntil {
            if case .pairing(_, let offline) = model.pairingState { return offline != nil }
            return false
        })
        #expect(progressHeight(model) < room)

        model.cancelPairing()
        model.pair(link: layoutV2Link)
        dial = try #require(await dials.next())
        dial.give(.awaitingApproval(digits: "418207"))
        try #require(await waitUntil { model.pairingState == .awaitingApproval(name: "Ada's Mac", digits: "418207") })
        #expect(progressHeight(model) < room)
        try render("pairing-confirm-small", PairingView(model: model), size: CGSize(width: 375, height: 667))
        try render("pairing-confirm", PairingView(model: model))
    }

    @Test func everyPageRenders() throws {
        let model = makeModel(client: FakeClient())
        try render("pairing-welcome", PairingView(model: model))
        try render("pairing-computer", PairingView(model: model, page: .computer))
        try render("pairing-scan", PairingView(model: model, page: .scan))
        let small = CGSize(width: 375, height: 667)
        try render("pairing-welcome-small", PairingView(model: model), size: small)
        try render("pairing-computer-small", PairingView(model: model, page: .computer), size: small)
        try render("pairing-computer-large-text", PairingView(model: model, page: .computer), text: .accessibility3)
        for beat in [PairingDemoBeat.phones, .pair, .code] {
            try RenderPreview.write("pairing-demo-\(beat)") { PairingDesktopDemo(beat: beat).frame(width: 361, height: 372) }
        }
    }

    private func render(
        _ name: String, _ view: PairingView, size: CGSize = Self.viewport.size, text: DynamicTypeSize = .large
    ) throws {
        try RenderPreview.write(name, width: size.width) {
            NavigationStack { view }.dynamicTypeSize(text).frame(width: size.width, height: size.height).padding(-16)
        }
    }

    /// The toy shows the steps in the list's order, then starts over.
    @Test func theToyDesktopWalksTheStepsInOrder() {
        var beat = PairingDemoBeat.start
        var steps = [beat.step]
        while beat.next != .start {
            beat = beat.next
            if beat.step != steps.last { steps.append(beat.step) }
        }
        #expect(steps == [1, 2])
        #expect(beat == .code && beat.phonesOpen)
        #expect(!PairingDemoBeat.toPhones.phonesOpen)
    }

    /// The camera reports a code many times a second; a link pairs once.
    @Test func aCodeInViewIsTakenOnce() {
        var scans = PairingScans()
        #expect(scans.read("https://example.com") == .notPairing)
        #expect(!scans.holdsLink)
        #expect(scans.read(layoutV2Link) == .link(layoutV2Link))
        #expect(scans.holdsLink)
        #expect(scans.read(layoutV2Link) == .seen)
        #expect(scans.read("RIVER-PILOT://pair?v=2") == .link("RIVER-PILOT://pair?v=2"))
        scans.reset()
        #expect(!scans.holdsLink)
        #expect(scans.read(layoutV2Link) == .link(layoutV2Link))
    }
}
