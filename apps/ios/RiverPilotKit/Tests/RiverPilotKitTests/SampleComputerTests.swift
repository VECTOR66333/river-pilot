import Foundation
import Testing

@testable import RiverPilotKit

/// The sample computer against the real store: it lists its threads and
/// answers what the user does, with no network.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SampleComputerTests {
    private let host = SampleComputer.hostId

    private func store() async throws -> ThreadStore {
        let computer = SampleComputer(name: "Sample computer", replyDelay: .milliseconds(20))
        let wss = try #require(computer.pairing.wss)
        let opener = try DirectOpener(url: wss.url, transport: computer.opener, key: SoftwareDeviceKey(), pin: wss.pin)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        store.start()
        try #require(await eventually { store.host(host)?.syncGeneration == 1 })
        return store
    }

    private func key(_ thread: String) -> ThreadKey { ThreadKey(host: host, thread: thread) }

    private func status(_ thread: String, in store: ThreadStore) -> ThreadStatus? {
        store.host(host)?.snapshot?.threads.first { $0.id == thread }?.status
    }

    @Test func listsThreadsDocsAndPullRequests() async throws {
        let store = try await store()
        defer { store.stop() }
        let snapshot = try #require(store.host(host)?.snapshot)
        let live = snapshot.threads.filter { $0.placement != .retired }
        #expect(live.count == 7)
        #expect(snapshot.threads.count > live.count, "the sample has a Retired archive to show")
        #expect(Set(QuestionInbox.rows(hosts: store.hosts).map(\.item.kind)) == [.question, .approval])
        for thread in live {
            store.ensureTranscript(key(thread.id))
            #expect(await eventually { !store.transcript(key(thread.id)).items.isEmpty })
        }
        #expect(try await store.dashboard(host: host).prs.count == 3)
        #expect(try await store.models(host: host).models.count == 2)
        for (list, one, field, count) in [("plans", "plan", "plans", 4), ("read_brief", "read_brief", "briefs", 3)] {
            let documents = try #require(try await store.call(host: host, list)[field]?.arrayValue)
            #expect(documents.count == count)
            for document in documents {
                let whole = try await store.call(host: host, one, args: ["id": document["id"] ?? .null])
                #expect(whole["text"]?.stringValue?.isEmpty == false)
            }
        }
    }

    /// The thread's menu works in the sample: it renames a thread and moves it to the backlog.
    @Test func aThreadIsRenamedAndMoved() async throws {
        let store = try await store()
        defer { store.stop() }
        let notes = key(SampleContent.artwork)
        #expect(store.host(host)?.snapshot?.capabilities?.titleEdits == true)
        #expect(await store.act(host: host, .setTitle(threadId: SampleContent.artwork, title: "  Notes for Friday  ")))
        #expect(await eventually { store.host(host)?.thread(SampleContent.artwork)?.title == "Notes for Friday" })
        #expect(await store.act(host: host, .setTitle(threadId: SampleContent.artwork, title: " ")) == false, "a thread keeps a title")

        let move = try #require(store.placementEdits[notes]?.first { $0.to == .backlog })
        try await store.applyPlacement(move)
        #expect(await eventually { store.host(host)?.thread(SampleContent.artwork)?.placement == .backlog })
        #expect(store.placementEdits[notes]?.map(\.to).contains(.active) == true, "it can be moved back")
    }

    @Test func aSendIsShownAndAnswered() async throws {
        let store = try await store()
        defer { store.stop() }
        let notes = key(SampleContent.artwork)
        store.ensureTranscript(notes)
        try #require(await eventually { store.transcript(notes).loaded })
        await store.send(host: host, threadId: SampleContent.artwork, prompt: "Add the eval scores.", request: "sample-send").value
        #expect(await eventually {
            let items = store.transcript(notes).items
            return items.contains { $0.id == "sample-send" && $0.kind == .user } && items.last?.kind == .assistant && items.count == 4
        })
        #expect(await eventually { status(SampleContent.artwork, in: store) == .idle })
    }

    @Test func answeringAndApprovingLeaveNothingWaiting() async throws {
        let store = try await store()
        defer { store.stop() }
        try await store.answer(
            host: host, threadId: SampleContent.captain, id: SampleContent.hitsQuestion,
            answers: [SampleContent.hitsQuestion: Answer(selected: ["Three hits"])])
        #expect(await store.act(host: host, .approve(threadId: SampleContent.uploads, request: SampleContent.uploadsApproval, allow: true)))
        #expect(await eventually { QuestionInbox.rows(hosts: store.hosts).isEmpty })
        #expect(await eventually {
            status(SampleContent.captain, in: store) == .idle && status(SampleContent.uploads, in: store) == .idle
        })
    }

    @Test func stopEndsTheToolAndDropsALateAnswer() async throws {
        var sample = SampleHost(now: Date())
        let action: JSONValue = ["action": "send", "id": .string(SampleContent.music), "request": "r", "prompt": "Faster"]
        let later = try #require(try sample.answer("act", ["action": action]).later)
        _ = try sample.answer("act", ["action": ["action": "stop", "id": .string(SampleContent.music)]])
        #expect(sample.finish(later).isEmpty)
        let snapshot = try sample.answer("snapshot", [:]).result.decode(Snapshot.self)
        #expect(snapshot.threads.first { $0.id == SampleContent.music }?.status == .idle)
        #expect(!snapshot.items.contains { $0.threadId == SampleContent.music })
    }

    @Test func aNewThreadStartsAndAnswers() async throws {
        let store = try await store()
        defer { store.stop() }
        let id = "5a000000-0000-4000-8000-0000000000ff"
        let started = try await store.startThread(host: host, id: id, request: "first", prompt: "Plot the loss curve")
        store.ensureTranscript(started)
        #expect(await eventually { store.transcript(started).items.last?.kind == .assistant })
        #expect(store.host(host)?.snapshot?.threads.contains { $0.id == id && $0.title == "Plot the loss curve" } == true)
    }

    /// Coming back to the app opens a new connection to the same computer.
    @Test func aNewConnectionKeepsWhatTheUserDid() async throws {
        let computer = SampleComputer(name: "Sample computer")
        func connect() async throws -> any RiverPilotConnection {
            let wss = try #require(computer.pairing.wss)
            let connection = try await DirectOpener(url: wss.url, transport: computer.opener, key: SoftwareDeviceKey(), pin: wss.pin).connect()
            _ = try await connection.receive()
            return connection
        }
        func call(_ name: String, _ args: JSONValue, on connection: any RiverPilotConnection) async throws -> JSONValue {
            let frame = ClientCall(host: host, id: 1, call: name, args: args)
            try await connection.send(String(decoding: JSONCoding.encoder.encode(frame), as: UTF8.self))
            while true {
                let answer = try JSONCoding.decoder.decode(JSONValue.self, from: Data(try await connection.receive().utf8))
                if let result = answer["result"] { return result }
            }
        }
        let first = try await connect()
        _ = try await call("act", ["action": Action.stop(threadId: SampleContent.music).json], on: first)
        first.close()
        let snapshot = try await call("snapshot", [:], on: try await connect()).decode(Snapshot.self)
        #expect(snapshot.threads.first { $0.id == SampleContent.music }?.status == .idle)
    }
}
