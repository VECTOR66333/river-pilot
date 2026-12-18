import Foundation
import Observation
import os

/// How a request to Mixpanel ended.
public enum UsageOutcome: Equatable, Sendable {
    case sent
    /// Mixpanel turned the events down: they are dropped, not sent again.
    case refused(Int)
    /// A network error, a timeout, a 5xx or a 429: sent again later.
    case retry
}

/// Usage analytics: which pages are shown and which actions are taken, sent
/// to the build's Mixpanel project (docs/privacy.md, "Usage analytics").
///
/// On in every build that names a project token, with no setting and nothing
/// shown in the app. A build that names none sends nothing: `track` makes,
/// queues and stores nothing, and there is no install id. The install id is
/// random, made the first time such a build runs, and kept until the app is
/// deleted. Events wait in memory only. Errors go to the log and are never
/// shown.
@MainActor
@Observable
public final class UsageAnalytics {
    public typealias Transport = @Sendable (URLRequest) async -> UsageOutcome

    public static let installKey = "usageAnalyticsInstall"
    /// Mixpanel's US ingestion API. `ip=0` tells it not to derive a location from the address.
    public static let endpoint = URL(string: "https://api.mixpanel.com/track?ip=0&verbose=1")!
    /// Mixpanel's `/track` refuses events older than five days.
    static let oldest: TimeInterval = 5 * 24 * 60 * 60
    static let batch = 50
    static let mostWaiting = 500

    /// Whether this build names a project to send to. Without one nothing is sent.
    public var isOn: Bool { token != nil }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let token: String?
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let transport: Transport
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let flushAfter: Duration
    @ObservationIgnored private let retryAfter: Duration
    @ObservationIgnored private var install: String?
    @ObservationIgnored private var waiting: [Waiting] = []
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var opened = false
    @ObservationIgnored private var lastScreen: (UsageEvent.Screen, Date)?
    private nonisolated static let log = Logger(subsystem: "ai.river.pilot", category: "usage")

    private struct Waiting {
        let id: String
        let at: Date
        let json: [String: Any]
    }

    /// `token` is the build's project token (`RIVER_PILOT_MIXPANEL_TOKEN`); anything that is not one counts as none.
    public init(
        defaults: UserDefaults,
        token: String?,
        appVersion: String = "",
        transport: @escaping Transport = UsageAnalytics.post,
        now: @escaping @Sendable () -> Date = { Date() },
        flushAfter: Duration = .seconds(10),
        retryAfter: Duration = .seconds(120)
    ) {
        self.defaults = defaults
        self.token = Self.projectToken(token)
        self.appVersion = appVersion
        self.transport = transport
        self.now = now
        self.flushAfter = flushAfter
        self.retryAfter = retryAfter
        guard self.token != nil else { return }
        if let kept = defaults.string(forKey: Self.installKey), !kept.isEmpty {
            install = kept
        } else {
            let id = UUID().uuidString.lowercased()
            install = id
            defaults.set(id, forKey: Self.installKey)
        }
    }

    /// Usage analytics that send nothing: the sample computer's.
    public static func unavailable(defaults: UserDefaults) -> UsageAnalytics {
        UsageAnalytics(defaults: defaults, token: nil)
    }

    /// A Mixpanel project token, 32 hex digits, or `nil` for anything else,
    /// such as the unset build setting's empty string.
    public nonisolated static func projectToken(_ raw: String?) -> String? {
        guard let token = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            token.count == 32, token.allSatisfy(\.isHexDigit)
        else { return nil }
        return token
    }

    /// The app reached the screen: opened the first time, brought forward after.
    public func appBecameActive() {
        track(opened ? .appForegrounded : .appOpened)
        opened = true
    }

    /// The app left the screen: what waits is sent now, while iOS still lets it.
    public func appEnteredBackground() {
        guard isOn, !waiting.isEmpty else { return }
        timer?.cancel()
        timer = Task { [weak self] in await self?.flush() }
    }

    public func track(_ event: UsageEvent) {
        guard isOn, let token, let install else { return }
        guard UsageAllowlist.allows(event) else {
            assertionFailure("\(event.name) is not on the usage allowlist")
            return
        }
        let at = now()
        if case .viewOpened(let screen) = event {
            // A page that appears twice in one moment, as a sheet's does, was opened once.
            if let last = lastScreen, last.0 == screen, at.timeIntervalSince(last.1) < 1 { return }
            lastScreen = (screen, at)
        }
        let id = UUID().uuidString.lowercased()
        var properties: [String: Any] = event.properties.mapValues(\.json)
        properties["token"] = token
        properties["distinct_id"] = "$device:\(install)"
        properties["$device_id"] = install
        properties["time"] = Int((at.timeIntervalSince1970 * 1000).rounded())
        properties["$insert_id"] = id
        properties["$os"] = "iOS"
        if !appVersion.isEmpty { properties["$app_version_string"] = appVersion }
        waiting.append(Waiting(id: id, at: at, json: ["event": event.name, "properties": properties]))
        if waiting.count > Self.mostWaiting { waiting.removeFirst(waiting.count - Self.mostWaiting) }
        if waiting.count >= Self.batch {
            timer?.cancel()
            timer = Task { [weak self] in await self?.flush() }
        } else if timer == nil {
            schedule(after: flushAfter)
        }
    }

    /// How many events wait to be sent.
    public var waitingCount: Int { waiting.count }

    private func schedule(after delay: Duration) {
        timer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    /// Sends what waits, a batch at a time. Each event keeps its `$insert_id`
    /// through every retry, so Mixpanel keeps it once.
    public func flush() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        timer = nil
        while isOn, !waiting.isEmpty {
            let oldest = now().addingTimeInterval(-Self.oldest)
            waiting.removeAll { $0.at < oldest }
            let batch = Array(waiting.prefix(Self.batch))
            guard !batch.isEmpty, let body = try? JSONSerialization.data(withJSONObject: batch.map(\.json)) else { return }
            var request = URLRequest(url: Self.endpoint)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            // The system's own would name the app's build and the iOS version.
            request.setValue("river-pilot-ios", forHTTPHeaderField: "User-Agent")
            let outcome = await transport(request)
            let ids = Set(batch.map(\.id))
            switch outcome {
            case .sent:
                waiting.removeAll { ids.contains($0.id) }
            case .refused(let status):
                Self.log.debug("Mixpanel refused \(batch.count) usage events: \(status)")
                waiting.removeAll { ids.contains($0.id) }
            case .retry:
                Self.log.debug("Usage events not sent; trying again later")
                if timer == nil { schedule(after: retryAfter) }
                return
            }
        }
    }

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Posts to Mixpanel with `URLSession`: no SDK, no cookie, no cache.
    public nonisolated static let post: Transport = { request in
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else {
            return .retry
        }
        return outcome(status: http.statusCode, body: data)
    }

    /// What Mixpanel's answer means. With `verbose=1` a refusal can come as a 200 whose `status` is 0.
    public nonisolated static func outcome(status: Int, body: Data) -> UsageOutcome {
        if status == 429 || (500..<600).contains(status) { return .retry }
        guard (200..<300).contains(status) else { return .refused(status) }
        if let answer = try? JSONSerialization.jsonObject(with: body) as? [String: Any], (answer["status"] as? Int) == 0 {
            return .refused(status)
        }
        return .sent
    }
}
