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
        autoDirectPair: Bool = false,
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
            defaults: ud,
            autoDirectPair: autoDirectPair)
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
            defaults: defaults2,
            autoDirectPair: false)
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
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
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
            backgroundPauseDelay: .zero,
            autoDirectPair: false)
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
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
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
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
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
            defaults: defaults2,
            autoDirectPair: false)
        model2.start()
        #expect(await dpUntil { endpoints2.count == 2 })
        var hubDials2 = try #require(endpoints2.client(0)).dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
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

    // MARK: - Automatic background direct pairing (default autoDirectPair == true)

    private nonisolated static let dpAutoCaps: JSONValue = ["directPair": true, "directPairRecoverable": true]

    private struct AutoContext {
        let model: AppModel
        let endpoints: DPEndpoints
        let pairings: InMemoryDirectPairingStore
        let transportKeys: InMemoryTransportKeyStore
        let clock: DPStepClock
        let defaults: UserDefaults
        let calls: DPCallRecorder
    }

    private func makeAutoModel(
        defaults: UserDefaults? = nil,
        removals: InMemoryPendingRemovalStore = InMemoryPendingRemovalStore(),
        cacheDirectory: URL? = nil,
        backgroundPauseDelay: Duration = .seconds(5),
        extraLinks: [String: AnyPairingLink] = [:]
    ) throws -> AutoContext {
        let endpoints = DPEndpoints()
        let hubPairing = DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub")
        let pairings = InMemoryDirectPairingStore([hubPairing])
        let transportKeys = InMemoryTransportKeyStore()
        try transportKeys.save(Data(repeating: 0x11, count: 32), endpointId: dpHubEp)
        let clock = DPStepClock()
        let calls = DPCallRecorder()
        let ud = defaults ?? UserDefaults(suiteName: "ai.river.pilot.auto-dp.\(UUID().uuidString)")!
        let core = PhoneCore(
            parseLink: { text in
                if let custom = extraLinks[text] { return custom }
                if text == dpVmLink {
                    return .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: "hVM", name: "Build VM"))
                }
                throw PairingLinkProblem.notALink
            },
            newTransportSecret: { endpoints.nextSecret() },
            makeClient: { secret, _, _ in endpoints.makeClient(secret) })
        // Intentionally omit `autoDirectPair` to exercise the production default (`true`).
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(key: SoftwareDeviceKey()),
            pairings: pairings,
            transportKeys: transportKeys,
            removals: removals,
            core: core,
            device: dpDevice,
            sleep: { [clock] in try await clock.sleep(for: $0) },
            defaults: ud,
            backgroundPauseDelay: backgroundPauseDelay,
            cacheDirectory: cacheDirectory)
        return AutoContext(
            model: model, endpoints: endpoints, pairings: pairings, transportKeys: transportKeys,
            clock: clock, defaults: ud, calls: calls)
    }

    private func dpJSONString(_ frame: JSONValue) -> String {
        String(decoding: try! JSONCoding.encoder.encode(frame), as: UTF8.self)
    }

    @Test func autoDirectPairEndToEndFailoverWhenLaptopOfflineKeepsVmInteractiveAndCalmBanner() async throws {
        // 1. Phone paired ONLY with laptop hub, default orderingHost == "hHub", autoDirectPair default true.
        let ud = UserDefaults(suiteName: "ai.river.pilot.auto-dp-failover.\(UUID().uuidString)")!
        ud.set("hHub", forKey: "sidebarOrderingHost")
        let ctx = try makeAutoModel(defaults: ud)
        let model = ctx.model
        let completionsBefore = model.pairingCompletions
        model.start()

        #expect(await dpUntil { ctx.endpoints.count == 1 })
        let hubClient = try #require(ctx.endpoints.client(0))
        var hubDials = hubClient.dials.makeAsyncIterator()
        let hubDial = try #require(await hubDials.next())
        let hubSession = FakeSession()
        let calls = ctx.calls
        hubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps],
                ]
            case "direct_pair":
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM", "expiresAt": 1_800_000_000],
                ]
            default:
                return ["type": "result", "host": host, "id": id, "result": ["via": "hub"]]
            }
        }
        hubDial.give(
            .welcomed(
                session: hubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        // 2. Phone automatically initiates direct_pair for hVM without any user tap.
        #expect(await dpUntil { ctx.endpoints.count == 2 })
        #expect(model.directPairingHostId == "hVM" && model.directPairIsAutomatic)
        var vmDials = try #require(ctx.endpoints.client(1)).dials.makeAsyncIterator()
        let pairDial = try #require(await vmDials.next())
        pairDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))

        // Silent promotion switches default orderingHost to All computers.
        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.orderingHost == ThreadGrouping.allHosts)
        #expect(ctx.defaults.string(forKey: "sidebarOrderingHost") == ThreadGrouping.allHosts)
        #expect(model.pairingState == .idle)
        #expect(model.pairingCompletions == completionsBefore)
        #expect(model.notice == nil)
        #expect(model.store.error == nil)
        #expect(model.directPairErrors.isEmpty)

        // 3. Establish hVM's direct session carrying a live running thread.
        let vmCalls = DPCallRecorder()
        let storeDial = try #require(await vmDials.next())
        let vmSession = FakeSession()
        vmSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            vmCalls.record(frame)
            if frame["call"]?.stringValue == "snapshot" {
                return [
                    "type": "result", "host": host, "id": id,
                    "result": [
                        "threads": [[
                            "id": "t-vm-live", "title": "VM build running independently",
                            "cwd": "/vm", "model": "m", "placement": "active", "position": 0,
                            "status": "running", "unread": false,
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
        #expect(await dpUntil { model.store.host("hVM")?.thread("t-vm-live") != nil && model.pairingStatuses["hVM"]?.state == .open })

        // 4. Laptop hub goes offline and enters automatic background retry (retrying == true, state == .connecting).
        hubSession.end(.unreachable("laptop closed"))
        #expect(await dpUntil { model.store.host("hHub")?.online == false && model.pairingStatuses["hHub"]?.retrying == true })
        ctx.clock.step()
        let retryHubDial = try #require(await hubDials.next())
        #expect(await dpUntil {
            model.pairingStatuses["hHub"]?.state == .connecting && model.pairingStatuses["hHub"]?.retrying == true
        })

        // 5. Header stays connected ("All computers"), VM live thread renders, retrying laptop shows calm offline banner with NO spinner.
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
        let banner = SyncBanner(
            store: model.store, hosts: model.store.hosts, pairingStatuses: model.pairingStatuses)
        #expect(banner.syncLabel == "Desktop Hub offline")
        #expect(!banner.isBusy, "retrying laptop must show calm offline banner with no spinner")

        // 6. Send/steer and create_thread on hVM succeed directly over vmSession, never touching hub.
        await model.store.send(host: "hVM", threadId: "t-vm-live", prompt: "steer follow-up", request: "req-steer").value
        let created = try await model.store.startThread(host: "hVM", id: "t-vm-new", request: "req-new", prompt: "New VM task")
        #expect(created.host == "hVM")
        #expect(vmCalls.calls(named: "act").count == 1)
        #expect(vmCalls.calls(named: "create_thread").count == 1)
        #expect(ctx.calls.calls(named: "act").isEmpty)
        #expect(ctx.calls.calls(named: "create_thread").isEmpty)
        retryHubDial.cancel()
    }

    @Test func autoDirectPairSerializesMultipleVmsInSortedOrderAndContinuesAfterQuietFailure() async throws {
        let epA = "c13ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a773"
        let epB = "d24ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a774"
        let epGate = "e35ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a775"
        let daemonA = IrohDaemonAddress(endpointId: epA, relays: [], lookup: .none, addrs: ["192.0.2.30:7842"])
        let daemonB = IrohDaemonAddress(endpointId: epB, relays: [], lookup: .none, addrs: ["192.0.2.31:7842"])
        let daemonGate = IrohDaemonAddress(endpointId: epGate, relays: [], lookup: .none, addrs: ["192.0.2.32:7842"])
        let linkA = "river-pilot://pair?v=2&node=\(epA)&code=\(dpVmCode)&host=hVMA&name=VM%20A"
        let linkB = "river-pilot://pair?v=2&node=\(epB)&code=\(dpVmCode)&host=hVMB&name=VM%20B"
        let linkGate = "river-pilot://pair?v=2&node=\(epGate)&code=\(dpVmCode)&host=hGate&name=Gate"
        let ctx = try makeAutoModel(extraLinks: [
            linkA: .v2(IrohPairingLink(daemon: daemonA, code: dpVmCode, host: "hVMA", name: "VM A")),
            linkB: .v2(IrohPairingLink(daemon: daemonB, code: dpVmCode, host: "hVMB", name: "VM B")),
            linkGate: .v2(IrohPairingLink(daemon: daemonGate, code: dpVmCode, host: "hGate", name: "Gate")),
        ])
        let model = ctx.model
        model.start()

        #expect(await dpUntil { ctx.endpoints.count == 1 })
        var hubDials = try #require(ctx.endpoints.client(0)).dials.makeAsyncIterator()
        let hubDial = try #require(await hubDials.next())
        let hubSession = FakeSession()
        let pendingVmSnapIds = Shared<[(host: String, id: JSONValue)]>([])
        let pendingDirectPairA = Shared<JSONValue?>(nil)
        let calls = ctx.calls
        hubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let h = host.stringValue ?? ""
                if h == "hVMA" || h == "hVMB" {
                    pendingVmSnapIds.value.append((h, id))
                    return nil
                }
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            case "direct_pair":
                if host.stringValue == "hVMA" {
                    pendingDirectPairA.value = id
                    return nil
                }
                return [
                    "type": "result", "host": host, "id": id,
                    "result": ["link": .string(linkB), "host": "hVMB", "name": "VM B"],
                ]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        hubDial.give(
            .welcomed(
                session: hubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        // Advertise hVMB before hVMA to verify sorted ID order when both are eligible.
        hubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVMB", name: "VM B"), (id: "hVMA", name: "VM A")])))
        #expect(await dpUntil { model.store.host("hHub")?.syncGeneration == 1 && pendingVmSnapIds.value.count == 2 })

        // Hold auto scheduling with an active manual pairing while both VM snapshots land so
        // scheduleAutoDirectPair sees both current snapshots together (without triggering a resync).
        model.pair(link: linkGate)
        #expect(await dpUntil { ctx.endpoints.count == 2 && model.pairingState.isPairing })
        for (h, id) in pendingVmSnapIds.value {
            hubSession.deliver(.frame(dpJSONString([
                "type": "result", "host": .string(h), "id": id,
                "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
            ])))
        }
        #expect(await dpUntil { model.store.hasCurrentSnapshot("hVMA") && model.store.hasCurrentSnapshot("hVMB") })
        #expect(ctx.calls.calls(named: "direct_pair").isEmpty)

        // Ending the manual pairing runs scheduleAutoDirectPair: picks hVMA first (sorted ID) and serializes.
        model.cancelPairing()
        #expect(await dpUntil { pendingDirectPairA.value != nil && model.directPairingHostId == "hVMA" && model.directPairIsAutomatic })
        #expect(ctx.calls.calls(named: "direct_pair").compactMap { $0["host"]?.stringValue } == ["hVMA"])

        // Quietly fail hVMA -> zero error recorded, and hVMB automatically upgrades next!
        hubSession.deliver(.frame(dpJSONString([
            "type": "error", "host": "hVMA", "id": try #require(pendingDirectPairA.value),
            "error": "VM A temporarily busy",
        ])))
        #expect(await dpUntil { ctx.endpoints.count == 3 })
        #expect(ctx.calls.calls(named: "direct_pair").compactMap { $0["host"]?.stringValue } == ["hVMA", "hVMB"])
        var bDials = try #require(ctx.endpoints.client(2)).dials.makeAsyncIterator()
        try #require(await bDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-b", hostId: "hVMB", hostName: "VM B",
                    relays: [], lookup: .none, addrs: daemonB.addrs, wss: nil)))

        #expect(await dpUntil { model.isDirectlyPaired("hVMB") && model.directPairingHostId == nil })
        #expect(!model.isDirectlyPaired("hVMA"))
        #expect(model.directPairErrors.isEmpty)
        #expect(model.store.error == nil)
        #expect(model.notice == nil)
        #expect(model.pairingState == .idle)
    }

    @Test func autoDirectPairSkipsUnsupportedAndDiskCachedSnapshotsUntilLiveSync() async throws {
        // Pre-seed disk-cached sidebar for cachedVmId with directPair + directPairRecoverable = true (syncGeneration == 0 at launch).
        let cachedVmId = "11111111-1111-1111-1111-111111111111"
        let cachedVmLink = "river-pilot://pair?v=2&node=\(dpVmEp)&code=\(dpVmCode)&host=\(cachedVmId)&name=Build%20VM"
        let epRo = "c13ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a773"
        let epRf = "d24ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a774"
        let daemonRo = IrohDaemonAddress(endpointId: epRo, relays: [], lookup: .none, addrs: ["192.0.2.30:7842"])
        let daemonRf = IrohDaemonAddress(endpointId: epRf, relays: [], lookup: .none, addrs: ["192.0.2.31:7842"])
        let linkRo = "river-pilot://pair?v=2&node=\(epRo)&code=\(dpVmCode)&host=hRecoverOmitted&name=Older%20VM"
        let linkRf = "river-pilot://pair?v=2&node=\(epRf)&code=\(dpVmCode)&host=hRecoverFalse&name=No-Reissue%20VM"
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-dp-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let cachedVM = HostState(
            id: cachedVmId, name: "Build VM", online: false, lastSeen: Date(),
            snapshot: Snapshot(capabilities: Capabilities(directPair: true, directPairRecoverable: true), sidebarThreads: []),
            warps: [], questionBatches: false, error: nil, syncGeneration: 0)
        SavedSidebar.save(cachedVM, in: cacheDir, at: Date())
        await SavedSidebar.drain()

        let ctx = try makeAutoModel(
            cacheDirectory: cacheDir,
            extraLinks: [
                cachedVmLink: .v2(IrohPairingLink(daemon: dpVmDaemon, code: dpVmCode, host: cachedVmId, name: "Build VM")),
                linkRo: .v2(IrohPairingLink(daemon: daemonRo, code: dpVmCode, host: "hRecoverOmitted", name: "Older VM")),
                linkRf: .v2(IrohPairingLink(daemon: daemonRf, code: dpVmCode, host: "hRecoverFalse", name: "No-Reissue VM")),
            ])
        let model = ctx.model
        model.start()

        #expect(await dpUntil { ctx.endpoints.count == 1 })
        var hubDials = try #require(ctx.endpoints.client(0)).dials.makeAsyncIterator()
        let hubDial = try #require(await hubDials.next())
        let hubSession = FakeSession()
        let vmSnapId = Shared<JSONValue?>(nil)
        let vmSnapCount = Shared<Int>(0)
        let calls = ctx.calls
        hubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                switch host.stringValue {
                case cachedVmId:
                    vmSnapId.value = id
                    vmSnapCount.value += 1
                    return nil
                case "hFalse":
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": false]]]
                case "hPairFalse":
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": false, "directPairRecoverable": true]]]
                case "hRecoverOmitted":
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]]]
                case "hRecoverFalse":
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true, "directPairRecoverable": false]]]
                default:
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
                }
            case "direct_pair":
                switch host.stringValue {
                case cachedVmId:
                    return ["type": "result", "host": host, "id": id, "result": ["link": .string(cachedVmLink), "host": .string(cachedVmId), "name": "Build VM"]]
                case "hRecoverOmitted":
                    return ["type": "result", "host": host, "id": id, "result": ["link": .string(linkRo), "host": "hRecoverOmitted", "name": "Older VM"]]
                case "hRecoverFalse":
                    return ["type": "result", "host": host, "id": id, "result": ["link": .string(linkRf), "host": "hRecoverFalse", "name": "No-Reissue VM"]]
                default:
                    return ["type": "error", "host": host, "id": id, "error": "unexpected direct_pair"]
                }
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        hubDial.give(
            .welcomed(
                session: hubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession.deliver(.frame(dpHostsJSON([
            (id: "hHub", name: "Desktop Hub"),
            (id: "hFalse", name: "False VM"),
            (id: "hOmitted", name: "Legacy VM"),
            (id: "hPairFalse", name: "Pair-False VM"),
            (id: "hRecoverOmitted", name: "Older VM"),
            (id: "hRecoverFalse", name: "No-Reissue VM"),
            (id: cachedVmId, name: "Build VM"),
        ])))

        #expect(await dpUntil {
            model.store.host("hHub")?.syncGeneration == 1
                && model.store.host("hFalse")?.syncGeneration == 1
                && model.store.host("hOmitted")?.syncGeneration == 1
                && model.store.host("hPairFalse")?.syncGeneration == 1
                && model.store.host("hRecoverOmitted")?.syncGeneration == 1
                && model.store.host("hRecoverFalse")?.syncGeneration == 1
                && vmSnapCount.value == 1
                && model.store.host(cachedVmId)?.online == true
                && model.store.host(cachedVmId)?.syncGeneration == 0
                && model.store.host(cachedVmId)?.snapshot?.capabilities?.directPair == true
                && model.store.host(cachedVmId)?.snapshot?.capabilities?.directPairRecoverable == true
        })

        // Disk-cached capabilities (syncGeneration == 0) and hosts missing directPairRecoverable == true
        // trigger ZERO auto calls, even after foregrounded().
        model.foregrounded()
        #expect(await dpUntil { vmSnapCount.value >= 2 && model.store.host("hHub")?.syncGeneration ?? 0 >= 2 })
        _ = try await model.multiRelay.call(host: "hRecoverOmitted", "ping")
        #expect(model.directPairingHostId == nil)
        #expect(ctx.calls.calls(named: "direct_pair").isEmpty)

        // Deliver live snapshot for cachedVmId (syncGeneration becomes 1) -> auto-pairs cachedVmId ONLY.
        hubSession.deliver(.frame(dpJSONString([
            "type": "result", "host": .string(cachedVmId), "id": try #require(vmSnapId.value),
            "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
        ])))
        #expect(await dpUntil { ctx.endpoints.count == 2 })
        #expect(ctx.calls.calls(named: "direct_pair").compactMap { $0["host"]?.stringValue } == [cachedVmId])
        var vmDials = try #require(ctx.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: cachedVmId, hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired(cachedVmId) && model.directPairingHostId == nil })

        // Manual "Connect directly" stays gated on directPair == true alone and still succeeds on
        // hosts whose directPairRecoverable is missing or false.
        #expect(model.canDirectPair(try #require(model.store.host("hRecoverOmitted"))))
        #expect(model.canDirectPair(try #require(model.store.host("hRecoverFalse"))))
        model.connectDirectly(hostId: "hRecoverOmitted")
        #expect(await dpUntil { ctx.endpoints.count == 3 })
        var roDials = try #require(ctx.endpoints.client(2)).dials.makeAsyncIterator()
        try #require(await roDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-ro", hostId: "hRecoverOmitted", hostName: "Older VM",
                    relays: [], lookup: .none, addrs: daemonRo.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hRecoverOmitted") && model.directPairingHostId == nil })

        model.connectDirectly(hostId: "hRecoverFalse")
        #expect(await dpUntil { ctx.endpoints.count == 4 })
        var rfDials = try #require(ctx.endpoints.client(3)).dials.makeAsyncIterator()
        try #require(await rfDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-rf", hostId: "hRecoverFalse", hostName: "No-Reissue VM",
                    relays: [], lookup: .none, addrs: daemonRf.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hRecoverFalse") && model.directPairingHostId == nil })
        #expect(
            ctx.calls.calls(named: "direct_pair").compactMap { $0["host"]?.stringValue }
                == [cachedVmId, "hRecoverOmitted", "hRecoverFalse"])
    }

    @Test func autoDirectPairForgetHardStopSurvivesRestartAndClearsOnlyOnManualSuccess() async throws {
        let sharedDefaults = UserDefaults(suiteName: "ai.river.pilot.auto-dp-forget.\(UUID().uuidString)")!

        // Launch 1: auto-pairs hVM silently, then user forgets hVM -> hard stop in same session.
        let ctx1 = try makeAutoModel(defaults: sharedDefaults)
        ctx1.model.start()
        #expect(await dpUntil { ctx1.endpoints.count == 1 })
        var hubDials1 = try #require(ctx1.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        let calls1 = ctx1.calls
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls1.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": ["ok": true]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx1.endpoints.count == 2 })
        var vmDials1 = try #require(ctx1.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials1.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { ctx1.model.isDirectlyPaired("hVM") && ctx1.model.directPairingHostId == nil })

        let vmSession1 = FakeSession()
        vmSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            if frame["call"]?.stringValue == "snapshot" {
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            return ["type": "result", "host": host, "id": id, "result": ["ok": true]]
        }
        try #require(await vmDials1.next()).give(
            .welcomed(
                session: vmSession1,
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        vmSession1.deliver(.frame(dpHostsJSON([(id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { ctx1.model.pairingStatuses["hVM"]?.state == .open })

        await ctx1.model.forget(hostId: "hVM")
        #expect(!ctx1.model.isDirectlyPaired("hVM"))
        #expect((sharedDefaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))
        // Forget lifts suppression after draining relay updates. Until then the store drops the hub's re-advertisement.
        try #require(await dpUntil {
            ctx1.model.multiRelay.proxyHub(for: "hVM") == "hHub" && ctx1.model.store.suppressedHosts["hVM"] == nil
        })
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub")])))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { ctx1.model.store.host("hVM").map { $0.online && $0.syncGeneration > 0 } == true })
        let genBefore = try #require(ctx1.model.store.host("hVM")?.syncGeneration)
        ctx1.model.store.resync()
        #expect(await dpUntil { (ctx1.model.store.host("hVM")?.syncGeneration ?? 0) > genBefore })
        #expect(ctx1.model.directPairingHostId == nil)
        #expect(ctx1.calls.calls(named: "direct_pair").count == 1, "must never auto-re-pair after Forget in same session")

        // Launch 2 (simulated app restart with same UserDefaults): STILL never auto-re-paired!
        let failManual = Shared<Bool>(true)
        let ctx2 = try makeAutoModel(defaults: sharedDefaults)
        ctx2.model.start()
        #expect(await dpUntil { ctx2.endpoints.count == 1 })
        var hubDials2 = try #require(ctx2.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        let calls2 = ctx2.calls
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls2.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                if failManual.value {
                    return ["type": "error", "host": host, "id": id, "error": "Manual direct pair failed"]
                }
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { ctx2.model.store.host("hVM")?.syncGeneration == 1 })
        #expect(ctx2.model.directPairingHostId == nil)
        #expect(ctx2.calls.calls(named: "direct_pair").isEmpty, "persisted opt-out must block auto-re-pair across restart")

        // Manual "Connect directly" failure leaves opt-out persisted.
        ctx2.model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { ctx2.model.directPairingHostId == nil && ctx2.model.directPairErrors["hVM"] != nil })
        #expect((sharedDefaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))

        // Manual "Connect directly" success clears persisted opt-out.
        failManual.value = false
        ctx2.model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { ctx2.endpoints.count == 2 })
        var vmDials2 = try #require(ctx2.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { ctx2.model.isDirectlyPaired("hVM") && ctx2.model.directPairingHostId == nil })
        #expect(!(sharedDefaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))

        // Forget again, then verify manual QR pairing success clears opt-out as well.
        await ctx2.model.forget(hostId: "hVM")
        #expect((sharedDefaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))
        ctx2.model.pair(link: dpVmLink)
        #expect(await dpUntil { ctx2.endpoints.count == 3 })
        var qrDials = try #require(ctx2.endpoints.client(2)).dials.makeAsyncIterator()
        try #require(await qrDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { ctx2.model.isDirectlyPaired("hVM") && ctx2.model.pairingState == .idle })
        #expect(!(sharedDefaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))
    }

    @Test func autoDirectPairDaemon4001LiveRemovalAndHandshakeRefusalSurviveRestart() async throws {
        // (a) Live 4001 closeNotPaired persists opt-out across restart.
        let udLive = UserDefaults(suiteName: "ai.river.pilot.auto-dp-4001-live.\(UUID().uuidString)")!
        let ctx1 = try makeAutoModel(defaults: udLive)
        ctx1.model.start()
        #expect(await dpUntil { ctx1.endpoints.count == 1 })
        var hubDials1 = try #require(ctx1.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        let calls1 = ctx1.calls
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls1.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx1.endpoints.count == 2 })
        var vmDials1 = try #require(ctx1.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials1.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { ctx1.model.isDirectlyPaired("hVM") })
        let vmSession1 = FakeSession()
        try #require(await vmDials1.next()).give(
            .welcomed(
                session: vmSession1,
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        vmSession1.end(.closed(code: Direct.closeNotPaired, reason: Direct.Reason.revoked))
        #expect(await dpUntil { !ctx1.model.isDirectlyPaired("hVM") && ctx1.model.notice != nil })
        #expect((udLive.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))

        // Restart with same UserDefaults -> zero direct_pair calls.
        let ctx2 = try makeAutoModel(defaults: udLive)
        ctx2.model.start()
        #expect(await dpUntil { ctx2.endpoints.count == 1 })
        var hubDials2 = try #require(ctx2.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        let calls2 = ctx2.calls
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls2.record(frame)
            let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
            return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
        }
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { ctx2.model.store.host("hVM")?.syncGeneration == 1 })
        #expect(ctx2.model.directPairingHostId == nil)
        #expect(ctx2.calls.calls(named: "direct_pair").isEmpty)

        // (b) 4001 refusal during direct_pair Iroh handshake fails quietly and persists opt-out across restart.
        let udHandshake = UserDefaults(suiteName: "ai.river.pilot.auto-dp-4001-hs.\(UUID().uuidString)")!
        let ctx3 = try makeAutoModel(defaults: udHandshake)
        ctx3.model.start()
        #expect(await dpUntil { ctx3.endpoints.count == 1 })
        var hubDials3 = try #require(ctx3.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession3 = FakeSession()
        let calls3 = ctx3.calls
        hubSession3.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls3.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials3.next()).give(
            .welcomed(
                session: hubSession3,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession3.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx3.endpoints.count == 2 })
        var vmDials3 = try #require(ctx3.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await vmDials3.next()).fail(.closed(code: Direct.closeNotPaired, reason: Direct.Reason.revoked))
        #expect(await dpUntil { ctx3.model.directPairingHostId == nil })
        #expect(!ctx3.model.isDirectlyPaired("hVM"))
        #expect(ctx3.model.directPairErrors.isEmpty)
        #expect(ctx3.model.store.error == nil)
        #expect(ctx3.model.notice == nil)
        #expect((udHandshake.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM"))

        // Restart with same UserDefaults -> zero direct_pair calls.
        let ctx4 = try makeAutoModel(defaults: udHandshake)
        ctx4.model.start()
        #expect(await dpUntil { ctx4.endpoints.count == 1 })
        var hubDials4 = try #require(ctx4.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession4 = FakeSession()
        let calls4 = ctx4.calls
        hubSession4.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls4.record(frame)
            let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
            return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
        }
        try #require(await hubDials4.next()).give(
            .welcomed(
                session: hubSession4,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession4.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))
        #expect(await dpUntil { ctx4.model.store.host("hVM")?.syncGeneration == 1 })
        #expect(ctx4.model.directPairingHostId == nil)
        #expect(ctx4.calls.calls(named: "direct_pair").isEmpty)
    }

    @Test func autoDirectPairSkipsHostWithPendingRemovalMark() async throws {
        // (a) Pre-seed a pending removal mark left by an earlier app version (empty directPairOptOut):
        // while unpair fails (peer offline), the mark stays and blocks auto direct-pairing.
        let vmPairing = DirectPairing(iroh: dpVmDaemon, wss: nil, hostId: "hVM", hostName: "Build VM", device: "dev-vm")
        let removals = InMemoryPendingRemovalStore([PendingRemoval(pairing: vmPairing, transportSecret: nil)])
        let ctx = try makeAutoModel(removals: removals)
        ctx.model.start()

        #expect(await dpUntil { ctx.endpoints.count == 2 })
        let hubClient = try #require(ctx.endpoints.clients(forSecret: Data(repeating: 0x11, count: 32)).first)
        let removalClient1 = try #require(ctx.endpoints.client(0) === hubClient ? ctx.endpoints.client(1) : ctx.endpoints.client(0))
        var removalDials1 = removalClient1.dials.makeAsyncIterator()
        try #require(await removalDials1.next()).fail(.unreachable("vm offline"))

        var hubDials = hubClient.dials.makeAsyncIterator()
        let hubSession = FakeSession()
        let calls = ctx.calls
        hubSession.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
            return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
        }
        try #require(await hubDials.next()).give(
            .welcomed(
                session: hubSession,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.model.store.host("hVM")?.syncGeneration == 1 })
        #expect(ctx.model.directPairingHostId == nil)
        #expect(ctx.calls.calls(named: "direct_pair").isEmpty)
        #expect(!ctx.model.isDirectlyPaired("hVM"))

        // (b) Once the peer answers (or refuses with 4001) on foreground retry, the mark is dropped and
        // directPairOptOut is persisted so subsequent live resyncs never auto-re-pair it.
        let genBefore = try #require(ctx.model.store.host("hVM")?.syncGeneration)
        ctx.model.foregrounded()
        #expect(await dpUntil { ctx.endpoints.count == 3 })
        let removalClient2 = try #require(ctx.endpoints.client(2))
        var removalDials2 = removalClient2.dials.makeAsyncIterator()
        try #require(await removalDials2.next()).fail(.closed(code: Direct.closeNotPaired, reason: Direct.Reason.revoked))
        #expect(await dpUntil {
            ((try? removals.load())?.isEmpty == true)
                && (ctx.defaults.stringArray(forKey: "directPairOptOut") ?? []).contains("hVM")
        })
        ctx.model.store.resync()
        #expect(await dpUntil { (ctx.model.store.host("hVM")?.syncGeneration ?? 0) > genBefore })
        _ = try await ctx.model.multiRelay.call(host: "hVM", "ping")
        #expect(ctx.model.directPairingHostId == nil)
        #expect(ctx.calls.calls(named: "direct_pair").isEmpty)
        #expect(!ctx.model.isDirectlyPaired("hVM"))
    }

    @Test func autoDirectPairFailuresStayQuietKeepProxyAndDoNotRetryOnResyncOrForeground() async throws {
        for mode in ["rpc_error", "rpc_timeout", "iroh_unreachable"] {
            let ctx = try makeAutoModel()
            let model = ctx.model
            model.start()
            #expect(await dpUntil { ctx.endpoints.count == 1 })
            var hubDials = try #require(ctx.endpoints.client(0)).dials.makeAsyncIterator()
            let hubSession = FakeSession()
            let calls = ctx.calls
            hubSession.responder = { frame in
                guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
                calls.record(frame)
                switch frame["call"]?.stringValue {
                case "snapshot":
                    let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
                case "direct_pair":
                    switch mode {
                    case "rpc_error":
                        return ["type": "error", "host": host, "id": id, "error": "Phones are turned off"]
                    case "rpc_timeout":
                        return nil
                    default:
                        return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
                    }
                default:
                    return ["type": "result", "host": host, "id": id, "result": ["via": "hub"]]
                }
            }
            try #require(await hubDials.next()).give(
                .welcomed(
                    session: hubSession,
                    welcome: IrohWelcome(
                        device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                        relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
            hubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

            #expect(await dpUntil { ctx.calls.calls(named: "direct_pair").count == 1 })
            if mode == "rpc_timeout" {
                #expect(await dpUntil { ctx.clock.sleeping == 1 })
                ctx.clock.step()
            } else if mode == "iroh_unreachable" {
                #expect(await dpUntil { ctx.endpoints.count == 2 })
                var vmDials = try #require(ctx.endpoints.client(1)).dials.makeAsyncIterator()
                try #require(await vmDials.next()).fail(.unreachable("no route"))
            }
            #expect(await dpUntil { model.directPairingHostId == nil })

            #expect(!model.isDirectlyPaired("hVM"))
            #expect(model.directPairErrors.isEmpty)
            #expect(model.store.error == nil)
            #expect(model.notice == nil)
            #expect(model.pairingState == .idle)
            let proxyReply = try await model.multiRelay.call(host: "hVM", "ping")
            #expect(proxyReply["via"]?.stringValue == "hub")

            // Resync and foregrounded() must NOT retry the failed host in this session.
            let genBefore = try #require(model.store.host("hVM")?.syncGeneration)
            model.foregrounded()
            #expect(await dpUntil { (model.store.host("hVM")?.syncGeneration ?? 0) > genBefore })
            _ = try await model.multiRelay.call(host: "hVM", "ping")
            #expect(model.directPairingHostId == nil)
            #expect(ctx.calls.calls(named: "direct_pair").count == 1)
        }
    }

    @Test func autoDirectPairBackgroundCancelsCleanlyAllowsPauseAndForegroundCompletes() async throws {
        let ctx = try makeAutoModel(backgroundPauseDelay: .zero)
        let model = ctx.model
        model.start()
        let hubSecret = Data(repeating: 0x11, count: 32)

        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 1 })
        let firstHubClient = try #require(ctx.endpoints.clients(forSecret: hubSecret).first)
        var hubDials1 = firstHubClient.dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        let calls = ctx.calls
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.endpoints.count == 2 && model.directPairingHostId == "hVM" && model.directPairIsAutomatic })
        let firstVmClient = try #require(ctx.endpoints.client(1))
        var vmDials1 = firstVmClient.dials.makeAsyncIterator()
        let interruptedDial = try #require(await vmDials1.next())

        // Backgrounding cancels auto cleanly without errors and MUST NOT block multiRelay.pause().
        model.backgrounded()
        #expect(model.directPairingHostId == nil)
        #expect(!model.directPairIsAutomatic)
        #expect(await dpUntil { interruptedDial.isCancelled && firstVmClient.isClosed && firstHubClient.isClosed })
        #expect(model.directPairErrors.isEmpty)
        #expect(model.notice == nil)
        #expect(model.store.error == nil)
        #expect(!model.isDirectlyPaired("hVM"))

        // Foreground resumes hub and completes the auto-upgrade cleanly.
        model.foregrounded()
        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 2 })
        let resumedHubClient = ctx.endpoints.clients(forSecret: hubSecret)[1]
        var hubDials2 = resumedHubClient.dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        hubSession2.responder = hubSession1.responder
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.endpoints.count == 4 })
        var vmDials2 = try #require(ctx.endpoints.client(3)).dials.makeAsyncIterator()
        try #require(await vmDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.directPairErrors.isEmpty)
    }

    @Test func autoDirectPairManualPriorityPromotesSameHostSupersedesOtherAndQrQuietly() async throws {
        let epA = "c13ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a773"
        let epB = "d24ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a774"
        let epQr = "e35ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a775"
        let daemonA = IrohDaemonAddress(endpointId: epA, relays: [], lookup: .none, addrs: ["192.0.2.30:7842"])
        let daemonB = IrohDaemonAddress(endpointId: epB, relays: [], lookup: .none, addrs: ["192.0.2.31:7842"])
        let daemonQr = IrohDaemonAddress(endpointId: epQr, relays: [], lookup: .none, addrs: ["192.0.2.32:7842"])
        let linkA = "river-pilot://pair?v=2&node=\(epA)&code=\(dpVmCode)&host=hVMA&name=VM%20A"
        let linkB = "river-pilot://pair?v=2&node=\(epB)&code=\(dpVmCode)&host=hVMB&name=VM%20B"
        let linkQr = "river-pilot://pair?v=2&node=\(epQr)&code=\(dpVmCode)&host=hQR&name=QR%20Mac"
        let links: [String: AnyPairingLink] = [
            linkA: .v2(IrohPairingLink(daemon: daemonA, code: dpVmCode, host: "hVMA", name: "VM A")),
            linkB: .v2(IrohPairingLink(daemon: daemonB, code: dpVmCode, host: "hVMB", name: "VM B")),
            linkQr: .v2(IrohPairingLink(daemon: daemonQr, code: dpVmCode, host: "hQR", name: "QR Mac")),
        ]

        // (a) Manual "Connect directly" on SAME host promotes in-flight auto without re-sending RPC.
        let ctx1 = try makeAutoModel(extraLinks: links)
        ctx1.model.start()
        #expect(await dpUntil { ctx1.endpoints.count == 1 })
        var hubDials1 = try #require(ctx1.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        let heldRpcA1 = Shared<JSONValue?>(nil)
        let calls1 = ctx1.calls
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls1.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVMA" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                heldRpcA1.value = id
                return nil
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVMA", name: "VM A")])))

        #expect(await dpUntil { heldRpcA1.value != nil && ctx1.model.directPairingHostId == "hVMA" && ctx1.model.directPairIsAutomatic })
        // SettingsView & PairingView lay out cleanly and stay unblocked while auto is in flight.
        let settingsHost = UIHostingController(rootView: SettingsView(model: ctx1.model))
        settingsHost.view.frame = CGRect(x: 0, y: 0, width: 393, height: 640)
        settingsHost.view.layoutIfNeeded()
        let pairingHost = UIHostingController(rootView: PairingView(model: ctx1.model, adding: true))
        pairingHost.view.frame = CGRect(x: 0, y: 0, width: 393, height: 640)
        pairingHost.view.layoutIfNeeded()

        // Tap manual "Connect directly" on same host -> promotes in-flight auto without a second RPC.
        ctx1.model.connectDirectly(hostId: "hVMA")
        #expect(ctx1.model.directPairingHostId == "hVMA" && !ctx1.model.directPairIsAutomatic)
        #expect(ctx1.calls.calls(named: "direct_pair").count == 1)
        hubSession1.deliver(.frame(dpJSONString([
            "type": "result", "host": "hVMA", "id": try #require(heldRpcA1.value),
            "result": ["link": .string(linkA), "host": "hVMA", "name": "VM A"],
        ])))
        #expect(await dpUntil { ctx1.endpoints.count == 2 })
        var aDials1 = try #require(ctx1.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await aDials1.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-a", hostId: "hVMA", hostName: "VM A",
                    relays: [], lookup: .none, addrs: daemonA.addrs, wss: nil)))
        #expect(await dpUntil { ctx1.model.isDirectlyPaired("hVMA") && ctx1.model.directPairingHostId == nil })
        #expect(ctx1.calls.calls(named: "direct_pair").count == 1)

        // (b) Manual "Connect directly" on DIFFERENT host and (c) manual QR supersede auto quietly and resume auto afterward.
        let ctx2 = try makeAutoModel(extraLinks: links)
        ctx2.model.start()
        #expect(await dpUntil { ctx2.endpoints.count == 1 })
        var hubDials2 = try #require(ctx2.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        let pendingSnaps = Shared<[(host: String, id: JSONValue)]>([])
        let rpcCountA = Shared<Int>(0)
        let calls2 = ctx2.calls
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls2.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let h = host.stringValue ?? ""
                if h == "hVMA" || h == "hVMB" {
                    pendingSnaps.value.append((h, id))
                    return nil
                }
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            case "direct_pair":
                if host.stringValue == "hVMA" {
                    let next = rpcCountA.value + 1
                    rpcCountA.value = next
                    if next <= 2 { return nil }
                    return ["type": "result", "host": host, "id": id, "result": ["link": .string(linkA), "host": "hVMA", "name": "VM A"]]
                }
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(linkB), "host": "hVMB", "name": "VM B"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVMA", name: "VM A"), (id: "hVMB", name: "VM B")])))
        #expect(await dpUntil { ctx2.model.store.host("hHub")?.syncGeneration == 1 && pendingSnaps.value.count == 2 })

        // Deliver hVMA first so auto-pair starts on hVMA, then deliver hVMB while hVMA is in flight.
        let snapA = try #require(pendingSnaps.value.first { $0.host == "hVMA" })
        let snapB = try #require(pendingSnaps.value.first { $0.host == "hVMB" })
        hubSession2.deliver(.frame(dpJSONString([
            "type": "result", "host": "hVMA", "id": snapA.id,
            "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
        ])))
        #expect(await dpUntil { rpcCountA.value == 1 && ctx2.model.directPairingHostId == "hVMA" && ctx2.model.directPairIsAutomatic })
        hubSession2.deliver(.frame(dpJSONString([
            "type": "result", "host": "hVMB", "id": snapB.id,
            "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
        ])))
        #expect(await dpUntil { ctx2.model.store.hasCurrentSnapshot("hVMB") })

        // Supersede auto hVMA with manual connectDirectly(hVMB).
        ctx2.model.connectDirectly(hostId: "hVMB")
        #expect(ctx2.model.directPairingHostId == "hVMB" && !ctx2.model.directPairIsAutomatic)
        #expect(ctx2.model.directPairErrors["hVMA"] == nil)
        #expect(await dpUntil { ctx2.endpoints.count == 2 })
        var bDials2 = try #require(ctx2.endpoints.client(1)).dials.makeAsyncIterator()
        try #require(await bDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-b", hostId: "hVMB", hostName: "VM B",
                    relays: [], lookup: .none, addrs: daemonB.addrs, wss: nil)))
        #expect(await dpUntil { ctx2.model.isDirectlyPaired("hVMB") })
        // After manual hVMB finishes, auto resumes hVMA (held open on call #2).
        #expect(await dpUntil { rpcCountA.value == 2 && ctx2.model.directPairingHostId == "hVMA" && ctx2.model.directPairIsAutomatic })

        // Supersede auto hVMA with manual QR pairing -> ZERO error text (must NOT write "Direct connection cancelled.")!
        ctx2.model.pair(link: linkQr)
        #expect(ctx2.model.directPairingHostId == nil)
        #expect(ctx2.model.directPairErrors["hVMA"] == nil)
        #expect(ctx2.model.pairingState.isPairing)
        #expect(await dpUntil { ctx2.endpoints.count == 3 })
        var qrDials = try #require(ctx2.endpoints.client(2)).dials.makeAsyncIterator()
        try #require(await qrDials.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-qr", hostId: "hQR", hostName: "QR Mac",
                    relays: [], lookup: .none, addrs: daemonQr.addrs, wss: nil)))
        #expect(await dpUntil { ctx2.model.isDirectlyPaired("hQR") })

        // After manual QR finishes, auto resumes hVMA (call #3 replies immediately) and pairs hVMA!
        #expect(await dpUntil { ctx2.endpoints.count == 4 })
        var aDials2 = try #require(ctx2.endpoints.client(3)).dials.makeAsyncIterator()
        try #require(await aDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-a", hostId: "hVMA", hostName: "VM A",
                    relays: [], lookup: .none, addrs: daemonA.addrs, wss: nil)))
        #expect(await dpUntil { ctx2.model.isDirectlyPaired("hVMA") && ctx2.model.directPairingHostId == nil })
        #expect(ctx2.model.directPairErrors.isEmpty)
        #expect(ctx2.model.store.error == nil)
        #expect(ctx2.model.notice == nil)

        // (d) Manual failure on an unattempted host must not trigger an immediate silent auto-retry.
        let ctx3 = try makeAutoModel(extraLinks: links)
        ctx3.model.start()
        #expect(await dpUntil { ctx3.endpoints.count == 1 })
        var hubDials3 = try #require(ctx3.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSession3 = FakeSession()
        let heldSnapA = Shared<JSONValue?>(nil)
        let startedZ = Shared<Bool>(false)
        let calls3 = ctx3.calls
        hubSession3.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls3.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                if host.stringValue == "hVMA" {
                    heldSnapA.value = id
                    return nil
                }
                let caps: JSONValue = host.stringValue == "hVMZ" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                if host.stringValue == "hVMZ" {
                    startedZ.value = true
                    return nil
                }
                return ["type": "error", "host": host, "id": id, "error": "VM A manual error"]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials3.next()).give(
            .welcomed(
                session: hubSession3,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession3.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVMA", name: "VM A"), (id: "hVMZ", name: "VM Z")])))
        #expect(await dpUntil { startedZ.value && heldSnapA.value != nil && ctx3.model.directPairingHostId == "hVMZ" && ctx3.model.directPairIsAutomatic })
        hubSession3.deliver(.frame(dpJSONString([
            "type": "result", "host": "hVMA", "id": try #require(heldSnapA.value),
            "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": Self.dpAutoCaps],
        ])))
        #expect(await dpUntil { ctx3.model.store.host("hVMA")?.syncGeneration == 1 })
        // Manual tap on hVMA (which sorts before hVMZ) fails: hVMA keeps its error and is NOT silently
        // auto-retried; auto resumes hVMZ instead.
        ctx3.model.connectDirectly(hostId: "hVMA")
        #expect(await dpUntil {
            ctx3.model.directPairErrors["hVMA"] == "VM A manual error"
                && ctx3.model.directPairingHostId == "hVMZ"
                && ctx3.model.directPairIsAutomatic
        })
        #expect(ctx3.calls.calls(named: "direct_pair").filter { $0["host"]?.stringValue == "hVMA" }.count == 1)
    }

    @Test func autoDirectPairCancelsWhenIssuingHubForgottenOrRevokedAndRejectsDelayedWelcome() async throws {
        // Include a second unrelated direct pairing (hOtherMac) so `pairings` stays non-empty after
        // removing hHub, proving `hostId == directPairHubId` cancels the VM dial independently of
        // `pairings.isEmpty`.
        let otherEp = "f46ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a776"
        let otherDaemon = IrohDaemonAddress(endpointId: otherEp, relays: [], lookup: .none, addrs: ["192.0.2.33:7842"])
        let otherSecret = Data(repeating: 0x22, count: 32)
        let hubSecret = Data(repeating: 0x11, count: 32)

        for revokeHub in [false, true] {
            let endpoints = DPEndpoints()
            let hubPairing = DirectPairing(iroh: dpHubDaemon, wss: nil, hostId: "hHub", hostName: "Desktop Hub", device: "dev-hub")
            let otherPairing = DirectPairing(iroh: otherDaemon, wss: nil, hostId: "hOtherMac", hostName: "Other Mac", device: "dev-other")
            let pairings = InMemoryDirectPairingStore([hubPairing, otherPairing])
            let transportKeys = InMemoryTransportKeyStore()
            try transportKeys.save(hubSecret, endpointId: dpHubEp)
            try transportKeys.save(otherSecret, endpointId: otherEp)
            let calls = DPCallRecorder()
            let ud = UserDefaults(suiteName: "ai.river.pilot.auto-dp-hub-rm.\(UUID().uuidString)")!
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
                defaults: ud)
            model.start()

            #expect(await dpUntil {
                endpoints.clients(forSecret: hubSecret).count == 1
                    && endpoints.clients(forSecret: otherSecret).count == 1
            })
            let hubClient = try #require(endpoints.clients(forSecret: hubSecret).first)
            let otherClient = try #require(endpoints.clients(forSecret: otherSecret).first)
            var otherDials = otherClient.dials.makeAsyncIterator()
            let otherSession = FakeSession()
            otherSession.responder = { frame in
                guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            }
            try #require(await otherDials.next()).give(
                .welcomed(
                    session: otherSession,
                    welcome: IrohWelcome(
                        device: "dev-other", hostId: "hOtherMac", hostName: "Other Mac",
                        relays: [], lookup: .none, addrs: otherDaemon.addrs, wss: nil)))
            otherSession.deliver(.frame(dpHostsJSON([(id: "hOtherMac", name: "Other Mac")])))

            var hubDials = hubClient.dials.makeAsyncIterator()
            let hubSession = FakeSession()
            hubSession.responder = { frame in
                guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
                calls.record(frame)
                switch frame["call"]?.stringValue {
                case "snapshot":
                    let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                    return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
                case "direct_pair":
                    return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
                default:
                    return ["type": "result", "host": host, "id": id, "result": ["ok": true]]
                }
            }
            try #require(await hubDials.next()).give(
                .welcomed(
                    session: hubSession,
                    welcome: IrohWelcome(
                        device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                        relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
            hubSession.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

            #expect(await dpUntil { endpoints.count == 3 && model.directPairingHostId == "hVM" && model.directPairIsAutomatic })
            let vmClient = try #require(endpoints.client(2))
            var vmDials = vmClient.dials.makeAsyncIterator()
            let pairDial = try #require(await vmDials.next())

            if revokeHub {
                hubSession.end(.closed(code: Direct.closeNotPaired, reason: Direct.Reason.revoked))
                #expect(await dpUntil { model.pairings.map(\.hostId) == ["hOtherMac"] && model.directPairingHostId == nil })
            } else {
                await model.forget(hostId: "hHub")
                #expect(model.pairings.map(\.hostId) == ["hOtherMac"])
                #expect(model.directPairingHostId == nil)
            }

            // Deliver a delayed welcome on the VM dial after the issuing hub was removed: must be ignored.
            let delayedSession = FakeSession()
            pairDial.give(
                .welcomed(
                    session: delayedSession,
                    welcome: IrohWelcome(
                        device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                        relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
            #expect(await dpUntil { pairDial.isCancelled && vmClient.isClosed })
            #expect(model.pairings.map(\.hostId) == ["hOtherMac"])
            #expect(try pairings.loadAll().map(\.hostId) == ["hOtherMac"])
            #expect(!model.isDirectlyPaired("hVM"))
            #expect(model.directPairingHostId == nil)
        }
    }

    @Test func autoDirectPairRetriesWithFreshOfferAfterCancelAndHandlesOlderDaemonRefusalQuietly() async throws {
        // (a) Updated daemon: after backgrounded() cancels an auto dial whose key the daemon
        // already persisted, foregrounded() requests a fresh direct_pair offer and completes
        // direct pairing idempotently.
        let freshCode = Data(repeating: 0x77, count: 32).base64URL
        let freshLink = "river-pilot://pair?v=2&node=\(dpVmEp)&code=\(freshCode)&host=hVM&name=Build%20VM"
        let ctx = try makeAutoModel(
            backgroundPauseDelay: .zero,
            extraLinks: [
                freshLink: .v2(IrohPairingLink(daemon: dpVmDaemon, code: freshCode, host: "hVM", name: "Build VM")),
            ])
        let model = ctx.model
        model.start()
        let hubSecret = Data(repeating: 0x11, count: 32)
        let daemonCommitted = Shared<Bool>(false)
        let offerCount = Shared<Int>(0)

        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 1 })
        let firstHubClient = try #require(ctx.endpoints.clients(forSecret: hubSecret).first)
        var hubDials1 = firstHubClient.dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        let calls = ctx.calls
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                offerCount.value += 1
                let link = offerCount.value == 1 ? dpVmLink : freshLink
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(link), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": ["via": "hub"]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.endpoints.count == 2 && model.directPairingHostId == "hVM" && model.directPairIsAutomatic })
        let firstVmClient = try #require(ctx.endpoints.client(1))
        var vmDials1 = firstVmClient.dials.makeAsyncIterator()
        let interruptedDial = try #require(await vmDials1.next())
        #expect(interruptedDial.claim?.code == dpVmCode)
        daemonCommitted.value = true
        model.backgrounded()
        #expect(await dpUntil { interruptedDial.isCancelled && firstVmClient.isClosed && firstHubClient.isClosed })
        #expect(!model.isDirectlyPaired("hVM"))
        #expect(model.directPairingHostId == nil)

        model.foregrounded()
        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 2 })
        let resumedHubClient = ctx.endpoints.clients(forSecret: hubSecret)[1]
        var hubDials2 = resumedHubClient.dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        hubSession2.responder = hubSession1.responder
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.endpoints.count == 4 && offerCount.value == 2 })
        let resumedVmClient = try #require(ctx.endpoints.client(3))
        var vmDials2 = resumedVmClient.dials.makeAsyncIterator()
        let freshDial = try #require(await vmDials2.next())
        #expect(freshDial.claim?.code == freshCode)
        #expect(daemonCommitted.value)
        freshDial.give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(model.directPairErrors.isEmpty)
        #expect(model.store.error == nil)
        #expect(model.notice == nil)

        // (b) Older daemon: if direct_pair rejects a second offer for an already-paired device key,
        // stay quietly on the desktop proxy (no error, no notice, no retry loop on resync/foreground).
        let ctx2 = try makeAutoModel()
        ctx2.model.start()
        #expect(await dpUntil { ctx2.endpoints.count == 1 })
        var hubDialsB = try #require(ctx2.endpoints.client(0)).dials.makeAsyncIterator()
        let hubSessionB = FakeSession()
        let olderCommitted = Shared<Bool>(false)
        let olderOffers = Shared<Int>(0)
        let callsB = ctx2.calls
        hubSessionB.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            callsB.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                olderOffers.value += 1
                if olderCommitted.value {
                    return ["type": "error", "host": host, "id": id, "error": "This phone is already paired directly with Build VM"]
                }
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": ["via": "hub"]]
            }
        }
        try #require(await hubDialsB.next()).give(
            .welcomed(
                session: hubSessionB,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSessionB.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx2.endpoints.count == 2 && ctx2.model.directPairingHostId == "hVM" })
        var vmDialsB1 = try #require(ctx2.endpoints.client(1)).dials.makeAsyncIterator()
        let firstDialB = try #require(await vmDialsB1.next())
        olderCommitted.value = true
        ctx2.model.backgrounded()
        #expect(await dpUntil { firstDialB.isCancelled && ctx2.model.directPairingHostId == nil })

        ctx2.model.foregrounded()
        #expect(await dpUntil { olderOffers.value == 2 && ctx2.model.directPairingHostId == nil })
        #expect(!ctx2.model.isDirectlyPaired("hVM"))
        #expect(ctx2.model.directPairErrors.isEmpty)
        #expect(ctx2.model.store.error == nil)
        #expect(ctx2.model.notice == nil)
        #expect(ctx2.model.pairingState == .idle)
        let proxyReply = try await ctx2.model.multiRelay.call(host: "hVM", "ping")
        #expect(proxyReply["via"]?.stringValue == "hub")

        let genBefore = try #require(ctx2.model.store.host("hVM")?.syncGeneration)
        ctx2.model.foregrounded()
        #expect(await dpUntil { (ctx2.model.store.host("hVM")?.syncGeneration ?? 0) > genBefore })
        _ = try await ctx2.model.multiRelay.call(host: "hVM", "ping")
        #expect(ctx2.model.directPairingHostId == nil)
        #expect(olderOffers.value == 2)
    }

    @Test func autoDirectPairWaitsForCurrentSnapshotOnReconnectAfterRollback() async throws {
        let ctx = try makeAutoModel(backgroundPauseDelay: .zero)
        let model = ctx.model
        model.start()
        let hubSecret = Data(repeating: 0x11, count: 32)
        let calls = ctx.calls

        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 1 })
        let firstHubClient = try #require(ctx.endpoints.clients(forSecret: hubSecret).first)
        var hubDials1 = firstHubClient.dials.makeAsyncIterator()
        let hubSession1 = FakeSession()
        hubSession1.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                let caps: JSONValue = host.stringValue == "hVM" ? Self.dpAutoCaps : [:]
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": caps]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials1.next()).give(
            .welcomed(
                session: hubSession1,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession1.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil { ctx.endpoints.count == 2 && model.directPairingHostId == "hVM" && model.directPairIsAutomatic })
        let firstVmClient = try #require(ctx.endpoints.client(1))
        var vmDials1 = firstVmClient.dials.makeAsyncIterator()
        let interruptedDial = try #require(await vmDials1.next())

        // Background cancels the auto dial and pauses the hub; hVM retains stale syncGeneration == 1
        // and stale directPairRecoverable == true from the closed connection.
        model.backgrounded()
        #expect(await dpUntil { interruptedDial.isCancelled && firstVmClient.isClosed && firstHubClient.isClosed })
        #expect(model.directPairingHostId == nil)

        // Foreground reconnects hub: hHub syncs immediately (firing onHostSynced -> scheduleAutoDirectPair)
        // while hVM's fresh snapshot (rolled back without directPairRecoverable) is still delayed.
        // Auto-pairing MUST NOT fire on the stale pre-disconnect snapshot.
        let delayedVmSnapId = Shared<JSONValue?>(nil)
        model.foregrounded()
        #expect(await dpUntil { ctx.endpoints.clients(forSecret: hubSecret).count == 2 })
        let resumedHubClient = ctx.endpoints.clients(forSecret: hubSecret)[1]
        var hubDials2 = resumedHubClient.dials.makeAsyncIterator()
        let hubSession2 = FakeSession()
        hubSession2.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            calls.record(frame)
            switch frame["call"]?.stringValue {
            case "snapshot":
                if host.stringValue == "hVM" {
                    delayedVmSnapId.value = id
                    return nil
                }
                return ["type": "result", "host": host, "id": id, "result": ["threads": [], "items": [], "queued": [], "alerts": [:]]]
            case "direct_pair":
                return ["type": "result", "host": host, "id": id, "result": ["link": .string(dpVmLink), "host": "hVM", "name": "Build VM"]]
            default:
                return ["type": "result", "host": host, "id": id, "result": [:]]
            }
        }
        try #require(await hubDials2.next()).give(
            .welcomed(
                session: hubSession2,
                welcome: IrohWelcome(
                    device: "dev-hub", hostId: "hHub", hostName: "Desktop Hub",
                    relays: [], lookup: .none, addrs: dpHubDaemon.addrs, wss: nil)))
        hubSession2.deliver(.frame(dpHostsJSON([(id: "hHub", name: "Desktop Hub"), (id: "hVM", name: "Build VM")])))

        #expect(await dpUntil {
            model.store.host("hHub")?.syncGeneration == 2
                && delayedVmSnapId.value != nil
                && model.store.host("hVM")?.online == true
                && model.store.host("hVM")?.syncGeneration == 1
                && !model.store.hasCurrentSnapshot("hVM")
                && model.store.host("hVM")?.snapshot?.capabilities?.directPairRecoverable == true
        })
        #expect(model.directPairingHostId == nil)
        #expect(ctx.calls.calls(named: "direct_pair").count == 1)

        // Deliver the fresh rolled-back snapshot (directPair: true, directPairRecoverable omitted):
        // auto-pairing stays off, while manual "Connect directly" still succeeds.
        hubSession2.deliver(.frame(dpJSONString([
            "type": "result", "host": "hVM", "id": try #require(delayedVmSnapId.value),
            "result": ["threads": [], "items": [], "queued": [], "alerts": [:], "capabilities": ["directPair": true]],
        ])))
        #expect(await dpUntil { model.store.host("hVM")?.syncGeneration == 2 && model.store.hasCurrentSnapshot("hVM") })
        #expect(model.directPairingHostId == nil)
        #expect(ctx.calls.calls(named: "direct_pair").count == 1)
        #expect(model.canDirectPair(try #require(model.store.host("hVM"))))

        model.connectDirectly(hostId: "hVM")
        #expect(await dpUntil { ctx.endpoints.count == 4 })
        var vmDials2 = try #require(ctx.endpoints.client(3)).dials.makeAsyncIterator()
        try #require(await vmDials2.next()).give(
            .welcomed(
                session: FakeSession(),
                welcome: IrohWelcome(
                    device: "dev-vm", hostId: "hVM", hostName: "Build VM",
                    relays: [], lookup: .none, addrs: dpVmDaemon.addrs, wss: nil)))
        #expect(await dpUntil { model.isDirectlyPaired("hVM") && model.directPairingHostId == nil })
        #expect(ctx.calls.calls(named: "direct_pair").count == 2)
    }
}
