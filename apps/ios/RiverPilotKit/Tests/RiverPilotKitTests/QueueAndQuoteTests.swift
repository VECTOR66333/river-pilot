import Foundation
import Testing

@testable import RiverPilotKit

@MainActor
@Suite(.serialized)
struct QueueAndQuoteTests {
    private let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)

    private func connectedStore(
        responder: @escaping @Sendable (JSONValue) -> JSONValue? = FakeHost.responder()
    ) async throws -> (ThreadStore, ScriptedSocket) {
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.responder = responder
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        store.start()
        try #require(await eventually { store.connection == .open })
        socket.deliver(FakeHost.hostsFrame)
        try #require(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })
        return (store, socket)
    }

    private func acts(_ socket: ScriptedSocket) -> [JSONValue] {
        socket.sentFrames.filter { $0["call"]?.stringValue == "act" }.compactMap { $0["args"]?["action"] }
    }

    private func queued(_ id: String, _ prompt: String) -> QueuedMessage {
        QueuedMessage(id: id, threadId: Fixtures.ship, prompt: prompt, state: "queued")
    }

    // MARK: - Send modes

    @Test func aSendModeMapsToTheDeliveryTheHostParses() {
        let send = Action.send(threadId: "t", request: "r", prompt: "p")
        #expect(send.json(delivery: .steer)["delivery"] == .string("steer"))
        #expect(send.json(delivery: .afterTurn)["delivery"] == .string("queue_after_turn"))
        #expect(send.json(delivery: .afterTurn)["request"] == .string("r"))
        // Only a send carries a delivery.
        #expect(Action.stop(threadId: "t").json(delivery: .afterTurn) == Action.stop(threadId: "t").json)
    }

    @Test func aSendAfterTheTurnAsksTheHostToQueueIt() async throws {
        let (store, socket) = try await connectedStore()
        defer { store.stop() }
        await store.send(host: key.host, threadId: key.thread, prompt: "later", delivery: .afterTurn, request: "after-1").value
        let sent = try #require(acts(socket).last)
        #expect(sent["request"] == .string("after-1"))
        #expect(sent["delivery"] == .string("queue_after_turn"))
        #expect(store.pending[key]?.first?.delivery == .afterTurn)
        #expect(store.canQueueAfterTurn(key))
    }

    @Test func aHostThatCannotQueueIsNotOfferedItAgainAndRetrySteers() async throws {
        let fixture = FakeHost.responder()
        let (store, socket) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "act", frame["args"]?["action"]?["delivery"] == .string("queue_after_turn") {
                return [
                    "type": "error", "host": frame["host"]!, "id": frame["id"]!,
                    "error": "unknown variant `queue_after_turn`, expected one of `queue`, `steer`, `now`",
                ]
            }
            return fixture(frame)
        }
        defer { store.stop() }
        await store.send(host: key.host, threadId: key.thread, prompt: "later", delivery: .afterTurn, request: "after-2").value
        let kept = try #require(store.pending[key]?.first)
        #expect(kept.error == SendDelivery.afterTurnRefusal)
        #expect(kept.delivery == .steer)
        #expect(!store.canQueueAfterTurn(key))

        await store.retry(key, id: "after-2").value
        #expect(acts(socket).last?["delivery"] == .string("steer"))
        #expect(acts(socket).last?["request"] == .string("after-2"))
    }

    @Test func aSendKeptForLaterRemembersHowItGoes() throws {
        let item = Item(id: "r", threadId: "t", kind: .user, text: "p", state: .complete)
        let send = PendingSend(item: item, command: SendCommand(id: "c", at: Date(timeIntervalSince1970: 10)), delivery: .afterTurn)
        let read = try JSONDecoder().decode(PendingSend.self, from: JSONEncoder().encode(send))
        #expect(read.delivery == .afterTurn)
        #expect(!read.sentAsQueue)
        let steer = try JSONDecoder().decode(PendingSend.self, from: JSONEncoder().encode(PendingSend(item: item)))
        #expect(steer.delivery == .steer)
    }

    // MARK: - Queued messages

    @Test func queuedActionsAreAsTheHostParsesThem() {
        #expect(
            QueuedAction.sendNow(threadId: "t", request: "q").json
                == ["action": "send_queued", "id": "t", "request": "q", "delivery": "steer"])
        #expect(QueuedAction.delete(threadId: "t", request: "q").json == ["action": "delete_queued", "id": "t", "request": "q"])
        #expect(
            QueuedAction.edit(threadId: "t", request: "q", editing: true).json
                == ["action": "edit_queued", "id": "t", "request": "q", "editing": true])
        #expect(
            QueuedAction.edit(threadId: "t", request: "q", prompt: "new", attachments: [], editing: false).json
                == ["action": "edit_queued", "id": "t", "request": "q", "editing": false, "prompt": "new", "attachments": []])
    }

    @Test func editingAQueuedMessageHoldsItThenSavesTheBoxOverIt() async throws {
        let (store, socket) = try await connectedStore()
        defer { store.stop() }
        await store.beginQueuedEdit(key, message: queued("q1", "first words")).value
        #expect(store.queueControl(key).editing == "q1")
        #expect(store.composers[key]?.draft.text == "first words")
        #expect(acts(socket).last == QueuedAction.edit(threadId: key.thread, request: "q1", editing: true).json)

        store.editComposer(key).draft.text = "better words"
        let saving = try #require(store.saveQueuedEdit(key))
        // The box empties at once; the edit shows as on its way.
        #expect(store.composers[key]?.draft.isEmpty == true)
        #expect(store.queueControl(key).saving)
        await saving.value
        #expect(
            acts(socket).last
                == QueuedAction.edit(threadId: key.thread, request: "q1", prompt: "better words", attachments: [], editing: false).json)
        #expect(store.queueControl(key) == QueueControl())
    }

    @Test func anEditTheHostDidNotTakeReturnsToTheBox() async throws {
        let (store, socket) = try await connectedStore()
        defer { store.stop() }
        await store.beginQueuedEdit(key, message: queued("q1", "first words")).value
        socket.responder = FakeHost.responder(failing: ["act"])
        store.editComposer(key).draft.text = "better words"
        await store.saveQueuedEdit(key)?.value
        #expect(store.composers[key]?.draft.text == "better words")
        #expect(store.queueControl(key).notice?.hasPrefix("Not saved.") == true)
        #expect(!store.queueControl(key).saving)
    }

    @Test func anEditNeverWritesOverADraftAndCancellingReleasesTheMessage() async throws {
        let (store, socket) = try await connectedStore()
        defer { store.stop() }
        store.editComposer(key).draft.text = "half a thought"
        await store.beginQueuedEdit(key, message: queued("q1", "first words")).value
        #expect(store.queueControl(key).editing == nil)
        #expect(store.composers[key]?.draft.text == "half a thought")
        #expect(acts(socket).isEmpty)

        store.editComposer(key).draft.clear()
        await store.beginQueuedEdit(key, message: queued("q1", "first words")).value
        await store.cancelQueuedEdit(key).value
        #expect(store.composers[key]?.draft.isEmpty == true)
        #expect(store.queueControl(key).editing == nil)
        #expect(acts(socket).last == QueuedAction.edit(threadId: key.thread, request: "q1", editing: false).json)
    }

    @Test func anEditThatCouldNotOpenTakesItsTextBack() async throws {
        let (store, _) = try await connectedStore(responder: FakeHost.responder(failing: ["act"]))
        defer { store.stop() }
        await store.beginQueuedEdit(key, message: queued("q1", "first words")).value
        #expect(store.queueControl(key).editing == nil)
        #expect(store.composers[key]?.draft.isEmpty == true)
        #expect(store.queueControl(key).notice?.hasPrefix("Not opened for editing.") == true)
    }

    /// Leaves the call that holds a queued message for editing unanswered, and answers the rest.
    private final class HeldHold: @unchecked Sendable {
        private let lock = NSLock()
        private var held: JSONValue?
        var id: JSONValue? { lock.withLock { held } }

        func answer(_ frame: JSONValue) -> JSONValue? {
            let action = frame["args"]?["action"]
            guard frame["call"]?.stringValue == "act", action?["action"]?.stringValue == "edit_queued", action?["editing"] == true,
                let id = frame["id"]
            else { return FakeHost.responder()(frame) }
            lock.withLock { held = id }
            return nil
        }
    }

    /// A computer runs each call on its own: a save sent before the hold is
    /// answered could land first, and the hold after it would keep the
    /// message held with the editor closed.
    @Test func aSaveMadeBeforeTheHoldIsAnsweredGoesOnlyAfterIt() async throws {
        let hold = HeldHold()
        let (store, socket) = try await connectedStore(responder: { hold.answer($0) })
        defer { store.stop() }
        store.beginQueuedEdit(key, message: queued("q1", "first words"))
        // The editor opens at once, and takes the save at once.
        #expect(store.queueControl(key).editing == "q1")
        store.editComposer(key).draft.text = "better words"
        let saving = try #require(store.saveQueuedEdit(key))
        #expect(store.composers[key]?.draft.isEmpty == true)
        #expect(store.queueControl(key).saving)
        try #require(await eventually { hold.id != nil })
        await Task.yield()
        #expect(acts(socket) == [QueuedAction.edit(threadId: key.thread, request: "q1", editing: true).json], "nothing more until the hold is answered")

        socket.deliver(["type": "result", "host": .string(Fixtures.mac), "id": try #require(hold.id), "result": [:]])
        await saving.value
        #expect(
            acts(socket) == [
                QueuedAction.edit(threadId: key.thread, request: "q1", editing: true).json,
                QueuedAction.edit(threadId: key.thread, request: "q1", prompt: "better words", attachments: [], editing: false).json,
            ])
        #expect(store.queueControl(key) == QueueControl())
    }

    @Test func aCancelMadeBeforeTheHoldIsAnsweredReleasesOnlyAfterIt() async throws {
        let hold = HeldHold()
        let (store, socket) = try await connectedStore(responder: { hold.answer($0) })
        defer { store.stop() }
        store.beginQueuedEdit(key, message: queued("q1", "first words"))
        let cancelling = store.cancelQueuedEdit(key)
        // The editor closes at once.
        #expect(store.queueControl(key).editing == nil)
        #expect(store.composers[key]?.draft.isEmpty == true)
        try #require(await eventually { hold.id != nil })
        await Task.yield()
        #expect(acts(socket) == [QueuedAction.edit(threadId: key.thread, request: "q1", editing: true).json])

        socket.deliver(["type": "result", "host": .string(Fixtures.mac), "id": try #require(hold.id), "result": [:]])
        await cancelling.value
        #expect(acts(socket).last == QueuedAction.edit(threadId: key.thread, request: "q1", editing: false).json)
        #expect(acts(socket).count == 2)
        #expect(store.queueControl(key) == QueueControl())
    }

    /// The hold fails while a save waits behind it: the save still goes, so
    /// the message is saved and let go, never left as the failed hold found it.
    @Test func aSaveBehindAHoldThatFailsStillGoes() async throws {
        let hold = HeldHold()
        let (store, socket) = try await connectedStore(responder: { hold.answer($0) })
        defer { store.stop() }
        store.beginQueuedEdit(key, message: queued("q1", "first words"))
        store.editComposer(key).draft.text = "better words"
        let saving = try #require(store.saveQueuedEdit(key))
        try #require(await eventually { hold.id != nil })
        socket.deliver(["type": "error", "host": .string(Fixtures.mac), "id": try #require(hold.id), "error": "This River Pilot is restarting"])
        await saving.value
        #expect(
            acts(socket).last
                == QueuedAction.edit(threadId: key.thread, request: "q1", prompt: "better words", attachments: [], editing: false).json)
        #expect(store.queueControl(key) == QueueControl(), "saved, with nothing to say about the hold")
        #expect(store.composers[key]?.draft.isEmpty == true)
    }

    @Test func deletingAndSendingNowAskByIdAndSayWhenRefused() async throws {
        let (store, socket) = try await connectedStore()
        defer { store.stop() }
        await store.deleteQueued(key, id: "q1").value
        #expect(acts(socket).last == QueuedAction.delete(threadId: key.thread, request: "q1").json)
        await store.sendQueuedNow(key, id: "q2").value
        #expect(acts(socket).last == QueuedAction.sendNow(threadId: key.thread, request: "q2").json)

        socket.responder = FakeHost.responder(failing: ["act"])
        await store.deleteQueued(key, id: "q3").value
        #expect(!store.queueControl(key).deleting.contains("q3"))
        #expect(store.queueControl(key).notice?.hasPrefix("Not deleted.") == true)
        store.dismissQueueNotice(key)
        #expect(store.queueControl(key).notice == nil)
    }

    // MARK: - Quotes

    @Test func aQuoteIsMarkdownUnderWhoSaidIt() {
        #expect(QuoteFormat.quote("one\n\ntwo", from: "Assistant") == "_From Assistant:_\n> one\n>\n> two\n\n")
        #expect(QuoteFormat.quote("  plain  ") == "> plain\n\n")
        #expect(QuoteFormat.quote("   ").isEmpty)
        let long = QuoteFormat.quote(String(repeating: "a", count: QuoteFormat.limit + 50))
        #expect(long.count == "> ".count + QuoteFormat.limit + "…\n\n".count)
    }

    @Test func aQuoteGoesAfterWhatTheDraftHolds() {
        let quote = QuoteFormat.quote("said")
        #expect(QuoteFormat.inserting(quote, into: "") == quote)
        #expect(QuoteFormat.inserting(quote, into: "mine") == "mine\n\n> said\n\n")
        #expect(QuoteFormat.inserting(quote, into: "mine\n") == "mine\n\n> said\n\n")
        #expect(QuoteFormat.inserting("", into: "mine") == "mine")
    }

    @Test func aQuoteRequestFillsTheThreadsDraft() async throws {
        let (store, _) = try await connectedStore()
        defer { store.stop() }
        QuoteRequest(key: key, text: "the plan's third step", source: "Plan").prefill(store)
        #expect(store.composers[key]?.draft.text == "_From Plan:_\n> the plan's third step\n\n")
    }

    // MARK: - Turn scrubber

    private func item(_ id: String, _ kind: ItemKind, _ text: String, from: String? = nil) -> TranscriptEntry {
        var item = Item(id: id, threadId: "t", kind: kind, text: text, state: .complete)
        item.from = from
        return .item(item)
    }

    @Test func theScrubberStopsAtTheUsersTurnsOnly() {
        let index = TurnIndex.build([
            item("u1", .user, "\n  First ask\nmore"),
            item("a1", .assistant, "reply"),
            .work(id: "w", itemIDs: ["x"], running: false),
            item("p1", .user, "from another thread", from: "other"),
            item("u2", .user, String(repeating: "b", count: 200)),
            item("u3", .user, ""),
        ])
        #expect(index.stops.map(\.id) == ["u1", "u2", "u3"])
        #expect(index.stops[0].preview == "First ask")
        #expect(index.stops[1].preview.count == TurnIndex.previewLength + 1)
        #expect(index.stops[2].preview == "Message")
    }

    @Test func aTouchPicksATurnByHowFarDownItIs() {
        let index = TurnIndex(stops: (0..<4).map { TurnIndex.Stop(id: "\($0)", preview: "") })
        #expect(index.index(at: -1) == 0)
        #expect(index.index(at: 0) == 0)
        #expect(index.index(at: 0.49) == 1)
        #expect(index.index(at: 0.5) == 2)
        #expect(index.index(at: 1) == 3)
        #expect(index.index(at: 7) == 3)
        #expect(TurnIndex.empty.index(at: 0.5) == nil)
    }

    @Test func ticksThinWhereThereAreManyTurns() {
        let index = TurnIndex(stops: (0..<100).map { TurnIndex.Stop(id: "\($0)", preview: "") })
        #expect(index.ticks(limit: 20).count == 20)
        #expect(index.tick(for: 0, limit: 20) == 0)
        #expect(index.tick(for: 99, limit: 20) == 19)
        let few: [Double] = TurnIndex(stops: Array(index.stops.prefix(3))).ticks(limit: 20)
        let thirds: [Double] = [1.0 / 6, 0.5, 5.0 / 6]
        #expect(few == thirds)
    }
}
