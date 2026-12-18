import Foundation
import RiverPilotKit
import Testing

@testable import RiverPilot

@MainActor
final class RecordedNotes: NotificationPosting {
    var may = true
    var notes: [LocalNote] = []
    var badges: [Int] = []

    func allowed() async -> Bool { may }
    func post(_ note: LocalNote) async { notes.append(note) }
    func setBadge(_ count: Int) async { badges.append(count) }
}

@MainActor
private final class FakeGate: NotificationActionGate {
    enum Call: Equatable {
        case answer(String, [String: Answer])
        case dismiss(String)
        case approve(String, Bool)
    }

    struct Offline: Error {}

    var items: [Item] = []
    /// The computer answers after this many looks, or never.
    var readyAfter: Int? = 0
    var fails = false
    private(set) var looks = 0
    private(set) var connections = 0
    private(set) var calls: [Call] = []
    private(set) var drafts: [ThreadKey: String] = [:]

    func connected<T>(_ work: @MainActor () async -> T) async -> T {
        connections += 1
        return await work()
    }

    func isReady(_ host: String) -> Bool {
        looks += 1
        return readyAfter.map { looks > $0 } ?? false
    }

    func pending(_ kind: ItemKind, id: String?, in key: ThreadKey) -> Item? {
        items.first { $0.threadId == key.thread && $0.kind == kind && $0.isPendingRequest && (id == nil || $0.id == id) }
    }

    private func call(_ call: Call) throws {
        if fails { throw Offline() }
        calls.append(call)
    }

    func answer(_ item: Item, in key: ThreadKey, answers: [String: Answer]) async throws { try call(.answer(item.id, answers)) }
    func dismiss(_ item: Item, in key: ThreadKey) async throws { try call(.dismiss(item.id)) }
    func approve(_ item: Item, in key: ThreadKey, allow: Bool) async throws { try call(.approve(item.id, allow)) }
    func keepDraft(_ text: String, for key: ThreadKey) { drafts[key] = text }
}

/// Counts what was slept, and sleeps none of it.
nonisolated private final class Slept: @unchecked Sendable {
    private let lock = NSLock()
    private var total = Duration.zero
    var duration: Duration { lock.withLock { total } }
    func sleep(_ duration: Duration) { lock.withLock { total += duration } }
}

