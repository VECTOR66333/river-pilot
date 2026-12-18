import Foundation
import Testing

@testable import RiverPilotKit

/// What a test's Mixpanel was sent, and how it answers.
final class UsageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [URLRequest] = []
    private var answer = UsageOutcome.sent

    var requests: [URLRequest] { lock.withLock { held } }
    var outcome: UsageOutcome {
        get { lock.withLock { answer } }
        set { lock.withLock { answer = newValue } }
    }

    var transport: UsageAnalytics.Transport {
        { [self] request in
            lock.withLock {
                held.append(request)
                return answer
            }
        }
    }

    /// Every event sent, in order.
    var events: [[String: Any]] {
        requests.flatMap { request -> [[String: Any]] in
            guard let body = request.httpBody else { return [] }
            return (try? JSONSerialization.jsonObject(with: body) as? [[String: Any]]) ?? []
        }
    }

    var names: [String] { events.compactMap { $0["event"] as? String } }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct UsageAnalyticsTests {
    static let token = String(repeating: "f", count: 32)

    private func defaults() -> UserDefaults {
        let name = "usage-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// One that sends only when the test flushes.
    private func usage(
        _ defaults: UserDefaults, token: String? = UsageAnalyticsTests.token, recorder: UsageRecorder,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> UsageAnalytics {
        UsageAnalytics(
            defaults: defaults, token: token, appVersion: "1.2.3", transport: recorder.transport, now: now,
            flushAfter: .seconds(3600), retryAfter: .seconds(3600))
    }

    @Test func aBuildWithNoTokenSendsQueuesAndStoresNothing() async {
        for token in [nil, "", "$(RIVER_PILOT_MIXPANEL_TOKEN)", "not-a-token", String(repeating: "g", count: 32)] {
            let defaults = defaults()
            let recorder = UsageRecorder()
            let usage = usage(defaults, token: token, recorder: recorder)
            #expect(!usage.isOn)
            usage.appBecameActive()
            for event in UsageEvent.all { usage.track(event) }
            usage.appEnteredBackground()
            await usage.flush()
            #expect(usage.waitingCount == 0)
            #expect(recorder.requests.isEmpty)
            #expect(defaults.string(forKey: UsageAnalytics.installKey) == nil)
        }
    }

    @Test func aBuildWithATokenSendsEventsToMixpanelUnderARandomInstall() async throws {
        let defaults = defaults()
        let recorder = UsageRecorder()
        let usage = usage(defaults, recorder: recorder, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(usage.isOn)
        let install = try #require(defaults.string(forKey: UsageAnalytics.installKey))
        #expect(UUID(uuidString: install) != nil)
        usage.appBecameActive()
        usage.appBecameActive()
        usage.track(.viewOpened(.pullRequests))
        usage.track(.messageSent(attachments: 40, afterTurn: true))
        #expect(recorder.requests.isEmpty, "events wait for a batch")
        await usage.flush()

        let request = try #require(recorder.requests.first)
        #expect(recorder.requests.count == 1)
        #expect(request.url?.absoluteString == "https://api.mixpanel.com/track?ip=0&verbose=1")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "river-pilot-ios")
        #expect(recorder.names == ["app_opened", "app_foregrounded", "view_opened", "message_sent"])
        var ids: Set<String> = []
        for event in recorder.events {
            let properties = try #require(event["properties"] as? [String: Any])
            #expect(properties["token"] as? String == Self.token)
            #expect(properties["distinct_id"] as? String == "$device:\(install)")
            #expect(properties["$device_id"] as? String == install)
            #expect(properties["$os"] as? String == "iOS")
            #expect(properties["$app_version_string"] as? String == "1.2.3")
            #expect(properties["time"] as? Int == 1_800_000_000_000)
            ids.insert(try #require(properties["$insert_id"] as? String))
        }
        #expect(ids.count == 4)
        let view = try #require(recorder.events[2]["properties"] as? [String: Any])
        #expect(view["pane"] as? String == "main")
        #expect(view["view"] as? String == "prs")
        let sent = try #require(recorder.events[3]["properties"] as? [String: Any])
        #expect(sent["attachments"] as? Int == 10, "a count is capped")
        #expect(sent["after_turn"] as? Bool == true)
        #expect(usage.waitingCount == 0)
    }

    @Test func theInstallIdIsKeptAcrossLaunchesAndDiffersBetweenInstalls() throws {
        let defaults = defaults()
        let first = usage(defaults, recorder: UsageRecorder())
        #expect(first.isOn)
        let install = try #require(defaults.string(forKey: UsageAnalytics.installKey))
        let next = usage(defaults, recorder: UsageRecorder())
        next.track(.appOpened)
        #expect(next.waitingCount == 1)
        #expect(defaults.string(forKey: UsageAnalytics.installKey) == install)

        let other = self.defaults()
        _ = usage(other, recorder: UsageRecorder())
        #expect(other.string(forKey: UsageAnalytics.installKey) != install)
    }

    @Test func aFailedRequestIsSentAgainWithTheSameInsertId() async throws {
        let recorder = UsageRecorder()
        let usage = usage(defaults(), recorder: recorder)
        recorder.outcome = .retry
        usage.track(.threadStarted(queued: false))
        await usage.flush()
        #expect(usage.waitingCount == 1)
        recorder.outcome = .sent
        await usage.flush()
        #expect(usage.waitingCount == 0)
        let ids = recorder.events.compactMap { ($0["properties"] as? [String: Any])?["$insert_id"] as? String }
        #expect(ids.count == 2)
        #expect(Set(ids).count == 1)
    }

    @Test func whatMixpanelRefusesIsDropped() async {
        let recorder = UsageRecorder()
        let usage = usage(defaults(), recorder: recorder)
        recorder.outcome = .refused(400)
        usage.track(.computerPaired(automatic: false))
        await usage.flush()
        #expect(usage.waitingCount == 0)
        #expect(recorder.requests.count == 1)
    }

    @Test func aPageShownTwiceAtOnceIsOpenedOnce() {
        let usage = usage(defaults(), recorder: UsageRecorder())
        usage.track(.viewOpened(.settings))
        usage.track(.viewOpened(.settings))
        usage.track(.viewOpened(.licenses))
        #expect(usage.waitingCount == 2)
    }

    @Test func mixpanelsAnswersAreRead() {
        #expect(UsageAnalytics.outcome(status: 200, body: Data(#"{"status":1}"#.utf8)) == .sent)
        #expect(UsageAnalytics.outcome(status: 200, body: Data(#"{"status":0,"error":"x"}"#.utf8)) == .refused(200))
        #expect(UsageAnalytics.outcome(status: 400, body: Data()) == .refused(400))
        #expect(UsageAnalytics.outcome(status: 429, body: Data()) == .retry)
        #expect(UsageAnalytics.outcome(status: 503, body: Data()) == .retry)
    }

    /// The store reports what the user did, and nothing of what it was done to.
    @Test func theStoreReportsActionsWithoutTheirContent() async throws {
        let host = SampleComputer.hostId
        let computer = SampleComputer(name: "Sample computer", replyDelay: .milliseconds(20))
        let wss = try #require(computer.pairing.wss)
        let opener = try DirectOpener(url: wss.url, transport: computer.opener, key: SoftwareDeviceKey(), pin: wss.pin)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        defer { store.stop() }
        var seen: [UsageEvent] = []
        store.onUsage = { seen.append($0) }
        store.start()
        try #require(await eventually { store.host(host)?.syncGeneration == 1 })

        await store.send(host: host, threadId: SampleContent.artwork, prompt: "A secret plan.", request: "usage-send").value
        #expect(await store.act(host: host, .setTitle(threadId: SampleContent.artwork, title: "A secret title")))
        // The app marks a thread read by itself: that is no act of the user's.
        #expect(await store.act(host: host, .setUnread(threadId: SampleContent.artwork, unread: false)))
        #expect(seen == [.messageSent(attachments: 0, afterTurn: false), .threadMenuAction(.rename)])

        // Sent as Mixpanel would get them, they hold none of it.
        let recorder = UsageRecorder()
        let usage = usage(defaults(), recorder: recorder)
        seen.forEach(usage.track)
        await usage.flush()
        let body = String(decoding: try #require(recorder.requests.first?.httpBody), as: UTF8.self)
        for secret in ["secret", SampleContent.artwork, host, "Sample computer", "usage-send"] {
            #expect(!body.contains(secret))
        }
    }
}

/// Holds the code to the allowlist, the allowlist to its file, and the file to the privacy page.
@MainActor
struct UsageAllowlistTests {
    private static let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Resources/usage-allowlist.json")

    @Test func everyEventTheCodeCanMakeIsListed() {
        for event in UsageEvent.all {
            #expect(UsageAllowlist.allows(event), "\(event) is not on the allowlist")
        }
        #expect(Set(UsageEvent.all.map(\.name)) == Set(UsageAllowlist.events.keys), "a listed event no code makes, or one made that is not listed")
    }

    @Test func everyListedNameIsOneTheCodeCanSend() {
        var sent: [String: [String: Set<String>]] = [:]
        for event in UsageEvent.all {
            for (key, value) in event.properties {
                if case .name(let name) = value { sent[event.name, default: [:]][key, default: []].insert(name) }
            }
        }
        for (event, form) in UsageAllowlist.events {
            for (key, field) in form {
                if case .names(let names) = field { #expect(Set(names) == sent[event]?[key], "\(event).\(key)") }
            }
        }
    }

    @Test func nothingElseIsAllowed() {
        #expect(!UsageAllowlist.allows(name: "thread_title", properties: [:]))
        #expect(!UsageAllowlist.allows(name: "view_opened", properties: ["pane": .name("main"), "view": .name("My thread")]))
        #expect(!UsageAllowlist.allows(name: "view_opened", properties: ["pane": .name("main")]))
        #expect(!UsageAllowlist.allows(name: "app_opened", properties: ["title": .name("x")]))
        #expect(!UsageAllowlist.allows(name: "message_sent", properties: ["attachments": .count(11), "after_turn": .flag(true)]))
        #expect(!UsageAllowlist.allows(name: "message_sent", properties: ["attachments": .name("a.png"), "after_turn": .flag(true)]))
    }

    /// `UPDATE_USAGE_ALLOWLIST=1 swift test --filter UsageAllowlistTests` writes the file from the code.
    @Test func theFileIsTheList() throws {
        let written = try JSONSerialization.data(withJSONObject: UsageAllowlist.json, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        if ProcessInfo.processInfo.environment["UPDATE_USAGE_ALLOWLIST"] == "1" {
            try written.write(to: Self.file)
        }
        let kept = try Data(contentsOf: Self.file)
        #expect(String(decoding: kept, as: UTF8.self) == String(decoding: written, as: UTF8.self), "usage-allowlist.json is out of date")
    }

    @Test func thePrivacyPageListsEveryEventAndValue() throws {
        let page = try String(contentsOf: Self.ios.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/privacy.md"), encoding: .utf8)
        for (event, form) in UsageAllowlist.events {
            #expect(page.contains("`\(event)`"), "docs/privacy.md does not list \(event)")
            for (key, field) in form {
                #expect(page.contains("`\(key)`"), "docs/privacy.md does not list \(event).\(key)")
                if case .names(let names) = field {
                    for name in names { #expect(page.contains("`\(name)`"), "docs/privacy.md does not list \(event).\(key) \(name)") }
                }
            }
        }
    }
}
