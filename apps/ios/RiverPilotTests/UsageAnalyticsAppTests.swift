import Foundation
import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

/// Usage analytics in the app: on in a build that names a project, and
/// never in a build with none, in the sample or in a test run.
@MainActor
struct UsageAnalyticsAppTests {
    private static let token = String(repeating: "a", count: 32)

    /// What a test's Mixpanel was sent.
    final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { held } }
        var names: [String] {
            requests.flatMap { request -> [String] in
                let events = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
                return events.compactMap { $0["event"] as? String }
            }
        }
        func take(_ request: URLRequest) { lock.withLock { held.append(request) } }
    }

    private func defaults() -> UserDefaults {
        let name = "usage-app-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// A model whose build names a project, as a published one does.
    private func model(_ defaults: UserDefaults, sent: Sent) -> AppModel {
        let usage = UsageAnalytics(
            defaults: defaults, token: Self.token, appVersion: "1.0",
            transport: { request in
                sent.take(request)
                return .sent
            }, flushAfter: .seconds(3600))
        return AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(), defaults: defaults, usage: usage)
    }

    @Test func theStoresActionsAreReported() async {
        let sent = Sent()
        let model = model(defaults(), sent: sent)
        #expect(model.usage.isOn)
        model.usage.appBecameActive()
        model.store.send(host: "nowhere", threadId: "t", prompt: "hello")
        model.backgrounded()
        await model.usage.flush()
        #expect(sent.names == ["app_opened", "message_sent"])
        let body = String(decoding: sent.requests.first?.httpBody ?? Data(), as: UTF8.self)
        #expect(!body.contains("hello"))
    }

    @Test func aTestRunAndABuildWithNoProjectNeverReport() async {
        // The test host's own model: its build's token, if it has one, is not read in a test run.
        #expect(BuildInfo.mixpanelToken() == nil)
        let defaults = defaults()
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(), defaults: defaults)
        #expect(!model.usage.isOn)
        // What a session does: it opens, shows pages, acts, and leaves.
        model.usage.appBecameActive()
        for screen in UsageEvent.Screen.allCases { model.usage.track(.viewOpened(screen)) }
        model.store.send(host: "nowhere", threadId: "t", prompt: "hello")
        model.backgrounded()
        await model.usage.flush()
        #expect(model.usage.waitingCount == 0)
        #expect(defaults.string(forKey: UsageAnalytics.installKey) == nil)
        #expect(BuildInfo.mixpanelToken(in: .main, environment: [:]) == UsageAnalytics.projectToken(
            Bundle.main.object(forInfoDictionaryKey: "RiverPilotMixpanelToken") as? String))
    }

    @Test func theSampleComputerNeverReports() {
        let defaults = defaults()
        let sample = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
            removals: InMemoryPendingRemovalStore(), defaults: defaults, isSample: true)
        #expect(!sample.usage.isOn)
        sample.usage.track(.appOpened)
        #expect(sample.usage.waitingCount == 0)
        #expect(defaults.string(forKey: UsageAnalytics.installKey) == nil)
    }
}
