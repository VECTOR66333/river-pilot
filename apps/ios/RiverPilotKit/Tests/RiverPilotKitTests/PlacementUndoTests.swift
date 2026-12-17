import Foundation
import Testing

@testable import RiverPilotKit

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct PlacementUndoTests {
    private let a = ThreadKey(host: Fixtures.mac, thread: "a")
    private let b = ThreadKey(host: Fixtures.mac, thread: "b")
    private let socket = ScriptedSocket()
    private var commands: [JSONValue] { socket.sentFrames.filter { $0["call"] == "command" } }

    private func connected(bothReversible: Bool = false, now: @escaping @Sendable () -> Date = { Date() }) async throws -> ThreadStore {
        var snapshot = Snapshot(threads: [
            RiverPilotThread(id: a.thread, title: "First"), RiverPilotThread(id: b.thread, title: "Second"),
            RiverPilotThread(id: "question", title: "Question", status: .waiting),
            RiverPilotThread(id: "approval", title: "Approval", status: .waiting),
            RiverPilotThread(id: "busy", title: "Running", status: .running),
        ], items: [
            Item(id: "q", threadId: "question", kind: .question, text: "", state: .pending),
            Item(id: "p", threadId: "approval", kind: .approval, text: "", state: .pending),
        ])
        snapshot.capabilities = Capabilities(commands: true, placementEdits: true, placementUndo: true)
        let current = try JSONValue(encoding: snapshot)
        if !bothReversible { snapshot.capabilities?.placementUndo = nil }
        let legacy = try JSONValue(encoding: snapshot)
        socket.responder = { frame in
            guard frame["call"] == "snapshot", let id = frame["id"], let host = frame["host"] else { return nil }
            return ["type": "result", "host": host, "id": id, "result": host.stringValue == Fixtures.mac ? current : legacy]
        }
        let opener = ScriptedOpener()
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming), commandRetry: .milliseconds(5), now: now)
        store.start()
        try #require(await eventually { store.connection == .open })
        socket.deliver(FakeHost.hostsFrame)
        try #require(await eventually { store.hosts.count == 2 && store.hosts.allSatisfy { store.hasCurrentSnapshot($0.id) } })
        return store
    }

    private func call(_ index: Int, host: String = Fixtures.mac) async throws -> JSONValue {
        try #require(await eventually { commands.count > index })
        let call = commands[index]
        #expect(call["host"]?.stringValue == host)
        return call
    }

    private func reply(_ call: JSONValue, _ value: JSONValue) throws {
        socket.deliver(["type": "result", "host": try #require(call["host"]), "id": try #require(call["id"]), "result": value])
    }

    private func fail(_ call: JSONValue, _ reason: String) throws {
        socket.deliver(["type": "error", "host": try #require(call["host"]), "id": try #require(call["id"]), "error": .string(reason)])
    }

    /// Publish the owner's event before its matching command reply.
    private func confirm(_ call: JSONValue, on store: ThreadStore, thread: ThreadKey, placement: Placement) throws {
        let row = RiverPilotThread(id: thread.thread, title: thread.thread, placement: placement)
        let event = RuntimeEvent(kind: "thread", threadId: row.id, thread: row)
        store.apply(.event(host: thread.host, event: "river-pilot-event", payload: try JSONValue(encoding: event)))
        try reply(call, JSONValue(encoding: row))
    }

    @Test func onlyTheCurrentOwnerCanWaiveConfirmationAndOnlySettledThreadsCanRetire() async throws {
        let store = try await connected()
        defer { store.stop() }
        let oldHost = try #require(store.hosts.first(where: { $0.id != a.host }))
        let edits = store.placementEdits
        let reversible = try #require(edits[a])
        #expect(reversible.map(\.to) == [.backlog, .retired])
        #expect(reversible.allSatisfy { $0.confirmation == nil })
        #expect(edits[ThreadKey(host: oldHost.id, thread: a.thread)]?.allSatisfy { $0.confirmation != nil } == true)
        #expect(edits[ThreadKey(host: a.host, thread: "question")]?.last?.to == .retired)
        for id in ["approval", "busy"] {
            #expect(edits[ThreadKey(host: a.host, thread: id)]?.map(\.to) == [.backlog])
        }
        store.resync(host: a.host)
        await #expect(throws: PlacementChanged.self) { try await store.applyPlacement(reversible[0]) }
        #expect(store.placementUndo.moves.isEmpty)
        #expect(socket.sentFrames.allSatisfy { $0["call"] != "act" && $0["call"] != "command" })
    }

    @Test func deadlinePausesAndResetsWithoutExtendingIndividualExpiry() async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        let start = Date(timeIntervalSince1970: 100)
        let first = history.begin(try #require(store.placementEdits[a]?.first), at: start)
        history.pause(true, at: start + 2)
        #expect(history.fraction(at: start + 16) == 0.75)
        #expect(history.nextDeadline == start + 300)
        history.pause(false, at: start + 17)
        #expect(history.nextDeadline == start + 23)
        let second = history.begin(try #require(store.placementEdits[b]?.last), at: start + 21)
        #expect(history.nextDeadline == start + 29)
        history.expire(at: start + 29)
        #expect(history.visible.isEmpty)
        #expect(history.moves.map(\.id) == [second.id, first.id])
        history.review()
        #expect(history.visible.count == 2)
        history.dismiss()
        history.expire(at: start + 300)
        #expect(history.latest?.id == second.id)
        #expect(history.nextDeadline == start + 321)
        history.expire(at: start + 321)
        #expect(history.latest == nil && history.nextDeadline == nil)
    }

    @Test func rapidShortcutsReservePendingMovesInGestureOrderEvenWhenRepliesAreReversed() async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        let editA = try #require(store.placementEdits[a]?.first)
        let editB = try #require(store.placementEdits[b]?.last)
        let first = Task { try await store.applyPlacement(editA) }
        let moveA = try await call(0)
        let second = Task { try await store.applyPlacement(editB) }
        let moveB = try await call(1)
        let moves = history.visible
        #expect(moves.map(\.key) == [b, a])
        #expect(moves.allSatisfy { $0.state == .moving && UUID(uuidString: $0.id) != nil })
        #expect(moveA["args"]?["action"] == ["action": "place_with_undo", "id": "a", "from": "active",
                                          "placement": "backlog", "token": .string(moves[1].id)])
        #expect(moveB["args"]?["action"]?["placement"] == "retired")
        history.dismiss()
        store.undoLatestPlacement()
        store.undoLatestPlacement()
        store.undoLatestPlacement()
        #expect(history.latest == nil && commands.count == 2)
        try confirm(moveB, on: store, thread: b, placement: .retired)
        try await second.value
        let undoB = try await call(2)
        #expect(undoB["args"]?["action"] == ["action": "undo_placement", "id": "b", "token": .string(moves[0].id)])
        #expect(undoB["args"]?["command"]?["id"] != moveB["args"]?["command"]?["id"])
        try confirm(moveA, on: store, thread: a, placement: .backlog)
        try await first.value
        #expect(commands.count == 3)
        try confirm(undoB, on: store, thread: b, placement: .active)
        let undoA = try await call(3)
        #expect(undoA["args"]?["action"]?["token"]?.stringValue == moves[1].id)
        try confirm(undoA, on: store, thread: a, placement: .active)
        #expect(await eventually { history.moves.isEmpty })
        #expect(commands.count == 4)
    }

    @Test func undoAllUnwindsStackedMovesButDoesNotCrossAFailedRestore() async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        for (index, destination) in [Placement.backlog, .retired].enumerated() {
            let edit = try #require(store.placementEdits[a]?.first(where: { $0.to == destination }))
            let attempt = Task { try await store.applyPlacement(edit) }
            let request = try await call(index)
            #expect(request["args"]?["action"]?["from"]?.stringValue == edit.from.rawValue)
            try confirm(request, on: store, thread: a, placement: destination)
            try await attempt.value
        }
        let moves = history.moves
        #expect(history.canUndo(moves[0]) && !history.canUndo(moves[1]))
        store.undoPlacements(moves)
        let undo = try await call(2)
        try reply(undo, JSONValue(encoding: RiverPilotThread(id: "wrong", title: "", placement: .backlog)))
        try #require(await eventually { history.moves.first?.state == .undoFailed })
        #expect(history.latest == nil && history.moves.count == 2 && commands.count == 3)
        store.undoPlacements(moves.reversed())
        let retry = try await call(3)
        #expect(undo["args"] == retry["args"])
        try reply(retry, ["repeated": true])
        let next = try await call(4)
        #expect(next["args"]?["action"]?["token"]?.stringValue == moves[1].id)
        try confirm(next, on: store, thread: a, placement: .active)
        #expect(await eventually { history.moves.isEmpty })
    }

    @Test func failedReceiptNeedsExplicitRetryButShortcutsKeepWorkingForUnrelatedThreads() async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        for (index, key) in [a, b].enumerated() {
            let edit = try #require(store.placementEdits[key]?.first)
            let task = Task { try await store.applyPlacement(edit) }
            try confirm(await call(index), on: store, thread: key, placement: .backlog)
            try await task.value
        }
        store.undoLatestPlacement()
        let undoB = try await call(2)
        // A repeat receipt for another thread can't acknowledge this request.
        try reply(undoB, ["repeated": true, "id": .string(a.thread), "rev": 7])
        try #require(await eventually { history.moves.first?.state == .undoFailed })
        let failed = try #require(history.moves.first)
        #expect(failed.key == b && history.canUndo(failed) && history.latest?.key == a)
        store.undoLatestPlacement()
        let undoA = try await call(3)
        #expect(undoA["args"]?["action"]?["id"] == .string(a.thread))
        try confirm(undoA, on: store, thread: a, placement: .active)
        try #require(await eventually { history.moves.count == 1 && history.latest == nil })
        store.undoPlacements([failed])
        let retry = try await call(4)
        #expect(retry["args"] == undoB["args"])
        try reply(retry, ["repeated": true, "id": .string(b.thread), "rev": 8])
        #expect(await eventually { history.moves.isEmpty })
    }

    @Test(arguments: [true, false])
    func undoWaitsForTheOriginalReceiptEvenIfASnapshotPrecedesTheCommit(hostError: Bool) async throws {
        let store = try await connected()
        defer { store.stop() }
        let retire = try #require(store.placementEdits[a]?.last)
        let attempt = Task { try await store.applyPlacement(retire) }
        let request = try await call(0)
        if hostError {
            try fail(request, "Reply lost")
            await #expect(throws: RelayError.self) { try await attempt.value }
        } else {
            attempt.cancel()
            await #expect(throws: CancellationError.self) { try await attempt.value }
        }
        try #require(await eventually { store.hasCurrentSnapshot(a.host) })
        #expect(store.host(a.host)?.thread(a.thread)?.placement == .active)
        try #require(store.placementUndo.latest?.state == .unconfirmed)
        // Undo before the delayed commit would earn a permanently failed receipt.
        store.undoLatestPlacement()
        let replay = try await call(1)
        try #require(replay["args"] == request["args"])
        let command = try #require(request["args"]?["command"]?["id"]?.stringValue)
        try fail(replay, "\(SendCommand.stillInProgress): \(command)")
        let repeatCall = try await call(2)
        try #require(repeatCall["args"] == request["args"])
        #expect(commands.count == 3)
        try confirm(request, on: store, thread: a, placement: .retired)
        try reply(repeatCall, ["repeated": true, "id": "a", "rev": 9])
        let undo = try await call(3)
        #expect(undo["args"]?["action"]?["action"] == "undo_placement")
        #expect(undo["args"]?["action"]?["token"] == request["args"]?["action"]?["token"])
        #expect(undo["args"]?["command"]?["id"] != request["args"]?["command"]?["id"])
        try confirm(undo, on: store, thread: a, placement: .active)
        #expect(await eventually { store.placementUndo.moves.isEmpty })
    }

    @Test(arguments: [false, true])
    func refusedForwardReleasesTheOlderQueuedMove(replay: Bool) async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        let backlog = try #require(store.placementEdits[a]?.first)
        let first = Task { try await store.applyPlacement(backlog) }
        try confirm(await call(0), on: store, thread: a, placement: .backlog)
        try await first.value
        let earlier = try #require(history.latest)
        let retire = try #require(store.placementEdits[a]?.last)
        let second = Task { try await store.applyPlacement(retire) }
        let forward = try await call(1)
        store.undoPlacements(history.moves)
        if replay {
            try fail(forward, "No reply")
            await #expect(throws: RelayError.self) { try await second.value }
            let repeated = try await call(2)
            try #require(repeated["args"] == forward["args"])
            try reply(repeated, ["placementRefused": true])
        } else {
            try reply(forward, ["placementRefused": true])
            await #expect(throws: PlacementRefused.self) { try await second.value }
        }
        let undo = try await call(replay ? 3 : 2)
        #expect(history.moves.map(\.id) == [earlier.id])
        #expect(undo["args"]?["action"] == ["action": "undo_placement", "id": "a", "token": .string(earlier.id)])
        try confirm(undo, on: store, thread: a, placement: .active)
        #expect(await eventually { history.moves.isEmpty })
    }

    @Test func onlyDefinitiveInverseRefusalPermitsANewReceipt() async throws {
        let store = try await connected()
        defer { store.stop() }
        let history = store.placementUndo
        let edit = try #require(store.placementEdits[a]?.first)
        let task = Task { try await store.applyPlacement(edit) }
        try confirm(await call(0), on: store, thread: a, placement: .backlog)
        try await task.value
        store.undoLatestPlacement()
        let undo = try await call(1)
        try fail(undo, "placementRefused")
        try #require(await eventually { history.queuedKeys.isEmpty })
        store.undoPlacements(history.moves)
        let retry = try await call(2)
        #expect(retry["args"] == undo["args"])
        // Only the exact owner result, not a forwarding error or malformed
        // response, settles this receipt.
        try reply(retry, ["placementRefused": true, "id": "wrong"])
        try #require(await eventually { history.queuedKeys.isEmpty })
        store.undoPlacements(history.moves)
        let repeatCall = try await call(3)
        #expect(repeatCall["args"] == undo["args"])
        try reply(repeatCall, ["placementRefused": true])
        try #require(await eventually { history.queuedKeys.isEmpty })
        #expect(history.moves.first?.state == .undoFailed && history.latest == nil && commands.count == 4)
        store.undoPlacements(history.moves)
        let fresh = try await call(4)
        #expect(fresh["args"]?["action"] == undo["args"]?["action"])
        #expect(fresh["args"]?["command"]?["id"] != undo["args"]?["command"]?["id"])
        try confirm(fresh, on: store, thread: a, placement: .active)
        #expect(await eventually { history.moves.isEmpty })
    }

    @Test func acceptedUndoSurvivesExpiryDuringForwardReplay() async throws {
        let clock = OutboxTests.FixedClock()
        let store = try await connected(now: { clock.date })
        defer { store.stop() }
        let history = store.placementUndo
        let backlog = try #require(store.placementEdits[b]?.first)
        let first = Task { try await store.applyPlacement(backlog) }
        try confirm(await call(0), on: store, thread: b, placement: .backlog)
        try await first.value
        let retire = try #require(store.placementEdits[a]?.last)
        let attempt = Task { try await store.applyPlacement(retire) }
        let original = try await call(1)
        try fail(original, "Reply lost")
        await #expect(throws: RelayError.self) { try await attempt.value }
        try #require(await eventually { store.hasCurrentSnapshot(a.host) })
        let stale = history.moves

        clock.date += 299
        store.undoLatestPlacement()
        let accepted = clock.date
        let replay = try await call(2)
        try #require(replay["args"] == original["args"])
        clock.date += 1
        history.expire(at: clock.date)
        // A stale tap must neither revive B nor duplicate A. No past deadline
        // should keep the shell's expiration task awake during the replay.
        store.undoPlacements(stale)
        try #require(history.moves.map(\.key) == [a] && history.queuedKeys == [a])
        #expect(history.nextDeadline == nil && history.latest == nil)
        try confirm(replay, on: store, thread: a, placement: .retired)
        let undo = try await call(3)
        #expect(undo["args"]?["action"]?["action"] == "undo_placement")
        #expect(undo["args"]?["action"]?["token"] == original["args"]?["action"]?["token"])
        #expect(undo["args"]?["command"]?["at"] == .number((accepted.timeIntervalSince1970 * 1000).rounded()))
        try confirm(undo, on: store, thread: a, placement: .active)
        #expect(await eventually { history.moves.isEmpty })
        #expect(commands.count == 4 && history.nextDeadline == nil)
    }

    @Test func uncertainUndoCanRecoverItsReceiptButNotStartAFreshUndoAfterExpiry() async throws {
        let clock = OutboxTests.FixedClock()
        let store = try await connected(now: { clock.date })
        defer { store.stop() }
        let history = store.placementUndo
        let edit = try #require(store.placementEdits[a]?.first)
        let task = Task { try await store.applyPlacement(edit) }
        try confirm(await call(0), on: store, thread: a, placement: .backlog)
        try await task.value
        clock.date += 299
        store.undoLatestPlacement()
        let undo = try await call(1)
        clock.date += 1
        try fail(undo, "Reply lost")
        try #require(await eventually { history.queuedKeys.isEmpty })
        history.expire(at: clock.date)
        try #require(history.moves.first?.state == .undoFailed)
        store.undoPlacements(history.moves)
        let retry = try await call(2)
        #expect(undo["args"] == retry["args"])
        try reply(retry, ["placementRefused": true])
        try #require(await eventually { history.queuedKeys.isEmpty })
        store.undoPlacements(history.moves)
        #expect(history.moves.isEmpty && commands.count == 3)
    }

    @Test func unconfirmedRetryMustStillReconcileRatherThanSubmitUndoForAMissingToken() async throws {
        let store = try await connected()
        defer { store.stop() }
        let retire = try #require(store.placementEdits[a]?.last)
        let attempt = Task { try await store.applyPlacement(retire) }
        let request = try await call(0)
        try fail(request, "Busy")
        await #expect(throws: RelayError.self) { try await attempt.value }
        try #require(await eventually { store.hasCurrentSnapshot(a.host) })
        store.undoLatestPlacement()
        let replay = try await call(1)
        try #require(replay["args"] == request["args"])
        try fail(replay, "Busy")
        try #require(await eventually { store.placementUndo.moves.first?.state == .undoFailed })
        store.undoPlacements(store.placementUndo.moves)
        let retry = try await call(2)
        try #require(retry["args"] == request["args"])
        try fail(retry, "Busy")
        #expect(await eventually { store.placementUndo.queuedKeys.isEmpty })
        #expect(commands.count == 3 && store.placementUndo.moves.count == 1)
    }

    @Test func pendingMoveDoesNotBlockAnotherThreadOnTheSameComputer() async throws {
        let clock = OutboxTests.FixedClock()
        let store = try await connected(now: { clock.date })
        defer { store.stop() }
        let moveA = try #require(store.placementEdits[a]?.first)
        let moveB = try #require(store.placementEdits[b]?.last)
        let first = Task { try await store.applyPlacement(moveA) }
        try confirm(await call(0), on: store, thread: a, placement: .backlog)
        try await first.value
        let second = Task { try await store.applyPlacement(moveB) }
        let pending = try await call(1)
        clock.date += 299
        store.undoPlacements(store.placementUndo.moves)
        let undoA = try await call(2)
        clock.date += 1
        store.placementUndo.expire(at: clock.date)
        try #require(store.placementUndo.queuedKeys == [a, b])
        #expect(undoA["args"]?["action"]?["id"] == .string(a.thread))
        try confirm(undoA, on: store, thread: a, placement: .active)
        try #require(await eventually { store.placementUndo.moves.map(\.key) == [b] })
        try confirm(pending, on: store, thread: b, placement: .retired)
        try await second.value
        let undoB = try await call(3)
        #expect(undoB["args"]?["action"]?["id"] == .string(b.thread))
        try confirm(undoB, on: store, thread: b, placement: .active)
        #expect(await eventually { store.placementUndo.moves.isEmpty })
    }

    @Test func stalledSnapshotParksOnlyItsOwnComputerUntilItRefreshes() async throws {
        let store = try await connected(bothReversible: true)
        defer { store.stop() }
        let other = ThreadKey(host: try #require(store.hosts.first { $0.id != a.host }).id, thread: b.thread)
        for (index, key) in [other, a].enumerated() {
            let edit = try #require(store.placementEdits[key]?.first)
            let task = Task { try await store.applyPlacement(edit) }
            try confirm(await call(index, host: key.host), on: store, thread: key, placement: .backlog)
            try await task.value
        }
        let snapshot = try #require(store.host(a.host)?.snapshot)
        socket.responder = nil
        store.resync(host: a.host)
        try #require(await eventually { socket.sentFrames.filter { $0["call"] == "snapshot" }.count == 3 })
        let stalled = try #require(socket.sentFrames.last { $0["call"] == "snapshot" })
        store.undoPlacements(store.placementUndo.moves)
        let healthy = try await call(2, host: other.host)
        #expect(healthy["args"]?["action"]?["id"] == .string(other.thread))
        try confirm(healthy, on: store, thread: other, placement: .active)
        try #require(await eventually { store.placementUndo.moves.map(\.key) == [a] })
        #expect(store.isSyncing(host: a.host) && commands.count == 3)
        try reply(stalled, JSONValue(encoding: snapshot))
        let resumed = try await call(3)
        #expect(resumed["args"]?["action"]?["id"] == .string(a.thread))
        try confirm(resumed, on: store, thread: a, placement: .active)
        #expect(await eventually { store.placementUndo.moves.isEmpty })
    }

    @Test func moveToActiveStillUsesTheOriginalActionAndClearsSupersededUndo() async throws {
        let store = try await connected()
        defer { store.stop() }
        let backlog = try #require(store.placementEdits[a]?.first)
        let first = Task { try await store.applyPlacement(backlog) }
        try confirm(await call(0), on: store, thread: a, placement: .backlog)
        try await first.value
        let restore = try #require(store.placementEdits[a]?.first)
        #expect(restore.to == .active && restore.confirmation == nil)
        let second = Task { try await store.applyPlacement(restore) }
        try #require(await eventually { socket.sentFrames.contains { $0["call"] == "act" } })
        let act = try #require(socket.sentFrames.first { $0["call"] == "act" })
        #expect(act["args"]?["action"] == ["action": "set_placement", "id": "a", "placement": "active"])
        try confirm(act, on: store, thread: a, placement: .active)
        try await second.value
        #expect(store.placementUndo.moves.isEmpty)
    }

    @Test func restoredOwnerRowReplacesARetiredTitleOnAReplica() {
        let thread = RiverPilotThread(id: a.thread, title: "Restored")
        var snapshot = Snapshot(threads: [], items: [])
        snapshot.retiredTitles = [a.thread: thread.title]
        let restored = SnapshotReducer.apply(snapshot, metadataEvent: RuntimeEvent(kind: "thread", threadId: a.thread, thread: thread))
        #expect(restored.threads == [thread] && restored.retiredTitles?[a.thread] == nil)
    }

    @Test func lostReplyDoesNotClaimSuccessOrFallBackToADestructiveAction() async throws {
        let store = try await connected()
        defer { store.stop() }
        let retire = try #require(store.placementEdits[a]?.last)
        let attempt = Task { try await store.applyPlacement(retire) }
        let request = try await call(0)
        let row = RiverPilotThread(id: a.thread, title: "Retired", placement: .retired)
        let event = RuntimeEvent(kind: "thread", threadId: row.id, thread: row)
        store.apply(.event(host: a.host, event: "river-pilot-event", payload: try JSONValue(encoding: event)))
        socket.deliver(["type": "error", "host": .string(a.host), "id": try #require(request["id"]), "error": "Reply lost"])
        await #expect(throws: RelayError.self) { try await attempt.value }
        #expect(store.placementUndo.latest?.state == .unconfirmed)
        store.apply(.hosts([]))
        store.undoLatestPlacement()
        #expect(await eventually { store.placementUndo.moves.first?.state == .undoFailed })
        #expect(socket.sentFrames.allSatisfy { $0["call"] != "act" } && commands.count == 1)
        store.forgetHosts([a.host])
        #expect(store.placementUndo.moves.isEmpty)
    }
}
