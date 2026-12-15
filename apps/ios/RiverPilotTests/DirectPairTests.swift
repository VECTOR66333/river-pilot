import Foundation
@testable import RiverPilotKit
import SwiftUI
import Testing
import UIKit

@testable import RiverPilot

private let dpHubEp = "a71ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a771"
private let dpVmEp = "b82ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a772"
private let dpHubDaemon = IrohDaemonAddress(endpointId: dpHubEp, relays: [], lookup: .none, addrs: ["192.0.2.10:7842"])
private let dpVmDaemon = IrohDaemonAddress(endpointId: dpVmEp, relays: [], lookup: .none, addrs: ["192.0.2.20:7842"])
private let dpVmCode = Data(repeating: 0x63, count: 32).base64URL
private let dpVmLink = "river-pilot://pair?v=2&node=\(dpVmEp)&code=\(dpVmCode)&host=hVM&name=Build%20VM"
private let dpWrongHostLink = "river-pilot://pair?v=2&node=\(dpVmEp)&code=\(dpVmCode)&host=hOther&name=Other%20VM"
private let dpHubEndpointCollisionLink = "river-pilot://pair?v=2&node=\(dpHubEp)&code=\(dpVmCode)&host=hVM&name=Build%20VM"
private let dpV1Link = "river-pilot://pair?v=1&url=wss%3A%2F%2F192.0.2.20%3A8722%2Fclient&pin=\(Data(repeating: 0xAA, count: 32).base64URL)&code=\(dpVmCode)&host=hVM&name=Build%20VM"
private let dpDevice = PhoneDeviceInfo(platform: "ios", model: "iPhone 17 Pro", os: "iOS 27.1", appVersion: "1.4 (812)")

nonisolated private final class DPEndpoints: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [(client: FakeClient, secret: Data)] = []
    private var nextByte: UInt8 = 0x30

    func nextSecret() -> Data {
        lock.withLock {
            defer { nextByte &+= 1 }
            return Data(repeating: nextByte, count: 32)
        }
    }

    func makeClient(_ secret: Data) -> FakeClient {
        let client = FakeClient()
        lock.withLock { made.append((client, secret)) }
        return client
    }

    var count: Int { lock.withLock { made.count } }
    func client(_ index: Int) -> FakeClient? { lock.withLock { made.indices.contains(index) ? made[index].client : nil } }
    func secret(_ index: Int) -> Data? { lock.withLock { made.indices.contains(index) ? made[index].secret : nil } }
    func clients(forSecret secret: Data) -> [FakeClient] {
        lock.withLock { made.filter { $0.secret == secret }.map(\.client) }
    }
}

nonisolated private final class DPGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if lock.withLock({ opened }) { return }
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock {
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    func open() {
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            defer { waiters = [] }
            return waiters
        }
        for w in toWake { w.resume() }
    }
}

nonisolated private final class DPStepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]

    var sleeping: Int { lock.withLock { waiting.count } }

    func sleep(for length: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelNow = lock.withLock {
                    if Task.isCancelled { return true }
                    waiting[id] = continuation
                    return false
                }
                if cancelNow { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let cont = lock.withLock { waiting.removeValue(forKey: id) }
            cont?.resume(throwing: CancellationError())
        }
    }

    func step() {
        let due = lock.withLock {
            defer { waiting.removeAll() }
            return Array(waiting.values)
        }
        for waiter in due { waiter.resume() }
    }
}

nonisolated private final class DPCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [JSONValue] = []

    func record(_ frame: JSONValue) { lock.withLock { frames.append(frame) } }
    var all: [JSONValue] { lock.withLock { frames } }
    func calls(named name: String) -> [JSONValue] {
        lock.withLock { frames.filter { $0["call"]?.stringValue == name } }
    }
}

private func dpHostsJSON(_ pairs: [(id: String, name: String)]) -> String {
    let frame: JSONValue = [
        "type": "hosts",
        "hosts": .array(
            pairs.map { ["id": .string($0.id), "name": .string($0.name), "protocol": 1, "version": "1.0"] }
        ),
    ]
    return String(decoding: try! JSONCoding.encoder.encode(frame), as: UTF8.self)
}

