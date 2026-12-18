import Foundation
import RiverPilotKit
import Testing

@testable import RiverPilot

/// A clock the test moves: it records each wait asked of it and ends them only when told.
nonisolated private final class HeldClock: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [Duration] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var asked: [Duration] { lock.withLock { waits } }

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in
            lock.withLock {
                waits.append(duration)
                waiting.append(continuation)
            }
        }
        try Task.checkCancellation()
    }

    /// Ends every wait under way, as their time passing would.
    func pass() {
        let due = lock.withLock {
            defer { waiting = [] }
            return waiting
        }
        for continuation in due { continuation.resume() }
    }
}

@MainActor
private func until(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BackgroundGraceTests {
    /// A model paired with one computer it never reaches, on the test's clock.
    private func model(_ clock: HeldClock, remaining: TimeInterval = .greatestFiniteMagnitude) throws -> AppModel {
        let suite = "background-grace-\(UUID().uuidString)"
        let core = PhoneCore(
            parseLink: { .v1(try PairingLink(parsing: $0)) }, newTransportSecret: { Data(repeating: 0x21, count: 32) },
            makeClient: { _, _, _ in FakeClient() })
        let paired = DirectPairing(iroh: fakeDaemon, wss: nil, hostId: "h1", hostName: "Ada's Mac", device: "d1")
        return AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()), pairings: InMemoryDirectPairingStore([paired]),
            transportKeys: InMemoryTransportKeyStore(), removals: InMemoryPendingRemovalStore(), core: core,
            device: PhoneDeviceInfo(platform: "ios", model: "iPhone 17 Pro", os: "iOS 27.1", appVersion: "1.4 (812)"),
            sleep: { try await clock.sleep($0) }, defaults: try #require(UserDefaults(suiteName: suite)),
            backgroundTimeRemaining: { remaining }, appInBackground: { false },
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true),
            autoDirectPair: false)
    }

    /// The connections stay for twenty-five seconds after the user leaves, and pause only then.
    @Test func theConnectionsStayForTheGracePeriodThenPause() async throws {
        let clock = HeldClock()
        let model = try model(clock)
        var paused = false
        model.onBackgroundCleanupEnded = { paused = true }
        model.backgrounded()
        #expect(await until { !clock.asked.isEmpty })
        #expect(clock.asked == [.seconds(25)])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!paused, "nothing pauses within the grace period")
        clock.pass()
        #expect(await until { paused })
    }

    /// Where the system allows less, the pause starts early enough to end before its limit.
    @Test func theGraceEndsBeforeTheSystemsLimit() async throws {
        let clock = HeldClock()
        #expect(try model(clock, remaining: 30).backgroundGrace(.seconds(25)) == .seconds(25))
        #expect(try model(clock, remaining: 12).backgroundGrace(.seconds(25)) == .seconds(7))
        #expect(try model(clock, remaining: 3).backgroundGrace(.seconds(25)) == .zero)
        #expect(try model(clock).backgroundGrace(.seconds(25)) == .seconds(25), "in the foreground the system sets no limit")
        let short = try model(clock, remaining: 12)
        short.backgrounded()
        #expect(await until { !clock.asked.isEmpty })
        #expect(clock.asked == [.seconds(7)])
    }

    /// Coming back within the grace period keeps the connections: the pause never runs.
    @Test func comingBackWithinTheGraceKeepsTheConnections() async throws {
        let clock = HeldClock()
        let model = try model(clock)
        var paused = false
        model.onBackgroundCleanupEnded = { paused = true }
        model.backgrounded()
        #expect(await until { !clock.asked.isEmpty })
        model.foregrounded()
        clock.pass()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!paused)
    }

    /// Work that needs the connections holds the pause off, and pauses them itself when it ends.
    @Test func backgroundWorkHoldsThePauseUntilItEnds() async throws {
        let clock = HeldClock()
        let model = try model(clock)
        var pauses = 0
        model.onBackgroundCleanupEnded = { pauses += 1 }
        model.backgrounded()
        #expect(await until { !clock.asked.isEmpty })
        var release: CheckedContinuation<Void, Never>?
        var returned = false
        let work = Task {
            await model.withBackgroundConnection {
                await withCheckedContinuation { release = $0 }
            }
            returned = true
        }
        #expect(await until { release != nil })
        // The grace period ends while the work is under way.
        clock.pass()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(pauses == 0)
        release?.resume()
        #expect(await until { pauses == 1 })
        await work.value
        #expect(returned, "it returns once the connections are paused")
        #expect(pauses == 1)
    }
}
