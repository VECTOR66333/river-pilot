import Foundation
import Testing

@testable import RiverPilotKit

/// A computer listed as away stays offline, and shows the copy the computer
/// that lists it keeps.
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct HubCopyTests {
    nonisolated static let mini = "7b2c9e40-5a3d-4c8e-b1f2-0d9e8c7b6a5f"

    /// The hosts frame of a computer that lists the mini beside itself.
    static func hosts(miniOnline: Bool?) -> JSONValue {
        var mini: [String: JSONValue] = ["id": .string(Self.mini), "name": "Mac mini", "protocol": 1, "version": "0.42.0"]
        if let miniOnline {
            mini["online"] = .bool(miniOnline)
            mini["synced"] = .bool(miniOnline)
            mini["directPair"] = false
        }
        return [
            "type": "hosts",
            "hosts": [
                ["id": .string(Fixtures.mac), "name": "Ada's MacBook Pro", "protocol": 1, "version": "0.42.0", "online": true, "synced": true, "directPair": false],
                .object(mini),
            ],
        ]
    }

    /// Answers as a computer does for itself and for one it lists. While the
    /// mini is away it serves its own copy of the mini's threads and pages,
    /// marked, and refuses the rest; `keepsCopies` false is an older
    /// computer, which refuses everything for one that is away.
    final class Hub: @unchecked Sendable {
        private let lock = NSLock()
        private var away = true
        private var seen: [JSONValue] = []
        let keepsCopies: Bool

        init(keepsCopies: Bool = true) { self.keepsCopies = keepsCopies }

        var calls: [JSONValue] { lock.withLock { seen } }
        func calls(_ name: String, host: String = HubCopyTests.mini) -> Int {
            calls.filter { $0["call"]?.stringValue == name && $0["host"]?.stringValue == host }.count
        }
        func miniReturns() { lock.withLock { away = false } }

        func answer(_ frame: JSONValue) -> JSONValue? {
            guard frame["type"]?.stringValue == "call", let id = frame["id"], let call = frame["call"]?.stringValue,
                let host = frame["host"]?.stringValue
            else { return nil }
            let isAway = lock.withLock {
                seen.append(frame)
                return away
            }
            defer { Changes.shared.record() }
            guard host == HubCopyTests.mini, isAway else { return FakeHost.responder(host: host)(frame) }
            let refusal: JSONValue = [
                "type": "error", "host": .string(host), "id": id, "error": .string("Linked host Mac mini (\(host)) is offline (not connected)"),
            ]
            guard keepsCopies else { return refusal }
            switch call {
            case "snapshot":
                guard case .object(var snapshot) = try! Fixtures.json("result_snapshot.json")["result"]! else { return refusal }
                snapshot["capabilities"] = ["dashboard": true, "sync": true, "turns": false, "items": true, "needs": true, "documents": true]
                return ["type": "result", "host": .string(host), "id": id, "result": .object(snapshot)]
            case "transcript_page":
                guard case .object(var page) = try! Fixtures.json("result_transcript_page.json")["result"]! else { return refusal }
                page["stale"] = ["host": "Mac mini", "state": "offline"]
                return ["type": "result", "host": .string(host), "id": id, "result": .object(page)]
            default: return refusal
            }
        }
    }

    private func store(_ hub: Hub) async throws -> (ThreadStore, ScriptedSocket) {
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.responder = { hub.answer($0) }
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        store.start()
        try #require(await eventually { store.connection == .open })
        return (store, socket)
    }

    @Test func anAwayComputerStaysOfflineAndShowsTheCopyKeptOfIt() async throws {
        let hub = Hub()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.snapshot != nil })
        let mini = try #require(store.host(Self.mini))
        #expect(mini.online == false)
        #expect(mini.hubCopy)
        #expect(mini.snapshot?.threads.count == 4)
        #expect(mini.snapshot?.capabilities?.turns == false)
        #expect(!store.isSynced(host: Self.mini))
        #expect(!store.isSyncing(host: Self.mini))
        #expect(!store.hasCurrentSnapshot(Self.mini))
        #expect(mini.error == nil)
        #expect(store.error == nil)
        let asked = try #require(hub.calls.first { $0["host"]?.stringValue == Self.mini })
        #expect(asked["call"]?.stringValue == "snapshot")
        #expect(asked["args"] == ["retired": false])
        // The computer that answers is synced as ever.
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })
        #expect(store.host(Fixtures.mac)?.online == true)
        #expect(store.host(Fixtures.mac)?.hubCopy == false)
        // A second listing of it as away asks nothing more.
        socket.deliver(Self.hosts(miniOnline: false))
        _ = try await store.call(host: Fixtures.mac, "act")
        #expect(hub.calls("snapshot") == 1)
    }

    /// A computer names the ones that are away only on a connection that
    /// asked: its first list holds those connected, and the list it sends
    /// for the call brings the away one, whose copy is then read.
    @Test func theAwayComputerComesWithTheListAskedForAndItsCopyIsRead() async throws {
        let hub = Hub()
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.welcomedBy = Fixtures.mac
        socket.responder = { frame in
            guard frame["call"]?.stringValue == "away_hosts", let id = frame["id"] else { return hub.answer(frame) }
            return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": [:]]
        }
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        defer { store.stop() }
        store.start()
        try #require(await eventually { store.connection == .open })
        let connected: JSONValue = [
            "type": "hosts",
            "hosts": [["id": .string(Fixtures.mac), "name": "Ada's MacBook Pro", "protocol": 1, "version": "0.42.0", "online": true, "synced": true, "directPair": false]],
        ]
        socket.deliver(connected)
        try #require(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })
        #expect(store.host(Self.mini) == nil)
        #expect(hub.calls("snapshot") == 0)

        try #require(await eventually { socket.sentFrames.contains { $0["call"]?.stringValue == "away_hosts" && $0["host"]?.stringValue == Fixtures.mac } })
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.hubCopy == true })
        #expect(store.host(Self.mini)?.online == false)
        #expect(hub.calls("snapshot") == 1)
    }

    @Test func aThreadOfAnAwayComputerIsReadFromTheCopy() async throws {
        let hub = Hub()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.hubCopy == true })
        let key = ThreadKey(host: Self.mini, thread: Fixtures.ship)
        store.ensureTranscript(key)
        try #require(await eventually { store.transcript(key).loaded })
        let transcript = store.transcript(key)
        #expect(transcript.hubCopy)
        #expect(transcript.error == nil)
        #expect(transcript.items.count >= 5)
        #expect(hub.calls("transcript_page") == 1)
        #expect(store.host(Self.mini)?.online == false)
        // Opening it again reads nothing more.
        store.ensureTranscript(key)
        #expect(!store.isTranscriptLoading(key))
    }

    @Test func theComputersOwnSnapshotReplacesTheCopyWhenItReturns() async throws {
        let hub = Hub()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.hubCopy == true })
        let key = ThreadKey(host: Self.mini, thread: Fixtures.ship)
        store.ensureTranscript(key)
        try #require(await eventually { store.transcript(key).loaded })
        #expect(store.transcript(key).hubCopy)

        hub.miniReturns()
        socket.deliver(Self.hosts(miniOnline: true))
        try #require(await eventually { store.host(Self.mini)?.syncGeneration == 2 })
        let mini = try #require(store.host(Self.mini))
        #expect(mini.online)
        #expect(!mini.hubCopy)
        #expect(mini.snapshot?.capabilities?.turns == true)
        #expect(store.isSynced(host: Self.mini))
        #expect(hub.calls("snapshot") == 2)
        // The open thread is read again, from the computer itself.
        try #require(await eventually { store.transcript(key).generation == 2 && !store.isTranscriptLoading(key) })
        #expect(!store.transcript(key).hubCopy)
        #expect(store.transcript(key).loaded)
        #expect(hub.calls("transcript_page") == 2)
    }

    @Test func aComputerThatGoesAwayKeepsItsLoadedThreadAndTakesTheCopy() async throws {
        let hub = Hub()
        hub.miniReturns()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: true))
        try #require(await eventually { store.host(Self.mini)?.syncGeneration == 1 })
        let key = ThreadKey(host: Self.mini, thread: Fixtures.ship)
        store.ensureTranscript(key)
        try #require(await eventually { store.transcript(key).loaded })

        let away = Hub()
        socket.responder = { away.answer($0) }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.hubCopy == true })
        #expect(store.host(Self.mini)?.online == false)
        #expect(store.host(Self.mini)?.syncGeneration == 2)
        #expect(!store.isSynced(host: Self.mini))
        // It still takes what it said it takes, so a send can wait for it.
        #expect(store.host(Self.mini)?.snapshot?.capabilities?.commands == true)
        // What the computer itself gave stays; the copy is not read over it.
        #expect(store.transcript(key).loaded)
        #expect(!store.transcript(key).hubCopy)
        #expect(away.calls("transcript_page") == 0)
    }

    @Test func aThreadLoadedBeforeItsComputerWentAwayLoadsEarlierFromTheCopy() async throws {
        // The thread's page in two: what the computer gives first, and what is before it.
        guard case .object(let whole) = try Fixtures.json("result_transcript_page.json")["result"]!, case .array(let items)? = whole["items"] else {
            Issue.record("the fixture is not a page")
            return
        }
        let page: @Sendable (ArraySlice<JSONValue>, JSONValue, Bool) -> JSONValue = { items, before, stale in
            var page = whole
            page["items"] = .array(Array(items))
            page["before"] = before
            if stale { page["stale"] = ["host": "Mac mini", "state": "offline"] }
            return .object(page)
        }
        let split = items.count - 2
        let cursor = try #require(items[split]["seq"])
        func paging(_ hub: Hub, stale: Bool) -> @Sendable (JSONValue) -> JSONValue? {
            { frame in
                let answer = hub.answer(frame)
                guard frame["call"]?.stringValue == "transcript_page", frame["host"]?.stringValue == Self.mini, let id = frame["id"],
                    answer?["type"]?.stringValue == "result"
                else { return answer }
                let earlier = frame["args"]?["before"] == cursor
                let result = earlier ? page(items[..<split], .null, stale) : page(items[split...], cursor, stale)
                return ["type": "result", "host": .string(Self.mini), "id": id, "result": result]
            }
        }
        let hub = Hub()
        hub.miniReturns()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.responder = paging(hub, stale: false)
        socket.deliver(Self.hosts(miniOnline: true))
        try #require(await eventually { store.host(Self.mini)?.syncGeneration == 1 })
        let key = ThreadKey(host: Self.mini, thread: Fixtures.ship)
        store.ensureTranscript(key)
        try #require(await eventually { store.transcript(key).loaded })
        let shown = store.transcript(key).items.count
        #expect(store.transcript(key).before != nil)

        let away = Hub()
        socket.responder = paging(away, stale: true)
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Self.mini)?.hubCopy == true })
        #expect(away.calls("transcript_page") == 0)

        store.loadEarlier(key)
        try #require(await eventually { store.transcript(key).before == nil && !store.transcript(key).loading })
        #expect(away.calls("transcript_page") == 1)
        #expect(away.calls.last { $0["call"]?.stringValue == "transcript_page" }?["args"]?["before"] == cursor)
        #expect(store.transcript(key).items.count == shown + split, "the earlier page joins what the computer gave")
        #expect(store.transcript(key).error == nil)
        // Nothing is left to read, and what shows is not read again.
        store.loadEarlier(key)
        store.ensureTranscript(key)
        #expect(away.calls("transcript_page") == 1)
    }

    @Test func aComputerThatKeepsNoCopyChangesNothing() async throws {
        let hub = Hub(keepsCopies: false)
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })
        try #require(await eventually { hub.calls("snapshot") == 1 })
        // A later call's answer follows the refusal on the wire.
        _ = try await store.call(host: Fixtures.mac, "act")
        for _ in 0..<8 { await Task.yield() }
        #expect(store.hosts.map(\.id) == [Fixtures.mac])
        #expect(store.error == nil)
        #expect(store.host(Fixtures.mac)?.error == nil)
        #expect(!store.isSyncing(host: Self.mini))
        // It is not asked again while it stays listed as away.
        socket.deliver(Self.hosts(miniOnline: false))
        _ = try await store.call(host: Fixtures.mac, "act")
        #expect(hub.calls("snapshot") == 1)
    }

    @Test func aKnownComputerRefusedItsCopyStaysAsItWas() async throws {
        let hub = Hub()
        hub.miniReturns()
        let (store, socket) = try await store(hub)
        defer { store.stop() }
        socket.deliver(Self.hosts(miniOnline: true))
        try #require(await eventually { store.host(Self.mini)?.syncGeneration == 1 })
        let before = try #require(store.host(Self.mini)?.snapshot)

        let old = Hub(keepsCopies: false)
        socket.responder = { old.answer($0) }
        socket.deliver(Self.hosts(miniOnline: false))
        try #require(await eventually { old.calls("snapshot") == 1 })
        _ = try await store.call(host: Fixtures.mac, "act")
        for _ in 0..<8 { await Task.yield() }
        let mini = try #require(store.host(Self.mini))
        #expect(!mini.online)
        #expect(!mini.hubCopy)
        #expect(mini.snapshot == before)
        #expect(mini.syncGeneration == 1)
        #expect(mini.error == nil)
        #expect(store.error == nil)
        // Its thread is not read from a computer that keeps no copy.
        let key = ThreadKey(host: Self.mini, thread: Fixtures.ship)
        store.ensureTranscript(key)
        #expect(!store.isTranscriptLoading(key))
        #expect(old.calls("transcript_page") == 0)
    }
}