@MainActor
struct NotificationActionTests {
    private let key = ThreadKey(host: "mac", thread: "a")
    private let question = item(
        #"{"id":"q1","threadId":"a","kind":"question","text":"Ship it?","state":"pending","request":{"id":"r1","question":true,"questions":[{"id":"one","question":"Ship it?"},{"id":"two","question":"When?"}]}}"#)
    private let approval = item(
        #"{"id":"p1","threadId":"a","kind":"approval","text":"rm -rf build","state":"pending","request":{"id":"r2","question":false}}"#)

    private static func item(_ json: String) -> Item {
        try! JSONCoding.decoder.decode(Item.self, from: Data(json.utf8))
    }

    private func handler(_ gate: FakeGate, _ notes: RecordedNotes, slept: Slept = Slept()) -> NotificationActionHandler {
        NotificationActionHandler(gate: gate, poster: notes, sleep: { slept.sleep($0) }, wait: .seconds(6), step: .milliseconds(100))
    }

    /// Each button goes to the store call it stands for, with the connections brought up first.
    @Test func eachActionGoesToItsCall() async {
        let gate = FakeGate()
        gate.items = [question, approval]
        let notes = RecordedNotes()
        let handler = handler(gate, notes)
        #expect(await handler.perform(.answer, key: key, item: "q1", text: "  Yes, ship  "))
        #expect(await handler.perform(.ignore, key: key, item: "q1", text: nil))
        #expect(await handler.perform(.allowOnce, key: key, item: "p1", text: nil))
        #expect(await handler.perform(.deny, key: key, item: "p1", text: nil))
        #expect(
            gate.calls == [
                .answer("q1", ["one": Answer(text: "Yes, ship"), "two": Answer(skipped: true)]),
                .dismiss("q1"), .approve("p1", true), .approve("p1", false),
            ])
        #expect(gate.connections == 4)
        #expect(notes.notes.isEmpty, "what was sent says nothing more")
        #expect(gate.drafts.isEmpty)
    }

    /// A question with no list of its own is answered under its own ID.
    @Test func aBareQuestionIsAnsweredUnderItsOwnID() {
        let bare = Item(id: "q9", threadId: "a", kind: .question, text: "Ship it?", state: .pending)
        #expect(NotificationActionHandler.answers(to: bare, with: "Yes") == ["q9": Answer(text: "Yes")])
    }

    /// The computer is waited for, a few seconds and no longer.
    @Test func theComputerIsWaitedForAFewSeconds() async {
        let slept = Slept()
        let gate = FakeGate()
        gate.items = [approval]
        gate.readyAfter = 20
        let notes = RecordedNotes()
        #expect(await handler(gate, notes, slept: slept).perform(.deny, key: key, item: "p1", text: nil))
        #expect(slept.duration == .seconds(2))
        #expect(gate.calls == [.approve("p1", false)])

        let never = FakeGate()
        never.items = [approval]
        never.readyAfter = nil
        let late = Slept()
        #expect(await handler(never, notes, slept: late).perform(.allowOnce, key: key, item: "p1", text: nil) == false)
        #expect(late.duration == .seconds(6))
        #expect(never.calls.isEmpty)
    }

    /// A reply that cannot be sent is kept as the thread's draft, and one notification says so.
    @Test func aReplyNotSentIsKeptAsTheThreadsDraft() async {
        for offline in [true, false] {
            let gate = FakeGate()
            gate.items = [question]
            if offline { gate.readyAfter = nil } else { gate.fails = true }
            let notes = RecordedNotes()
            #expect(await handler(gate, notes).perform(.answer, key: key, item: "q1", text: "Yes, ship") == false)
            #expect(gate.drafts == [key: "Yes, ship"])
            #expect(notes.notes.map(\.title) == ["Reply not sent"])
            #expect(notes.notes.first?.key == key)
            #expect(notes.notes.first?.notSent == true)
            #expect(notes.notes.first?.category == nil, "it offers no button to fail again")
        }
    }

    @Test func anApprovalNotSentSaysSoAndKeepsNoDraft() async {
        let gate = FakeGate()
        gate.items = [approval]
        gate.fails = true
        let notes = RecordedNotes()
        #expect(await handler(gate, notes).perform(.allowOnce, key: key, item: "p1", text: nil) == false)
        #expect(notes.notes.map(\.title) == ["Approval not sent"])
        #expect(gate.drafts.isEmpty)
    }

    /// What was typed for a question answered meanwhile is not thrown away; a button for a
    /// request settled meanwhile has nothing left to say.
    @Test func aRequestSettledMeanwhile() async {
        let gate = FakeGate()
        let notes = RecordedNotes()
        let handler = handler(gate, notes)
        #expect(await handler.perform(.deny, key: key, item: "p1", text: nil))
        #expect(await handler.perform(.ignore, key: key, item: "q1", text: nil))
        #expect(notes.notes.isEmpty)
        #expect(await handler.perform(.answer, key: key, item: "q1", text: "Yes") == false)
        #expect(gate.drafts == [key: "Yes"])
        #expect(gate.calls.isEmpty)
    }

    /// As in the thread: a request the phone holds only the start of can be denied, not allowed.
    @Test func aRequestShownInPartIsNotAllowed() async {
        var partial = approval
        partial.textBytes = 90_000
        let gate = FakeGate()
        gate.items = [partial]
        let notes = RecordedNotes()
        let handler = handler(gate, notes)
        #expect(await handler.perform(.allowOnce, key: key, item: "p1", text: nil) == false)
        #expect(gate.calls.isEmpty)
        #expect(notes.notes.map(\.title) == ["Approval not sent"])
        #expect(await handler.perform(.deny, key: key, item: "p1", text: nil))
        #expect(gate.calls == [.approve("p1", false)])
    }

    @Test func anEmptyAnswerSendsNothing() async {
        let gate = FakeGate()
        gate.items = [question]
        let notes = RecordedNotes()
        #expect(await handler(gate, notes).perform(.answer, key: key, item: "q1", text: "   "))
        #expect(gate.connections == 0)
        #expect(notes.notes.isEmpty)
    }

    /// A reply kept for a thread goes into its box, after what was typed there, and is
    /// forgotten only once the user is in the app.
    @Test func aKeptReplyGoesIntoTheThreadsBox() throws {
        let suite = "unsent-replies-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ThreadStore(relay: MultiRelay(), cacheDirectory: nil)
        store.editComposer(key).draft.text = "Earlier"
        UnsentReplies.keep("Yes, ship", for: key, in: defaults)
        UnsentReplies.restore(into: store, defaults: defaults, forget: false)
        UnsentReplies.restore(into: store, defaults: defaults, forget: false)
        #expect(store.editComposer(key).draft.text == "Earlier\nYes, ship", "it is put there once")
        #expect(UnsentReplies.all(in: defaults).count == 1)
        UnsentReplies.restore(into: store, defaults: defaults, forget: true)
        #expect(UnsentReplies.all(in: defaults).isEmpty)
        #expect(store.editComposer(key).draft.text == "Earlier\nYes, ship")
    }
}
