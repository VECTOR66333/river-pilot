import Foundation
@testable import RiverPilotKit
import SwiftUI
import Testing
import UIKit

@testable import RiverPilot

private let scrollTestEndpoint = "a12ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a771"
private let scrollTestDaemon = IrohDaemonAddress(
    endpointId: scrollTestEndpoint, relays: [], lookup: .none, addrs: ["192.0.2.25:7842"])
private let scrollTestDevice = PhoneDeviceInfo(
    platform: "ios", model: "iPhone 17", os: "iOS 26.5", appVersion: "1.0.3 (1)")

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ThreadScrollTests {
    /// `ScrollGeometry.init` derives `visibleRect` as `CGRect(origin: contentOffset, size: containerSize)`,
    /// so `containerHeight` matches the scroll view's visible bounds height (874 pt on iPhone 17).
    private func geometry(
        offsetY: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat = 116,
        bottomInset: CGFloat = 96,
        containerHeight: CGFloat = 874
    ) -> ScrollGeometry {
        ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: offsetY),
            contentSize: CGSize(width: 402, height: contentHeight),
            contentInsets: EdgeInsets(top: topInset, leading: 0, bottom: bottomInset, trailing: 0),
            containerSize: CGSize(width: 402, height: containerHeight)
        )
    }

    @Test func scrollingUpUnfollowsAndReachingBottomRefollows() {
        var follow = BottomFollow()
        let atBottom = geometry(offsetY: 2896, contentHeight: 3684)
        let scrolledUp = geometry(offsetY: 1800, contentHeight: 3684)
        #expect(BottomFollow.isNearBottom(atBottom))
        #expect(!BottomFollow.isNearBottom(scrolledUp))

        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: atBottom) == .none)
        #expect(follow.atBottom)
        #expect(follow.geometryChanged(from: atBottom, to: scrolledUp) == .none)
        #expect(!follow.atBottom)
        #expect(follow.phaseChanged(from: .interacting, to: .idle, geometry: scrolledUp) == .none)
        #expect(!follow.atBottom)

        // Scrolling back down to the bottom re-engages following.
        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: scrolledUp) == .none)
        #expect(follow.geometryChanged(from: scrolledUp, to: atBottom) == .none)
        #expect(follow.atBottom)
    }

    @Test func streamingContentGrowthWhileFollowingStaysAtBottomAndRequestsScroll() {
        var follow = BottomFollow()
        let before = geometry(offsetY: 14311, contentHeight: 15099)
        let afterStreamedItem = geometry(offsetY: 14311, contentHeight: 15281.3)
        #expect(BottomFollow.isNearBottom(before))
        #expect(!BottomFollow.isNearBottom(afterStreamedItem))

        #expect(follow.geometryChanged(from: before, to: before) == .none)
        #expect(follow.atBottom)

        // New streamed reply lays out before scrollDown runs: contentSize.height grows
        // while contentOffset.y is unchanged and the user is not scrolling.
        let effect = follow.geometryChanged(from: before, to: afterStreamedItem)
        #expect(follow.atBottom, "streaming growth must not unfollow the bottom")
        #expect(effect == .scrollToBottom)

        let scrolled = geometry(offsetY: 14493.3, contentHeight: 15281.3)
        #expect(BottomFollow.isNearBottom(scrolled))
        #expect(follow.geometryChanged(from: afterStreamedItem, to: scrolled) == .none)
        #expect(follow.atBottom)
    }

    @Test func topTrimShrinkWhileFollowingStaysAtBottomAndRequestsScroll() {
        var follow = BottomFollow()
        let before = geometry(offsetY: 9220, contentHeight: 10000)
        // pinToNewest removes a taller old entry above while a shorter new entry lands below.
        let afterTrim = geometry(offsetY: 8800, contentHeight: 9740)
        #expect(BottomFollow.isNearBottom(before))
        #expect(!BottomFollow.isNearBottom(afterTrim))

        #expect(follow.geometryChanged(from: before, to: afterTrim) == .scrollToBottom)
        #expect(follow.atBottom)
    }

    @Test func bottomInsetAndViewportShrinkWhileFollowingStayAtBottomAndRequestScroll() {
        var follow = BottomFollow()
        let before = geometry(offsetY: 2896, contentHeight: 3684, bottomInset: 96, containerHeight: 874)
        // Dictation preview or composer expansion increases bottom safe-area inset.
        let tallerComposer = geometry(offsetY: 2896, contentHeight: 3684, bottomInset: 141, containerHeight: 874)
        #expect(BottomFollow.isNearBottom(before))
        #expect(!BottomFollow.isNearBottom(tallerComposer))

        #expect(follow.geometryChanged(from: before, to: tallerComposer) == .scrollToBottom)
        #expect(follow.atBottom)

        // A strip appearing above the scroll view shrinks container height.
        let shorterViewport = geometry(offsetY: 2896, contentHeight: 3684, bottomInset: 96, containerHeight: 824)
        #expect(!BottomFollow.isNearBottom(shorterViewport))
        #expect(follow.geometryChanged(from: before, to: shorterViewport) == .scrollToBottom)
        #expect(follow.atBottom)
    }

    @Test func upwardOffsetJumpWithoutDragUnfollowsBottom() {
        var follow = BottomFollow()
        let atBottom = geometry(offsetY: 2896, contentHeight: 3684)
        // Status-bar tap animates contentOffset.y upward with no user drag phase.
        let scrolledToTop = geometry(offsetY: -116, contentHeight: 3684)
        #expect(BottomFollow.isNearBottom(atBottom))
        #expect(!BottomFollow.isNearBottom(scrolledToTop))

        #expect(follow.phaseChanged(from: .idle, to: .animating, geometry: atBottom) == .none)
        #expect(follow.geometryChanged(from: atBottom, to: scrolledToTop) == .none)
        #expect(!follow.atBottom)
    }

    @Test func jumpToBottomSurvivesMidFlightFramesAndPinToNewestShrink() {
        var follow = BottomFollow()
        let scrolledUp = geometry(offsetY: 400, contentHeight: 18000)

        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: scrolledUp) == .none)
        #expect(!follow.atBottom)
        #expect(follow.phaseChanged(from: .interacting, to: .decelerating, geometry: scrolledUp) == .none)

        // Tap Jump to the latest while still decelerating.
        follow.jumpToBottom()
        #expect(follow.atBottom)
        #expect(follow.jumpingToBottom)
        #expect(!follow.userScrolling)

        // pinToNewest() shrinks content above and shifts offset upward mid-jump.
        let shrunk = geometry(offsetY: 100, contentHeight: 8000)
        #expect(!BottomFollow.isNearBottom(shrunk))
        #expect(follow.geometryChanged(from: scrolledUp, to: shrunk) == .none)
        #expect(follow.atBottom)
        #expect(follow.jumpingToBottom)

        // Arrival at bottom clears jumpingToBottom.
        let landed = geometry(offsetY: 7220, contentHeight: 8000)
        #expect(BottomFollow.isNearBottom(landed))
        #expect(follow.geometryChanged(from: shrunk, to: landed) == .none)
        #expect(follow.atBottom)
        #expect(!follow.jumpingToBottom)
    }

    @Test func jumpToBottomRetriesOnceIfIdleSettlesAboveBottom() {
        var follow = BottomFollow()
        let scrolledUp = geometry(offsetY: 400, contentHeight: 3684)
        let shortOfBottom = geometry(offsetY: 2600, contentHeight: 3684)
        #expect(!BottomFollow.isNearBottom(shortOfBottom))

        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: scrolledUp) == .none)
        follow.jumpToBottom()

        // Animation ends before reaching the newly grown bottom: retry once.
        #expect(follow.phaseChanged(from: .animating, to: .idle, geometry: shortOfBottom) == .scrollToBottom)
        #expect(follow.atBottom)
        #expect(!follow.jumpingToBottom)
        // A second idle with no new jump does not loop.
        #expect(follow.phaseChanged(from: .animating, to: .idle, geometry: shortOfBottom) == .none)
    }

    @Test func userTouchInterruptsInFlightJumpToBottom() {
        var follow = BottomFollow()
        let scrolledUp = geometry(offsetY: 400, contentHeight: 3684)
        let midway = geometry(offsetY: 1600, contentHeight: 3684)
        let midwayAfterStream = geometry(offsetY: 1600, contentHeight: 3900)
        #expect(!BottomFollow.isNearBottom(midway))

        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: scrolledUp) == .none)
        follow.jumpToBottom()
        #expect(follow.jumpingToBottom)

        // User taps the scroll view mid-jump to stop scrolling without dragging.
        #expect(follow.phaseChanged(from: .animating, to: .tracking, geometry: midway) == .none)
        #expect(!follow.jumpingToBottom)
        #expect(!follow.atBottom)
        // A streamed item arriving before the finger lifts must not resume scrolling.
        #expect(follow.geometryChanged(from: midway, to: midwayAfterStream) == .none)
        #expect(!follow.atBottom)
        #expect(follow.phaseChanged(from: .tracking, to: .idle, geometry: midwayAfterStream) == .none)
        #expect(!follow.atBottom)
    }

    @Test func contentGrowthWhileScrolledUpDoesNotAutoScroll() {
        var follow = BottomFollow()
        let scrolledUp = geometry(offsetY: 400, contentHeight: 3684)
        let taller = geometry(offsetY: 400, contentHeight: 4200)

        #expect(follow.phaseChanged(from: .idle, to: .interacting, geometry: scrolledUp) == .none)
        #expect(follow.phaseChanged(from: .interacting, to: .idle, geometry: scrolledUp) == .none)
        #expect(!follow.atBottom)

        #expect(follow.geometryChanged(from: scrolledUp, to: taller) == .none)
        #expect(!follow.atBottom)
    }

    /// Receiving more than `TranscriptState.window` (100) live arrivals while
    /// following the bottom without user scrolling must keep `shown` trimmed
    /// to `TranscriptState.window` and keep the scroll view pinned at the foot.
    @Test func sustainedStreamingWhileFollowingKeepsWindowBoundedAndPinnedAtBottom() async throws {
        let hostId = "83ab6e39-a99e-4611-b8a1-aa01cabb3f11"
        let threadId = "t-stream-window"
        let key = ThreadKey(host: hostId, thread: threadId)
        let initialCount = TranscriptState.window
        let streamedCount = TranscriptState.window + 50
        let totalCount = initialCount + streamedCount

        let initialItems: [JSONValue] = (1...initialCount).map { seq in
            [
                "id": .string("m-\(seq)"), "threadId": .string(threadId), "kind": "assistant",
                "display": "reply", "text": .string("Initial reply \(seq)"), "state": "complete", "seq": .number(Double(seq)),
            ]
        }

        let client = FakeClient()
        let pairings = InMemoryDirectPairingStore()
        try pairings.saveAll([
            DirectPairing(iroh: scrollTestDaemon, wss: nil, hostId: hostId, hostName: "Studio Mac", device: "dev-scroll"),
        ])
        let defaults = UserDefaults(suiteName: "ai.river.pilot.scroll.\(UUID().uuidString)")!
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-scroll-\(UUID().uuidString)", isDirectory: true)
        let core = PhoneCore(
            parseLink: { try .v1(PairingLink(parsing: $0)) },
            newTransportSecret: { Data(repeating: 0x42, count: 32) },
            makeClient: { _, _, _ in client })
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings,
            transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(),
            core: core,
            device: scrollTestDevice,
            defaults: defaults,
            cacheDirectory: cache)
        model.start()

        let session = FakeSession()
        defer {
            session.shutdown()
            model.store.stop()
            try? FileManager.default.removeItem(at: cache)
        }

        var dials = client.dials.makeAsyncIterator()
        let dial = try #require(await dials.next())
        session.responder = { frame in
            guard frame["type"]?.stringValue == "call",
                let id = frame["id"],
                let host = frame["host"]
            else { return nil }
            switch frame["call"]?.stringValue {
            case "snapshot":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": [
                        "threads": [[
                            "id": .string(threadId), "title": "Streaming thread", "cwd": "/tmp", "model": "test-model",
                            "placement": "active", "position": 0, "status": "running", "unread": false,
                            "lastUsedAt": "2026-12-16T20:00:00Z",
                        ]],
                        "items": [], "queued": [], "alerts": [:],
                    ],
                ]
            case "transcript_page":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threadId": .string(threadId), "items": .array(initialItems), "before": .null],
                ]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        dial.give(.welcomed(
            session: session,
            welcome: IrohWelcome(
                device: "dev-scroll", hostId: hostId, hostName: "Studio Mac",
                relays: [], lookup: .none, addrs: scrollTestDaemon.addrs, wss: nil)))
        let hostsFrame: JSONValue = [
            "type": "hosts",
            "hosts": [["id": .string(hostId), "name": "Studio Mac", "protocol": 1, "version": "1.0"]],
        ]
        session.deliver(.frame(String(decoding: try JSONCoding.encoder.encode(hostsFrame), as: UTF8.self)))

        let controller = UIHostingController(rootView: NavigationStack { ThreadView(model: model, key: key) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            window.windowScene = scene
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func pump(_ milliseconds: Int = 30) async {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(milliseconds))
            controller.view.layoutIfNeeded()
        }

        let loadDeadline = Date().addingTimeInterval(5)
        while !(model.store.transcript(key).loaded && model.store.transcript(key).shown.count == initialCount) && Date() < loadDeadline {
            await pump()
        }
        #expect(model.store.transcript(key).loaded)
        #expect(model.store.transcript(key).shown.count == TranscriptState.window)

        // Stream 150 new replies (> TranscriptState.window) without any user scrolling.
        for seq in (initialCount + 1)...totalCount {
            let payload: JSONValue = [
                "kind": "item", "threadId": .string(threadId),
                "item": [
                    "id": .string("m-\(seq)"), "threadId": .string(threadId), "kind": "assistant",
                    "display": "reply", "text": .string("Streamed reply \(seq) with enough words to grow content height."),
                    "state": "complete", "seq": .number(Double(seq)),
                ],
            ]
            model.store.apply(.event(host: hostId, event: "river-pilot-event", payload: payload))
            if seq % 10 == 0 { await pump(20) }
        }

        let trimDeadline = Date().addingTimeInterval(5)
        while model.store.transcript(key).shown.count != TranscriptState.window && Date() < trimDeadline {
            await pump()
        }
        await pump(100)

        let transcript = model.store.transcript(key)
        #expect(transcript.items.count == totalCount)
        #expect(transcript.scrollAnchor == nil)
        #expect(transcript.shown.count == TranscriptState.window, "window must stay trimmed during sustained streaming")
        #expect(transcript.shown.first?.id == "m-\(totalCount - TranscriptState.window + 1)")
        #expect(transcript.shown.last?.id == "m-\(totalCount)")

        let scrollViews = findViews(in: controller.view, matching: UIScrollView.self)
            .filter { $0.contentSize.height > $0.bounds.height }
        let scrollView = try #require(scrollViews.first)
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - scrollView.adjustedContentInset.bottom
        #expect(
            visibleBottom >= scrollView.contentSize.height - BottomFollow.tolerance,
            "scroll view stayed at bottom (\(visibleBottom) vs \(scrollView.contentSize.height))")
    }

    private func findViews<T: UIView>(in root: UIView, matching type: T.Type) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for child in root.subviews { found.append(contentsOf: findViews(in: child, matching: type)) }
        return found
    }
}
