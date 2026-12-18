import BackgroundTasks
import Foundation
import os

/// The two kinds of background run iOS grants the app, when it chooses to. Their names are
/// listed in the app's Info.plist (`BGTaskSchedulerPermittedIdentifiers`).
nonisolated enum RefreshKind: String, CaseIterable, Sendable {
    /// A short run, as often as iOS finds the app worth it.
    case refresh = "ai.river.pilot.refresh"
    /// A longer one, when the phone is idle and has a network.
    case sync = "ai.river.pilot.sync"

    /// The soonest the system may start it, in seconds from when it is asked for.
    var earliest: TimeInterval {
        switch self {
        case .refresh: 15 * 60
        case .sync: 30 * 60
        }
    }

    /// How long a run waits for the computers, well inside what the system allows it
    /// (about half a minute for a refresh), so that the connections pause before its limit.
    var budget: Duration {
        switch self {
        case .refresh: .seconds(15)
        case .sync: .seconds(40)
        }
    }
}

/// Asks the system for a later run: `BGTaskScheduler`, or a test's own.
protocol RefreshScheduling {
    func submit(_ kind: RefreshKind)
    func cancel(_ kind: RefreshKind)
}

/// One run the system started: `BGTask`, or a test's own.
protocol RefreshRun: AnyObject {
    /// `handler` is called, on any thread, when the system ends the run early.
    func onExpire(_ handler: @escaping @Sendable () -> Void)
    func complete(success: Bool)
}

struct SystemRefreshScheduler: RefreshScheduling {
    private static let log = Logger(subsystem: "ai.river.pilot", category: "background-refresh")

    func submit(_ kind: RefreshKind) {
        let request: BGTaskRequest
        switch kind {
        case .refresh:
            request = BGAppRefreshTaskRequest(identifier: kind.rawValue)
        case .sync:
            let processing = BGProcessingTaskRequest(identifier: kind.rawValue)
            processing.requiresNetworkConnectivity = true
            processing.requiresExternalPower = false
            request = processing
        }
        request.earliestBeginDate = Date(timeIntervalSinceNow: kind.earliest)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // The user turned Background App Refresh off, or this is a simulator: there is nothing to tell them.
            Self.log.debug("could not schedule \(kind.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func cancel(_ kind: RefreshKind) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: kind.rawValue)
    }
}

private final class SystemRefreshRun: RefreshRun {
    private nonisolated(unsafe) let task: BGTask

    nonisolated init(_ task: BGTask) {
        self.task = task
    }

    func onExpire(_ handler: @escaping @Sendable () -> Void) {
        task.expirationHandler = handler
    }

    func complete(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}

/// Fetches what the paired computers hold while the app is closed, when iOS lets it, so
/// that an alert due is posted from the phone itself. There is no push service: how often
/// this runs is the system's choice, and an alert can be late.
final class BackgroundRefresh {
    /// How long a run the system ended early has to pause its connections before it is reported done regardless.
    static let expiryAllowance: Duration = .seconds(2)

    private let scheduler: any RefreshScheduling
    /// Whether there is anything to fetch: a computer is paired, and the app is not showing its sample.
    private let wanted: () -> Bool
    /// Connects, syncs, posts the alerts due and pauses again, within the time given. False when a computer was not reached.
    private let sync: (Duration) async -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        scheduler: any RefreshScheduling = SystemRefreshScheduler(),
        wanted: @escaping () -> Bool,
        sync: @escaping (Duration) async -> Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.scheduler = scheduler
        self.wanted = wanted
        self.sync = sync
        self.sleep = sleep
    }

    /// Tells the system which runs to launch the app for. It must be called before the app
    /// finishes launching, and once: `handler` gets each run, on the main actor.
    static func register(_ handler: @escaping @MainActor (RefreshKind, any RefreshRun) -> Void) {
        for kind in RefreshKind.allCases {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: kind.rawValue, using: .main) { task in
                nonisolated(unsafe) let task = task
                MainActor.assumeIsolated { handler(kind, SystemRefreshRun(task)) }
            }
        }
    }

    /// Asks for the next runs, or for none while there is nothing to fetch.
    func schedule() {
        for kind in RefreshKind.allCases {
            if wanted() { scheduler.submit(kind) } else { scheduler.cancel(kind) }
        }
    }

    /// Carries out one run. Whatever happens, the next is asked for and `run` is completed, once:
    /// the sync's end and the system's early end both report on the main actor, where `Once` lives.
    @MainActor
    @discardableResult
    func run(_ kind: RefreshKind, _ run: any RefreshRun) -> Task<Void, Never> {
        schedule()
        let done = Once { run.complete(success: $0) }
        guard wanted() else {
            done(true)
            return Task {}
        }
        let sync = self.sync
        let work = Task { @MainActor in
            let reached = await sync(kind.budget)
            done(reached && !Task.isCancelled)
        }
        let sleep = self.sleep
        run.onExpire {
            Task { @MainActor in
                // The sync stops waiting and pauses its connections; it is not waited for past the system's patience.
                work.cancel()
                try? await sleep(Self.expiryAllowance)
                done(false)
            }
        }
        return work
    }
}

/// Calls its action the first time only. It is the main actor's alone, so no two callers
/// can both find the action still there.
@MainActor
private final class Once {
    private var action: ((Bool) -> Void)?

    init(_ action: @escaping (Bool) -> Void) {
        self.action = action
    }

    func callAsFunction(_ value: Bool) {
        let action = self.action
        self.action = nil
        action?(value)
    }
}
