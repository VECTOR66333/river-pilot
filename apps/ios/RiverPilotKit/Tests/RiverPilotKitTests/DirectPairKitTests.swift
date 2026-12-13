import Foundation
import Testing

@testable import RiverPilotKit

private final class DirectPairCallBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [JSONValue] = []
    func append(_ frame: JSONValue) { lock.withLock { frames.append(frame) } }
    var all: [JSONValue] { lock.withLock { frames } }
}

private final class DirectPairTestConnector: RiverPilotConnector, @unchecked Sendable {
    let opener: ScriptedOpener
    let liveness: Liveness

    init(_ opener: ScriptedOpener, liveness: Liveness = .pinged) {
        self.opener = opener
        self.liveness = liveness
    }

    func connect() async throws -> any RiverPilotConnection {
        try await opener.open(URLRequest(url: URL(string: "wss://test.example/client")!))
    }
}

private func directPairHostsFrame(_ hosts: [(id: String, name: String)]) -> JSONValue {
    [
        "type": "hosts",
        "hosts": .array(
            hosts.map { ["id": .string($0.id), "name": .string($0.name), "protocol": 1, "version": "1.0"] }
        ),
    ]
}

@Suite(.timeLimit(.minutes(1)))
struct DirectPairKitTests {
    @Test func capabilitiesDecodeOptionalDirectPair() throws {
        let withTrue = try JSONCoding.decoder.decode(
            Capabilities.self,
            from: Data(#"{"dashboard":true,"directPair":true}"#.utf8))
        #expect(withTrue.directPair == true)
        #expect(withTrue.dashboard == true)

        let withFalse = try JSONCoding.decoder.decode(
            Capabilities.self,
            from: Data(#"{"directPair":false}"#.utf8))
        #expect(withFalse.directPair == false)

        let omitted = try JSONCoding.decoder.decode(
            Capabilities.self,
            from: Data(#"{"commands":true}"#.utf8))
        #expect(omitted.directPair == nil)
        #expect(omitted.directPair != true)
        #expect(omitted.commands == true)

        let roundTripped = try JSONCoding.decoder.decode(
            Capabilities.self,
            from: try JSONCoding.encoder.encode(withTrue))
        #expect(roundTripped == withTrue)
    }

    @Test func anyPairingLinkExposesHostForBothVersions() throws {
        let pin = Data(repeating: 0xAA, count: 32)
        let v1 = AnyPairingLink.v1(
            PairingLink(
                url: URL(string: "wss://192.0.2.10:8722/client")!,
                pin: pin, code: "code-v1", host: "host-v1", name: "Host V1"))
        let v2 = AnyPairingLink.v2(
            IrohPairingLink(
                daemon: IrohDaemonAddress(
                    endpointId: "a71ffe93d0477008ac738d8fdac4772e96a30f34521aa5ad8bcfb200a099a771",
                    relays: [], lookup: .none, addrs: ["192.0.2.20:7842"]),
                code: "code-v2", host: "host-v2", name: "Host V2"))
        #expect(v1.host == "host-v1")
        #expect(v2.host == "host-v2")
    }

    @Test func requestDirectPairRoutesStrictlyThroughOpenProxyingHub() async throws {
        let hubOpener = ScriptedOpener()
        let hubSocket = ScriptedSocket()
        let recordedCalls = DirectPairCallBox()
        hubSocket.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            recordedCalls.append(frame)
            return [
                "type": "result",
                "host": host,
                "id": id,
                "result": [
                    "link": "river-pilot://pair?v=2&node=test&code=secret&host=vm-1&name=Build%20VM",
                    "host": "vm-1",
                    "name": "Build VM",
                    "expiresAt": 1_800_000_000,
                ],
            ]
        }
        hubOpener.enqueue(hubSocket)

        let allocator = SlotTokenAllocator()
        let hubToken = allocator.allocate(hostId: "hub-1", endpointId: "ep-hub")
        let multi = MultiRelay(
            timing: fastTiming,
            allocator: allocator,
            initialSlots: [
                InitialSlotSpec(
                    token: hubToken, hostId: "hub-1", endpointId: "ep-hub",
                    connector: DirectPairTestConnector(hubOpener))
            ])
        await multi.start()
        defer { Task { await multi.close() } }

        let updates = multi.updates
        hubSocket.deliver(directPairHostsFrame([(id: "hub-1", name: "Desktop Hub"), (id: "vm-1", name: "Build VM")]))
        for await update in updates {
            if case .hosts(let list) = update, list.contains(where: { $0.id == "vm-1" }) { break }
        }

        // Calling requestDirectPair on the proxied VM routes strictly through hub-1 with args: {}.
        let reply = try await multi.requestDirectPair(host: "vm-1")
        #expect(reply["host"]?.stringValue == "vm-1")
        let directCalls = recordedCalls.all.filter { $0["call"]?.stringValue == "direct_pair" }
        #expect(directCalls.count == 1)
        #expect(directCalls[0]["host"]?.stringValue == "vm-1")
        #expect(directCalls[0]["args"] == JSONValue.object([:]))

        // Never allows direct_pair on a directly paired host itself.
        await #expect(throws: RelayError.self) {
            _ = try await multi.requestDirectPair(host: "hub-1")
        }

        // Refuses unknown host not proxied by any hub.
        await #expect(throws: RelayError.self) {
            _ = try await multi.requestDirectPair(host: "unknown-vm")
        }

        // Once vm-1 becomes a directly paired slot (even while offline), requestDirectPair refuses it.
        let vmOpener = ScriptedOpener()
        vmOpener.failures = 10
        let vmToken = multi.reserveSlotToken(for: "vm-1", endpointId: "ep-vm")
        let promoted = await multi.promoteSlot(
            token: vmToken, hostId: "vm-1", endpointId: "ep-vm",
            connector: DirectPairTestConnector(vmOpener))
        #expect(promoted)
        await #expect(throws: RelayError.self) {
            _ = try await multi.requestDirectPair(host: "vm-1")
        }
    }

    @Test func requestDirectPairWaitForRouteWaitsAcrossPauseDrainAndCancelsCleanly() async throws {
        final class KitGate: @unchecked Sendable {
            private let lock = NSLock()
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if lock.withLock({ opened }) { return }
                await withCheckedContinuation { cont in
                    let now = lock.withLock {
                        if opened { return true }
                        waiters.append(cont)
                        return false
                    }
                    if now { cont.resume() }
                }
            }
            func open() {
                let due: [CheckedContinuation<Void, Never>] = lock.withLock {
                    opened = true
                    defer { waiters = [] }
                    return waiters
                }
                for w in due { w.resume() }
            }
        }

        let hubOpener = ScriptedOpener()
        let firstSocket = ScriptedSocket()
        let firstCalls = DirectPairCallBox()
        firstSocket.responder = { frame in
            firstCalls.append(frame)
            return nil
        }
        hubOpener.enqueue(firstSocket)

        let allocator = SlotTokenAllocator()
        let hubToken = allocator.allocate(hostId: "hub-1", endpointId: "ep-hub")
        let multi = MultiRelay(
            timing: fastTiming,
            allocator: allocator,
            initialSlots: [
                InitialSlotSpec(
                    token: hubToken, hostId: "hub-1", endpointId: "ep-hub",
                    connector: DirectPairTestConnector(hubOpener))
            ])
        await multi.start()
        defer { Task { await multi.close() } }

        let updates = multi.updates
        var iter = updates.makeAsyncIterator()
        firstSocket.deliver(directPairHostsFrame([(id: "hub-1", name: "Desktop Hub"), (id: "vm-1", name: "Build VM")]))
        while let update = await iter.next() {
            if case .hosts(let list) = update, list.contains(where: { $0.id == "vm-1" }) { break }
        }

        let pauseEntered = KitGate()
        let allowPause = KitGate()
        defer { allowPause.open() }
        await multi.setBeforePauseDrain {
            pauseEntered.open()
            await allowPause.wait()
        }

        let pauseTask = Task { await multi.pause() }
        await pauseEntered.wait()

        // Start waitForRoute direct_pair during drain: must wait past drain and resume.
        let waitingCall = Task { try await multi.requestDirectPair(host: "vm-1", waitForRoute: true) }

        allowPause.open()
        _ = await pauseTask.value
        #expect(firstCalls.all.isEmpty, "must not send direct_pair on draining pre-pause socket")

        let secondSocket = ScriptedSocket()
        let secondCalls = DirectPairCallBox()
        secondSocket.responder = { frame in
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let host = frame["host"] else { return nil }
            secondCalls.append(frame)
            return [
                "type": "result", "host": host, "id": id,
                "result": ["link": "river-pilot://pair?v=2&node=test&code=secret&host=vm-1&name=Build%20VM", "host": "vm-1"],
            ]
        }
        hubOpener.enqueue(secondSocket)
        await multi.resume()
        secondSocket.deliver(directPairHostsFrame([(id: "hub-1", name: "Desktop Hub"), (id: "vm-1", name: "Build VM")]))

        let reply = try await waitingCall.value
        #expect(reply["host"]?.stringValue == "vm-1")
        #expect(secondCalls.all.count == 1)

        // Cancelling a waiting requestDirectPair while paused throws CancellationError cleanly.
        await multi.setBeforePauseDrain(nil)
        _ = await multi.pause()
        let cancelledCall = Task { try await multi.requestDirectPair(host: "vm-1", waitForRoute: true) }
        try? await Task.sleep(for: .milliseconds(20))
        cancelledCall.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledCall.value
        }
    }
}