@MainActor
private func dpUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
private func dpUntilAsync(_ timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DirectPairTests {
    private struct Harness {
        let model: AppModel
        let endpoints: DPEndpoints
        let pairings: InMemoryDirectPairingStore
        let transportKeys: InMemoryTransportKeyStore
        let clock: DPStepClock
        let hubSession: FakeSession
        let calls: DPCallRecorder
        let defaults: UserDefaults
    }

    /// Starts an AppModel already directly paired with `hHub`, which proxies `hVM` (and optional extra hosts).
    private func makeProxiedHarness(
        vmCapabilities: JSONValue = ["directPair": true],
        extraHosts: [(id: String, name: String, capabilities: JSONValue?)] = [],
        directPairHandler: @escaping @Sendable (JSONValue) -> JSONValue?
    ) async throws -> Harness {
        let endpoints = DPEndpoints()
        let hubPairing = DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub")
        let pairings = InMemoryDirectPairingStore([hubPairing])
        let transportKeys = InMemoryTransportKeyStore()
        try transportKeys.save(Data(repeating: 0x11, count: 32), endpointId: dpHubEp)
        let clock = DPStepClock()
        let calls = DPCallRecorder()

        let core = PhoneCore(
            parseLink: { text in
                if text == dpVmLink {
                    return .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hVM", name: "Build VM"))
                }
                if text == dpWrongHostLink {
                    return .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hOther", name: "Other VM"))
                }
                if text == dpHubEndpointCollisionLink {
                    return .v2(IrohPairingLink(daemon: dpHubDaemon, code: dpVmCode, host: "hVM", name: "Build VM"))
                }
                if text == dpV1Link {
                    return .v1(
                        PairingLink(
                            url: URL(string: "wss://192.0.2.20:8722/client")!,
                            pin: Data(repeating: 0xAA, count: 32),
                            code: dpVmCode, host: "hVM", name: "Build VM"))
                }
                throw PairingLinkProblem.notALink
            },
            newTransportSecret: { endpoints.nextSecret() },
            makeClient: { secret, _, _ in endpoints.makeClient(secret) })

        let suiteName = "ai.river.pilot.direct-pair-tests.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings,
            transportKeys: transportKeys,
            removals: InMemoryPendingRemovalStore(),
            core: core,
            device: dpDevice,
            sleep: { [clock] in try await clock.sleep(for: $0) },
            defaults: ud)
        model.start()

        #expect(await dpUntil { endpoints.count == 1 })
        var hubDials = try #require(endpoints.client(0)).dials.makeAsyncIterator()
        let hubDial = try #require(await hubDials.next())
        let hubSession = FakeSession()
        let extraCaps: [String: JSONValue?] = Dictionary(uniqueKeysWithValues: extraHosts.map { ($0.id, $0.capabilities) })
        hubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let hostId = host.stringValue ?? ""
                var result: [String: JSONValue] = ["threads": [], "items": [], "queued": [], "alerts": [:]]
                if hostId == "hHub" {
                    result["capabilities"] = ["directPair": true]
                } else if hostId == "hVM" {
                    result["capabilities"] = vmCapabilities
                } else if let caps = extraCaps[hostId], let caps {
                    result["capabilities"] = caps
                }
                return ["type": "result", "host": host, "id": id, "result": .object(result)]
            case "direct_pair":
                return directPairHandler(frame)
            default:
                return ["type": "result", "host": host, "id": id, "result": ["via": "hub"]]
            }
        }
        hubDial.give(
            .welcomed(
                session: hubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub", relays: [], lookup: .none,
                    addrs: dpHubDaemon.addrs, wss: nil)))
        let allHosts = [(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")]
            + extraHosts.map { (id: $0.id, name: $0.name) }
        hubSession.deliver(.frame(dpHostsJSON(allHosts)))

        #expect(await dpUntil {
            model.store.host("hHub")?.snapshot != nil
                && model.store.host("hVM")?.snapshot != nil
                && extraHosts.allSatisfy { model.store.host($0.id)?.snapshot != nil }
        })
        return Harness(
            model: model, endpoints: endpoints, pairings: pairings, transportKeys: transportKeys,
            clock: clock, hubSession: hubSession, calls: calls, defaults: ud)
    }

    @Test func happyPathConnectsDirectlyAndPromotesWithoutSchemaChanges() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM", "expiresAt": 1_800_000_000],
            ]
        }
        let model = harness.model
        let vmHost = try #require(model.store.host("hVM"))
        #expect(model.canDirectPair(vmHost))
        #expect(!model.isDirectlyPaired("hVM"))

        model.connectDirectly(hostId: "hVM")
        #expect(model.directPairingHostId == "hVM")
        // Duplicate tap while connecting is ignored.
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { harness.endpoints.count == 2 })
        let directCalls = harness.calls.calls(named: "direct_pair")
        #expect(directCalls.count == 1)
        #expect(directCalls[0]["host"]?.stringValue == "hVM")
        #expect(directCalls[0]["args"] == JSONValue.object([:]))

        var vmDials = try #require(harness.endpoints.client(1)).dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        #expect(pairDial.daemon == dpVmDaemon)
        #expect(pairDial.claim?.code == dpVmCode)
        pairDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [URL(string: "https://relay.example.com")!], lookup: .none,
                    addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.directPairErrors["hVM"] == nil)
        #expect(model.store.error == nil)
        #expect(model.pairingState == .idle)
        #expect(!model.canDirectPair(try #require(model.store.host("hVM"))))

        // Promote to direct connection and verify calls route directly even if the hub closes.
        let storeDial = try #require(await vmDials.next())
        #expect(storeDial.claim == nil)
        let vmSession = FakeSession()
        vmSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "direct"]]
        }
        storeDial.give(
            .welcomed(
                session: vmSession,
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [URL(string: "https://relay.example.com")!], lookup: .none,
                    addrs: dpVmDaemon.addrs, wss: nil)))
        vmSession.deliver(.frame(dpHostsJSON([(id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { model.pairingStatuses["hVM"]?.state == .open })

        // Close the hub proxy: direct connection to hVM still answers calls.
        harness.hubSession.end(.unreachable("desktop asleep"))
        let directReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(directReply["via"]?.stringValue == "direct")

        // Rollback safety: saved DirectPairing uses standard existing JSON keys only.
        let savedPairings = try harness.pairings.loadAll()
        let savedVM = try #require(savedPairings.first { $0.hostId == "hVM" })
        #expect(savedVM.movedToIroh)
        #expect(savedVM.iroh?.endpointId == dpVmEp)
        #expect(try harness.transportKeys.load(endpointId: dpVmEp) == harness.endpoints.secret(1))
        let encoded = try JSONEncoder().encode(savedVM)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let standardKeys: Set<String> = ["url", "pin", "hostId", "hostName", "device", "iroh", "irohPrimary", "fallback"]
        #expect(Set(object.keys).isSubset(of: standardKeys), "saved DirectPairing must introduce zero new Keychain schema fields")
        let decoded = try JSONDecoder().decode(DirectPairing.self, from: encoded)
        #expect(decoded == savedVM)
    }

    @Test func capabilityGatingHidesConnectDirectlyWhenUnsupportedOfflineOrDirect() async throws {
        let harness = try await makeProxiedHarness(
            vmCapabilities: ["directPair": false],
            extraHosts: [
                (id: "hOmitted", name: "Legacy VM", capabilities: ["commands": true]),
                (id: "hNoCaps", name: "Old VM", capabilities: nil),
                (id: "hReady", name: "Ready VM", capabilities: ["directPair": true]),
            ],
            directPairHandler: { _ in nil })
        let model = harness.model

        #expect(!model.canDirectPair(try #require(model.store.host("hHub"))), "already directly paired host must not offer Connect directly")
        #expect(!model.canDirectPair(try #require(model.store.host("hVM"))), "directPair: false must not offer Connect directly")
        #expect(!model.canDirectPair(try #require(model.store.host("hOmitted"))), "omitted directPair must default to false")
        #expect(!model.canDirectPair(try #require(model.store.host("hNoCaps"))), "missing capabilities must not offer Connect directly")
        #expect(model.canDirectPair(try #require(model.store.host("hReady"))), "proxied online host with directPair: true offers Connect directly")

        let offlineWithCap = HostState(
            id: "hOffline", name: "Offline VM", online: false, lastSeen: Date(),
            snapshot: Snapshot(capabilities: Capabilities(directPair: true)))
        #expect(!model.canDirectPair(offlineWithCap), "offline cached host must not offer Connect directly")

        // Calling connectDirectly on hosts without directPair: true sends zero direct_pair RPCs.
        model.connectDirectly(hostId: "hVM")
        model.connectDirectly(hostId: "hOmitted")
        model.connectDirectly(hostId: "hHub")
        #expect(model.directPairingHostId == nil)
        #expect(harness.calls.calls(named: "direct_pair").isEmpty)

        // Verify SettingsView lays out cleanly with both eligible and ineligible rows.
        let host = UIHostingController(rootView: SettingsView(model: model))
        host.view.frame = CGRect(x: 0, y: 0, width: 393, height: 640)
        host.view.layoutIfNeeded()
        try RenderPreview.write("settings-direct-pair") {
            SettingsView(model: model).frame(height: 640)
        }
    }

    @Test func mismatchedReplyHostRejectedBeforeDialingAndKeepsProxy() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hOther", "name": "Other VM"],
            ]
        }
        let model = harness.model
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
        #expect(harness.endpoints.count == 1, "must not create a peer Iroh client or dial on reply.host mismatch")
        #expect(model.pairings.map(\.hostId) == ["hHub"])
        #expect(try harness.transportKeys.load(endpointId: dpVmEp) == nil)
        #expect(model.store.error == nil)
        #expect(model.pairingState == .idle)
        let err = try #require(model.directPairErrors["hVM"])
        #expect(!err.contains(dpVmCode) && !err.contains("river-pilot://pair"), "pairing link and code must be redacted")

        // Hub proxy stays working.
        let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
    }

    @Test func mismatchedParsedLinkHostRejectedBeforeDialingAndKeepsProxy() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpWrongHostLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model = harness.model
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
        #expect(harness.endpoints.count == 1, "must not create a peer Iroh client or dial when parsed.host != target")
        #expect(model.pairings.map(\.hostId) == ["hHub"])
        #expect(try harness.transportKeys.load(endpointId: dpVmEp) == nil)
        #expect(model.store.error == nil)
        #expect(model.pairingState == .idle)
        let err = try #require(model.directPairErrors["hVM"])
        #expect(!err.contains(dpVmCode) && !err.contains("river-pilot://pair"), "pairing link and code must be redacted")

        // Hub proxy stays working.
        let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
    }

    @Test func v1LinkAndExistingEndpointCollisionRejectedBeforeDialing() async throws {
        for badLink in [dpV1Link, dpHubEndpointCollisionLink] {
            let harness = try await makeProxiedHarness { frame in
                guard let id = frame["id"], let host = frame["host"] else { return nil }
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["link": .string(badLink), "host": "hVM", "name": "Build VM"],
                ]
            }
            let model = harness.model
            model.connectDirectly(hostId: "hVM")

            #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
            #expect(harness.endpoints.count == 1, "bad link must be rejected before dialing")
            #expect(model.pairings.map(\.hostId) == ["hHub"])
            #expect(model.store.error == nil)
            let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
            #expect(proxyReply["via"]?.stringValue == "hub")
        }
    }

    @Test func mismatchedWelcomeHostIdRejectedBeforeSavingAndKeepsProxy() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model = harness.model
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { harness.endpoints.count == 2 })
        let vmClient = try #require(harness.endpoints.client(1))
        var vmDials = vmClient.dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        let tempSession = FakeSession()
        pairDial.give(
            .welcomed(
                session: tempSession,
                welcome: IrohWelcome(
                    device: "dev-other", hostId: "hOther", hostName: "Impostor VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
        #expect(tempSession.isClosed)
        #expect(vmClient.isClosed, "mismatched peer endpoint must be shut down")
        #expect(model.pairings.map(\.hostId) == ["hHub"], "must never save a pairing with mismatched welcome.hostId")
        #expect(try harness.pairings.loadAll().map(\.hostId) == ["hHub"])
        #expect(try harness.transportKeys.load(endpointId: dpVmEp) == nil)
        #expect(model.store.error == nil)
        #expect(model.pairingState == .idle)

        // Hub proxy stays working.
        let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
    }

    @Test func unexpectedAwaitingApprovalIsCancelledImmediatelyWithoutSaving() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model = harness.model
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { harness.endpoints.count == 2 })
        let vmClient = try #require(harness.endpoints.client(1))
        var vmDials = vmClient.dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        pairDial.give(.awaitingApproval(digits: "418207"))

        #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
        #expect(pairDial.isCancelled)
        #expect(vmClient.isClosed)
        #expect(model.pairingState == .idle, "must not enter QR awaitingApproval UI")
        #expect(model.pairings.map(\.hostId) == ["hHub"])
        #expect(try harness.transportKeys.load(endpointId: dpVmEp) == nil)
        #expect(model.store.error == nil)

        let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
    }

    @Test func rpcErrorShowsInlineErrorKeepsProxyAndNeverRetries() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "error", "host": host, "id": id,
                "error": "Turn on \"Allow phones to connect\" on this computer before direct pairing",
            ]
        }
        let model = harness.model
        model.connectDirectly(hostId: "hVM")

        #expect(await dpUntil { model.directPairErrors["hVM"] != nil && model.directPairingHostId == nil })
        #expect(model.directPairErrors["hVM"]?.contains("Allow phones to connect") == true)
        #expect(model.store.error == nil, "must never pollute store.error")
        #expect(model.pairingState == .idle)
        #expect(harness.endpoints.count == 1)
        #expect(harness.calls.calls(named: "direct_pair").count == 1, "must not retry direct_pair RPC")
        #expect(harness.clock.sleeping == 0, "must not schedule backoff sleeps")

        // Hub proxy stays working.
        let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
    }

    @Test func dialFailureAndRpcTimeoutFailCleanlyWithoutRetriesAndKeepProxy() async throws {
        // 1. Dial unreachable -> single attempt, zero backoff retries.
        let unreachableHarness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model1 = unreachableHarness.model
        model1.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { unreachableHarness.endpoints.count == 2 })
        let vmClient = try #require(unreachableHarness.endpoints.client(1))
        var vmDials = vmClient.dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        pairDial.fail(.unreachable("no route"))

        #expect(await dpUntil { model1.directPairErrors["hVM"] != nil && model1.directPairingHostId == nil })
        #expect(vmClient.isClosed)
        #expect(unreachableHarness.clock.sleeping == 0, "must not schedule backoff sleep after dial failure")
        #expect(model1.store.error == nil)
        #expect(model1.pairings.map(\.hostId) == ["hHub"])

        // 2. Hung direct_pair RPC -> times out deterministically, cleans up pending without
        // delivering a late reply, keeps the shared hub open, and ignores any late reply.
        let hungCallId = Shared<JSONValue?>(nil)
        let timeoutHarness = try await makeProxiedHarness { frame in
            hungCallId.value = frame["id"]
            return nil
        }
        let model2 = timeoutHarness.model
        model2.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { hungCallId.value != nil && timeoutHarness.clock.sleeping == 1 })
        #expect(await model2.multiRelay.pendingCallCount(for: "hHub") == 1)
        timeoutHarness.clock.step()
        #expect(await dpUntil { model2.directPairErrors["hVM"] != nil && model2.directPairingHostId == nil })
        #expect(model2.store.error == nil)

        // Pending call entry is cleaned up on the hub WITHOUT delivering any late reply, and the
        // shared hub connection stays open and responsive.
        #expect(
            await dpUntilAsync { await model2.multiRelay.pendingCallCount(for: "hHub") == 0 },
            "timeout cancellation must clear hub RelayClient.pending without waiting for a late reply")
        #expect(model2.pairingStatuses["hHub"]?.state == .open)
        let beforeLateReply = try await model2.multiRelay.call(host: "hVM", "ping")
        #expect(beforeLateReply["via"]?.stringValue == "hub")

        // Deliver a late direct_pair reply after timeout: must be ignored with zero dials.
        if let id = hungCallId.value {
            let late: JSONValue = [
                "type": "result", "host": "hVM", "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
            timeoutHarness.hubSession.deliver(.frame(String(decoding: try JSONCoding.encoder.encode(late), as: UTF8.self)))
        }
        // Hub proxy still works after the timed-out RPC and late reply.
        let proxyReply = try await model2.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")
        #expect(timeoutHarness.endpoints.count == 1, "late reply after timeout must never dial")
    }

    @Test func directUpgradePreservesOrderingHostFilterAndQrPairingState() async throws {
        // 1. User filtered to proxied hVM and has an active QR error in pairingState:
        // direct upgrade keeps orderingHost == hVM, does not increment pairingCompletions,
        // and does not wipe pairingState.
        let harness1 = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM", "expiresAt": 1_800_000_000],
            ]
        }
        let model1 = harness1.model
        model1.chooseOrderingHost("hVM")
        #expect(model1.orderingHost == "hVM")
        #expect(harness1.defaults.string(forKey: "sidebarOrderingHost") == "hVM")
        model1.pair(link: "not-a-valid-link")
        guard case .failed(let qrError) = model1.pairingState else {
            Issue.record("expected QR parse error in pairingState")
            return
        }
        let completionsBefore = model1.pairingCompletions

        model1.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { harness1.endpoints.count == 2 })
        var vmDials1 = try #require(harness1.endpoints.client(1)).dials.makeAsyncIterator()
        let pairDial1 = try #require(await vmDials1.next())
        pairDial1.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model1.isDirectlyPaired("hVM") && model1.directPairingHostId == nil })
        #expect(model1.orderingHost == "hVM", "upgrading the filtered proxied host must preserve orderingHost")
        #expect(harness1.defaults.string(forKey: "sidebarOrderingHost") == "hVM")
        #expect(model1.pairingCompletions == completionsBefore, "direct upgrade must not increment pairingCompletions or dismiss Add a computer")
        #expect(model1.pairingState == .failed(qrError), "direct upgrade must not erase an existing QR pairing error")

        // 2. User filtered to another proxied host (hOther) while an unrelated notice is shown:
        // direct upgrade of hVM preserves both orderingHost and notice.
        let oldEp = "c93ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a773"
        let oldDaemon = IrohDaemonAddress(endpointId: oldEp, relays: [], lookup: .none, addrs: ["192.0.2.30:7842"])
        let endpoints2 = DPEndpoints()
        let pairings2 = InMemoryDirectPairingStore([
            DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub"),
            DirectPairing(iroh: oldDaemon, wss: nil, hostId: "hOld", hostName: "Old Mac", device: "dev-old"),
        ])
        let transportKeys2 = InMemoryTransportKeyStore()
        try transportKeys2.save(Data(repeating: 0x11, count: 32), endpointId: dpHubEp)
        try transportKeys2.save(Data(repeating: 0x22, count: 32), endpointId: oldEp)
        let defaults2 = UserDefaults(suiteName: "ai.river.pilot.direct-pair-notice.\(UUID().uuidString)")!
        let core2 = PhoneCore(
            parseLink: { text in
                guard text == dpVmLink else { throw PairingLinkProblem.notALink }
                return .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hVM", name: "Build VM"))
            },
            newTransportSecret: { endpoints2.nextSecret() },
            makeClient: { secret, _, _ in endpoints2.makeClient(secret) })
        let model2 = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings2,
            transportKeys: transportKeys2,
            removals: InMemoryPendingRemovalStore(),
            core: core2,
            device: dpDevice,
            defaults: defaults2)
        model2.start()
        #expect(await dpUntil { endpoints2.count == 2 })

        var hubDials2 = try #require(endpoints2.client(0)).dials.makeAsyncIterator()
        let hubDial2 = try #require(await hubDials2.next())
        let hubSession2 = FakeSession()
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            switch frame["call"]?.stringValue {
            case "snapshot":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]],
                ]
            case "direct_pair":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
                ]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        hubDial2.give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM"), (id: "hOther", name: "Other VM")])))

        var oldDials = try #require(endpoints2.client(1)).dials.makeAsyncIterator()
        let oldDial = try #require(await oldDials.next())
        let oldSession = FakeSession()
        oldDial.give(
            .welcomed(
                session: oldSession,
                welcome: IrohWelcome(
                    device: "dev-old", hostId: "hOld", hostName: "Old Mac",
                    relays: [], lookup: .none, addrs: oldDaemon.addrs, wss: nil)))
        #expect(await dpUntil {
            model2.store.host("hVM")?.snapshot != nil && model2.store.host("hOther")?.snapshot != nil
        })

        // Revoke Old Mac to create an unrelated notice, leaving only hHub directly paired (previousCount == 1).
        oldSession.end(.closed(code: Direct.closeNotPaired, reason: Direct.Reason.revoked))
        #expect(await dpUntil { model2.notice != nil && model2.pairings.map(\.hostId) == ["hHub"] })
        let savedNotice = try #require(model2.notice)

        model2.chooseOrderingHost("hOther")
        #expect(model2.orderingHost == "hOther")
        let completionsBefore2 = model2.pairingCompletions

        model2.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { endpoints2.count == 3 })
        var vmDials2 = try #require(endpoints2.client(2)).dials.makeAsyncIterator()
        let pairDial2 = try #require(await vmDials2.next())
        pairDial2.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model2.isDirectlyPaired("hVM") && model2.directPairingHostId == nil })
        #expect(model2.orderingHost == "hOther", "direct upgrade must preserve an explicit filter on another known proxied host")
        #expect(defaults2.string(forKey: "sidebarOrderingHost") == "hOther")
        #expect(model2.pairingCompletions == completionsBefore2)
        #expect(model2.notice == savedNotice, "direct upgrade must not wipe an unrelated notice")

        // 3. Manual QR pairing superseding an active direct pair cancels the pending RPC cleanly
        // and records an inline cancelled message.
        let supersedeHarness = try await makeProxiedHarness { _ in nil }
        let model3 = supersedeHarness.model
        model3.connectDirectly(hostId: "hVM")
        #expect(await dpUntilAsync { await model3.multiRelay.pendingCallCount(for: "hHub") == 1 })
        model3.pair(link: dpWrongHostLink)
        #expect(model3.directPairingHostId == nil)
        #expect(model3.directPairErrors["hVM"] == "Direct connection cancelled.")
        #expect(await dpUntilAsync { await model3.multiRelay.pendingCallCount(for: "hHub") == 0 })
        model3.cancelPairing()
    }

    @Test func connectDirectlyDuringForegroundDrainResumesExistingSlotsAndCompletes() async throws {
        let peerEp = "d04ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a774"
        let peerDaemon = IrohDaemonAddress(endpointId: peerEp, relays: [], lookup: .none, addrs: ["192.0.2.40:7842"])
        let hubSecret = Data(repeating: 0x11, count: 32)
        let peerSecret = Data(repeating: 0x22, count: 32)

        let endpoints = DPEndpoints()
        let pairings = InMemoryDirectPairingStore([
            DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub"),
            DirectPairing(iroh: peerDaemon, wss: nil, hostId: "hPeer", hostName: "Second Mac", device: "dev-peer"),
        ])
        let transportKeys = InMemoryTransportKeyStore()
        try transportKeys.save(hubSecret, endpointId: dpHubEp)
        try transportKeys.save(peerSecret, endpointId: peerEp)
        let clock = DPStepClock()
        let oldHubCalls = DPCallRecorder()
        let resumedHubCalls = DPCallRecorder()
        let defaults = UserDefaults(suiteName: "ai.river.pilot.direct-pair-drain.\(UUID().uuidString)")!

        let core = PhoneCore(
            parseLink: { text in
                guard text == dpVmLink else { throw PairingLinkProblem.notALink }
                return .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hVM", name: "Build VM"))
            },
            newTransportSecret: { endpoints.nextSecret() },
            makeClient: { secret, _, _ in endpoints.makeClient(secret) })

        let model = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings,
            transportKeys: transportKeys,
            removals: InMemoryPendingRemovalStore(),
            core: core,
            device: dpDevice,
            sleep: { [clock] in try await clock.sleep(for: $0) },
            defaults: defaults,
            backgroundPauseDelay: .zero)
        model.start()

        #expect(await dpUntil {
            endpoints.clients(forSecret: hubSecret).count == 1
                && endpoints.clients(forSecret: peerSecret).count == 1
        })
        let oldHubClient = try #require(endpoints.clients(forSecret: hubSecret).first)
        let oldPeerClient = try #require(endpoints.clients(forSecret: peerSecret).first)

        var oldHubDials = oldHubClient.dials.makeAsyncIterator()
        let oldHubDial = try #require(await oldHubDials.next())
        let oldHubSession = FakeSession()
        oldHubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            oldHubCalls.record(frame)
            if frame["call"]?.stringValue == "snapshot" {
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]],
                ]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "old-hub"]]
        }
        oldHubDial.give(
            .welcomed(
                session: oldHubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        oldHubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        var oldPeerDials = oldPeerClient.dials.makeAsyncIterator()
        let oldPeerDial = try #require(await oldPeerDials.next())
        let oldPeerSession = FakeSession()
        oldPeerSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "old-peer"]]
        }
        oldPeerDial.give(
            .welcomed(
                session: oldPeerSession,
                welcome: IrohWelcome(
                    device: "dev-peer", hostId: "hPeer", hostName: "Second Mac",
                    relays: [], lookup: .none, addrs: peerDaemon.addrs, wss: nil)))
        oldPeerSession.deliver(.frame(dpHostsJSON([(id: "hPeer", name: "Second Mac")])))

        #expect(await dpUntil {
            model.store.host("hHub")?.online == true
                && model.store.host("hPeer")?.online == true
                && model.store.host("hVM")?.snapshot?.capabilities?.directPair == true
        })

        // 1. Block activePauseCleanup inside MultiRelay.pause() drain.
        let pauseEntered = DPGate()
        let allowPauseFinish = DPGate()
        defer { allowPauseFinish.open() }
        await model.multiRelay.setBeforePauseDrain {
            pauseEntered.open()
            await allowPauseFinish.wait()
        }

        model.backgrounded()
        await pauseEntered.wait()

        // 2. Foreground while drain is still in flight, then immediately tap Connect directly.
        model.foregrounded()
        model.connectDirectly(hostId: "hVM")
        #expect(model.directPairingHostId == "hVM")
        #expect(oldHubCalls.calls(named: "direct_pair").isEmpty)

        // 3. Unblock pause cleanup: old endpoints close, and foregrounded() MUST still resume
        // BOTH existing slots (hHub and hPeer) without being invalidated by connectDirectly().
        allowPauseFinish.open()
        #expect(await dpUntil { oldHubClient.isClosed && oldPeerClient.isClosed })
        #expect(await dpUntil {
            endpoints.clients(forSecret: hubSecret).count == 2
                && endpoints.clients(forSecret: peerSecret).count == 2
        })
        let resumedHubClient = endpoints.clients(forSecret: hubSecret)[1]
        let resumedPeerClient = endpoints.clients(forSecret: peerSecret)[1]

        // Resume hPeer first and verify connectDirectly waits cleanly for hHub to advertise hVM.
        var resumedPeerDials = resumedPeerClient.dials.makeAsyncIterator()
        let resumedPeerDial = try #require(await resumedPeerDials.next())
        let resumedPeerSession = FakeSession()
        resumedPeerSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "peer"]]
        }
        resumedPeerDial.give(
            .welcomed(
                session: resumedPeerSession,
                welcome: IrohWelcome(
                    device: "dev-peer", hostId: "hPeer", hostName: "Second Mac",
                    relays: [], lookup: .none, addrs: peerDaemon.addrs, wss: nil)))
        resumedPeerSession.deliver(.frame(dpHostsJSON([(id: "hPeer", name: "Second Mac")])))
        #expect(await dpUntil { model.store.host("hPeer")?.online == true })
        #expect(!resumedPeerClient.isClosed)
        #expect(model.directPairingHostId == "hVM")
        #expect(model.directPairErrors["hVM"] == nil)
        #expect(endpoints.count == 4)

        // Now welcome resumed hHub and re-advertise hVM: connectDirectly must wake up, send
        // direct_pair on the resumed hub, dial hVM, and promote hVM cleanly.
        var resumedHubDials = resumedHubClient.dials.makeAsyncIterator()
        let resumedHubDial = try #require(await resumedHubDials.next())
        let resumedHubSession = FakeSession()
        resumedHubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            resumedHubCalls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]],
                ]
            case "direct_pair":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM", "expiresAt": 1_800_000_000],
                ]
            default:
                return ["type": "result", "host": host, "id": id, "result": ["via": "resumed-hub"]]
            }
        }
        resumedHubDial.give(
            .welcomed(
                session: resumedHubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        resumedHubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { model.store.host("hHub")?.online == true })
        #expect(!resumedHubClient.isClosed)
        #expect(await dpUntil { endpoints.count == 5 })
        #expect(oldHubCalls.calls(named: "direct_pair").isEmpty, "must never send direct_pair on draining pre-pause hub")
        #expect(resumedHubCalls.calls(named: "direct_pair").count == 1)

        let vmClient = try #require(endpoints.client(4))
        var vmDials = vmClient.dials.makeAsyncIterator()
        let vmPairDial = try #require(await vmDials.next())
        vmPairDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.directPairErrors["hVM"] == nil)
        #expect(model.store.error == nil)

        let vmStoreDial = try #require(await vmDials.next())
        let vmSession = FakeSession()
        vmSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "direct"]]
        }
        vmStoreDial.give(
            .welcomed(
                session: vmSession,
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        vmSession.deliver(.frame(dpHostsJSON([(id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { model.pairingStatuses["hVM"]?.state == .open })
        #expect(model.pairingStatuses["hHub"]?.state == .open)
        #expect(model.pairingStatuses["hPeer"]?.state == .open)

        let directReply = try await model.multiRelay.call(host: "hVM", "ping")
        #expect(directReply["via"]?.stringValue == "direct")
        let peerReply = try await model.multiRelay.call(host: "hPeer", "ping")
        #expect(peerReply["via"]?.stringValue == "peer")
    }

    @Test func connectDirectlyDuringBackgroundGraceCancelsPendingPause() async throws {
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model = harness.model
        let hubClient = try #require(harness.endpoints.client(0))

        // Enter background grace period (default 5s delay -> sleeping on harness.clock).
        model.backgrounded()
        #expect(await dpUntil { harness.clock.sleeping == 1 })

        // Calling connectDirectly cancels the pending pauseTask and proceeds without tearing down hHub.
        model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { harness.endpoints.count == 2 })
        #expect(harness.clock.sleeping == 1, "pending pauseTask must be cancelled, leaving only directPairTimeout")
        #expect(!hubClient.isClosed)

        var vmDials = try #require(harness.endpoints.client(1)).dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        pairDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(!hubClient.isClosed)
    }

    @Test func directUpgradeFromSingleHubSwitchesDefaultOrderingToAllComputersAndSurvivesHubOffline() async throws {
        // 1. Single paired hub with default orderingHost == "hHub": direct upgrade to hVM must
        // switch orderingHost to All computers so closing the hub keeps header, sidebar, and New
        // Message working seamlessly on the VM.
        let harness = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        let model = harness.model
        model.chooseOrderingHost("hHub")
        #expect(model.orderingHost == "hHub")

        model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { harness.endpoints.count == 2 })
        var vmDials = try #require(harness.endpoints.client(1)).dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        pairDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.orderingHost == ThreadGrouping.allHosts)
        #expect(harness.defaults.string(forKey: "sidebarOrderingHost") == ThreadGrouping.allHosts)

        // Establish hVM's direct session carrying a live thread created while the laptop is closed.
        let storeDial = try #require(await vmDials.next())
        let vmSession = FakeSession()
        vmSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return [
                    "type": "result", "host": host, "id": id,
                    "result": [
                        "threads": [[
                            "id": "t-vm-live", "title": "VM task while laptop closed",
                            "cwd": "/vm", "model": "m", "placement": "active", "position": 0,
                            "status": "idle", "unread": false,
                        ]],
                        "items": [], "queued": [], "alerts": [:],
                        "capabilities": ["newThreads": true],
                    ],
                ]
            }
            return ["type": "result", "host": host, "id": id, "result": ["via": "direct"]]
        }
        storeDial.give(
            .welcomed(
                session: vmSession,
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        vmSession.deliver(.frame(dpHostsJSON([(id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { model.store.host("hVM")?.thread("t-vm-live") != nil })

        // Close the desktop hub (lid closed): header tracks All computers (connected via hVM),
        // selectedHost resolves to online hVM (for New Message), and live hVM thread stays visible.
        harness.hubSession.end(.unreachable("laptop closed"))
        #expect(await dpUntil { model.store.host("hHub")?.online == false })
        #expect(model.isShowingAllComputers)
        #expect(model.selectedHost?.id == "hVM")
        let hostButton = HostButton(model: model)
        #expect(hostButton.displayName == "All computers")
        #expect(hostButton.available)
        #expect(hostButton.isConnected)
        let sections = ThreadGrouping.byWarp(
            hosts: model.store.hosts, orderingHost: ThreadGrouping.allHosts,
            placement: .active, preferredOrderingHost: model.unifiedOrderingHost)
        #expect(sections.flatMap(\.rows).contains { $0.thread.id == "t-vm-live" })
    }

    @Test func directUpgradeFromMultiplePairingsPreservesExplicitHubFilter() async throws {
        let peerEp = "c93ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a773"
        let peerDaemon = IrohDaemonAddress(endpointId: peerEp, relays: [], lookup: .none, addrs: ["192.0.2.30:7842"])
        let endpoints2 = DPEndpoints()
        let pairings2 = InMemoryDirectPairingStore([
            DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub"),
            DirectPairing(iroh: peerDaemon, wss: nil, hostId: "hPeer", hostName: "Second Mac", device: "dev-peer"),
        ])
        let transportKeys2 = InMemoryTransportKeyStore()
        try transportKeys2.save(Data(repeating: 0x11, count: 32), endpointId: dpHubEp)
        try transportKeys2.save(Data(repeating: 0x22, count: 32), endpointId: peerEp)
        let core2 = PhoneCore(
            parseLink: { _ in .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hVM", name: "Build VM")) },
            newTransportSecret: { endpoints2.nextSecret() },
            makeClient: { secret, _, _ in endpoints2.makeClient(secret) })
        let defaults2 = UserDefaults(suiteName: "ai.river.pilot.direct-pair-tests.\(UUID().uuidString)")!
        defaults2.set("hHub", forKey: "sidebarOrderingHost")
        let model2 = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings2,
            transportKeys: transportKeys2,
            removals: InMemoryPendingRemovalStore(),
            core: core2,
            device: dpDevice,
            defaults: defaults2)
        model2.start()
        #expect(await dpUntil { endpoints2.count == 2 })
        var hubDials2 = try #require(endpoints2.client(0)).dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]],
                ]
            }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { model2.store.host("hVM")?.snapshot?.capabilities?.directPair == true })
        #expect(model2.orderingHost == "hHub")

        model2.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { endpoints2.count == 3 })
        var vmDials2 = try #require(endpoints2.client(2)).dials.makeAsyncIterator()
        try #require(await vmDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model2.isDirectlyPaired("hVM") && model2.directPairingHostId == nil })
        #expect(model2.orderingHost == "hHub", "3rd-computer upgrade must preserve explicit multi-computer filter")
    }

    @Test func directUpgradeWithEmptyOrderingAndManualQrUpgradeOfKnownProxiedHostSwitchToAllComputers() async throws {
        // 1. Empty orderingHost on 1->2 direct upgrade switches to All computers.
        let harness1 = try await makeProxiedHarness { frame in
            guard let id = frame["id"], let host = frame["host"] else { return nil }
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"],
            ]
        }
        #expect(harness1.model.orderingHost == "")
        harness1.model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { harness1.endpoints.count == 2 })
        var vmDials1 = try #require(harness1.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials1.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { harness1.model.isDirectlyPaired("hVM") && harness1.model.directPairingHostId == nil })
        #expect(harness1.model.orderingHost == ThreadGrouping.allHosts)

        // 2. Manual QR pairing of a computer already known via the hub while on default hHub
        // switches to All computers as well (matching Android's QR path).
        let harness2 = try await makeProxiedHarness { _ in nil }
        harness2.model.chooseOrderingHost("hHub")
        #expect(harness2.model.orderingHost == "hHub")
        harness2.model.pair(link: dpVmLink)
        #expect(await dpUntil { harness2.endpoints.count == 2 })
        var vmDials2 = try #require(harness2.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { harness2.model.isDirectlyPaired("hVM") && harness2.model.pairingState == .idle })
        #expect(harness2.model.orderingHost == ThreadGrouping.allHosts)
    }
}
