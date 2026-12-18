import Foundation
import RiverPilotKit
import Testing

@testable import RiverPilot

@MainActor
private final class FakeScheduler: RefreshScheduling {
    var submitted: [RefreshKind] = []
    var cancelled: [RefreshKind] = []
    func submit(_ kind: RefreshKind) { submitted.append(kind) }
    func cancel(_ kind: RefreshKind) { cancelled.append(kind) }
}

@MainActor
private final class FakeRun: RefreshRun {
    var completions: [Bool] = []
    private var expire: (@Sendable () -> Void)?
    func onExpire(_ handler: @escaping @Sendable () -> Void) { expire = handler }
    func complete(success: Bool) { completions.append(success) }
    func expireNow() { expire?() }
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
struct BackgroundRefreshTests {
    /// The names the system launches the app for are the ones its Info.plist permits.
    @Test func theRunsAreTheOnesTheAppDeclares() throws {
        let permitted = try #require(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
        #expect(Set(permitted) == Set(RefreshKind.allCases.map(\.rawValue)))
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(Set(modes) == ["fetch", "processing"], "and no remote notifications: nothing is pushed to the app")
        #expect(RefreshKind.refresh.earliest == 15 * 60)
        #expect(RefreshKind.sync.earliest == 30 * 60)
    }

    @Test func aRunSyncsThenCompletesOnceAndAsksForTheNext() async {
        for reached in [true, false] {
            let scheduler = FakeScheduler()
            let run = FakeRun()
            var budgets: [Duration] = []
            let refresh = BackgroundRefresh(
                scheduler: scheduler, wanted: { true },
                sync: {
                    budgets.append($0)
                    return reached
                })
            await refresh.run(.refresh, run).value
            #expect(run.completions == [reached])
            #expect(budgets == [RefreshKind.refresh.budget])
            #expect(scheduler.submitted == [.refresh, .sync], "the next runs are asked for before the work")
            // The system ending a run that is done changes nothing.
            run.expireNow()
            try? await Task.sleep(for: .milliseconds(50))
            #expect(run.completions == [reached])
        }
    }

    /// A run the system ends early stops waiting, and completes even if its sync never returns.
    @Test func aRunEndedEarlyStillCompletesOnce() async {
        let scheduler = FakeScheduler()
        let run = FakeRun()
        var cancelled = false
        let refresh = BackgroundRefresh(
            scheduler: scheduler, wanted: { true },
            sync: { _ in
                // A sync that hears the cancellation and takes its time over it.
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                cancelled = true
                try? await Task.sleep(for: .milliseconds(200), tolerance: .zero)
                return true
            },
            sleep: { _ in })
        let work = refresh.run(.sync, run)
        run.expireNow()
        #expect(await until { !run.completions.isEmpty })
        #expect(run.completions == [false])
        await work.value
        #expect(cancelled)
        #expect(run.completions == [false], "the sync's own end does not complete it again")
        #expect(scheduler.submitted == [.refresh, .sync])
    }

    /// With no computer paired, or in the sample, nothing is fetched and nothing is asked for.
    @Test func nothingRunsWithNothingToFetch() async {
        let scheduler = FakeScheduler()
        let run = FakeRun()
        var synced = false
        let refresh = BackgroundRefresh(
            scheduler: scheduler, wanted: { false },
            sync: { _ in
                synced = true
                return true
            })
        await refresh.run(.refresh, run).value
        #expect(run.completions == [true])
        #expect(!synced)
        #expect(scheduler.submitted.isEmpty)
        #expect(scheduler.cancelled == [.refresh, .sync])
    }

    /// The sample's model pairs with nothing, so a sync of it asks no computer.
    @Test func theSampleIsNeverSynced() async {
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(),
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("refresh-sample-\(UUID().uuidString)", isDirectory: true),
            isSample: true)
        var flushed = false
        #expect(await model.backgroundSync(budget: .seconds(15)) { flushed = true })
        #expect(!flushed)
    }
}
