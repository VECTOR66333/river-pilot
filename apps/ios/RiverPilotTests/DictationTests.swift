import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

private actor Input: SpeechInput {
    typealias Emit = @Sendable (SpeechEvent) -> Void
    let starts = AsyncStream.makeStream(of: Emit.self)
    let ends = AsyncStream.makeStream(of: Bool.self)
    let supported: Bool

    init(supported: Bool = true) { self.supported = supported }

    func start(_ id: UUID, emit: @escaping Emit) { starts.continuation.yield(emit) }
    func end(_ id: UUID, cancel: Bool) { ends.continuation.yield(cancel) }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DictationTests {

    @MainActor
    private final class Box {
        var draft = ComposerDraft(text: "typed")
        var question: String?
        var destination: Dictation.Destination {
            let text = Binding(get: { self.draft }, set: { self.draft = $0 }).text(for: draft.generation)
            return Dictation.Destination(text: text) { [question] in self.question == question }
        }
    }

    private let box = Box()
    private let input = Input()

    private func start(_ voice: Dictation) async throws -> Input.Emit {
        await voice.checkSupport()
        voice.start(box.destination)
        #expect(voice.phase == .starting)
        return try #require(await input.starts.stream.first { @Sendable _ in true })
    }

    /// Each event enqueues a main-queue update. Wait for those updates, not a timer.
    private func flush() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func partialsStayLocalUntilDoneAndOnlyFinalWordsJoinTheCurrentDraft() async throws {
        let voice = Dictation(input: input)
        let emit = try await start(voice)
        emit(.recording)
        emit(.level(0.5))
        emit(.partial("first"))
        emit(.partial("revised"))
        await flush()
        #expect(voice.phase.canFinish)
        #expect(voice.level == 0.5 && voice.partial == "revised")
        #expect(box.draft.text == "typed")
        let file = Attachment(path: "file", name: "recipe", mediaType: "text/plain")
        box.draft.attachments.append(file)
        voice.finish()
        #expect(voice.phase == .transcribing)
        #expect(await input.ends.stream.first { @Sendable _ in true } == false)
        box.draft.text += " while waiting"
        emit(.final("  final words \n"))
        emit(.final("duplicate"))
        await flush()
        #expect(voice.phase == .idle && voice.level == 0 && voice.partial.isEmpty)
        #expect(box.draft == ComposerDraft(text: "typed while waiting final words", attachments: [file]))
    }

    @Test func systemPromptCanTakeTheTouchButBackgroundCancellationWins() async throws {
        let voice = Dictation(input: input)
        let emit = try await start(voice)
        emit(.prompting)
        await flush()
        voice.touchCancelled()
        voice.sceneChanged(to: .inactive)
        #expect(voice.phase == .prompting && !voice.phase.canFinish)
        emit(.recording)
        await flush()
        #expect(voice.phase.canFinish)
        voice.sceneChanged(to: .inactive)
        #expect(voice.phase == .idle && voice.problem != nil)
        let next = try await start(voice)
        #expect(voice.problem == nil)
        next(.prompting)
        await flush()
        voice.sceneChanged(to: .background)
        next(.recording)
        next(.final("abandoned"))
        await flush()
        #expect(voice.phase == .idle && box.draft.text == "typed")
    }

    @Test func cancellationDuringStartupAndFinalizationRejectsLateEvents() async throws {
        let voice = Dictation(input: input)
        let abandoned = try await start(voice)
        voice.cancel()
        #expect(await input.ends.stream.first { @Sendable _ in true } == true)
        let emit = try await start(voice)
        abandoned(.recording)
        abandoned(.failed("stale"))
        await flush()
        #expect(voice.phase == .starting && voice.problem == nil)
        emit(.recording)
        await flush()
        voice.finish()
        voice.cancel()
        let next = try await start(voice)
        emit(.partial("old"))
        emit(.final("old"))
        await flush()
        #expect(voice.phase == .starting && voice.partial.isEmpty)
        next(.failed("permission denied"))
        await flush()
        #expect(voice.phase == .idle && voice.problem != nil && box.draft.text == "typed")
    }

    @Test func unsupportedNeverStartsAndSilenceOrInterruptionKeepsTyping() async throws {
        let unavailable = Dictation(input: Input(supported: false))
        #expect(unavailable.supported == nil)
        await unavailable.checkSupport()
        unavailable.start(box.destination)
        #expect(unavailable.supported == false && unavailable.phase == .idle)
        let voice = Dictation(input: input)
        for event in [SpeechEvent.final(" \n"), .interrupted, .failed("microphone"), .unsupported] {
            let emit = try await start(voice)
            emit(.recording)
            emit(.partial("not final"))
            emit(event)
            await flush()
            #expect(voice.phase == .idle && voice.partial.isEmpty && box.draft.text == "typed")
        }
        #expect(voice.supported == false)
    }

    @Test func newQuestionBeforeFinalCallbackRejectsWordsEvenBeforeTheViewUpdates() async throws {
        let voice = Dictation(input: input)
        box.question = "first"
        let emit = try await start(voice)
        emit(.recording)
        await flush()
        voice.finish()
        let generation = box.draft.generation
        box.question = "second"
        emit(.final("for the first question"))
        await flush()
        #expect(box.draft.generation == generation && box.draft.text == "typed")
        #expect(voice.phase == .idle && voice.problem != nil)
    }

    @Test func speechEndingBeforeReleaseCanStillBeCancelledAndCannotReplaceAnotherAnswer() async throws {
        let voice = Dictation(input: input)
        let emit = try await start(voice)
        emit(.recording)
        emit(.final("early"))
        await flush()
        #expect(voice.phase == .review && box.draft.text == "typed")
        voice.cancel()
        let second = try await start(voice)
        second(.recording)
        await flush()
        voice.finish()
        let cleared = box.draft.clearIfUnchanged(matchingTrimmed: "typed")
        #expect(cleared)
        box.draft.text = "another answer"
        second(.final("stale"))
        await flush()
        #expect(box.draft.text == "another answer")
    }

    @Test func collapseExpandAndSteppingDuringTranscriptionRejectStaleWords() async throws {
        let q1JSON: JSONValue = [
            "id": "q1", "threadId": "t", "kind": "question", "text": "First?", "state": "pending",
            "at": "2026-12-16T10:00:00Z",
            "request": ["id": "q1", "question": true, "questions": [["id": "q1", "question": "First?", "options": ["A"]]]],
        ]
        let q2JSON: JSONValue = [
            "id": "q2", "threadId": "t", "kind": "question", "text": "Second?", "state": "pending",
            "at": "2026-12-16T10:01:00Z",
            "request": ["id": "q2", "question": true, "questions": [["id": "q2", "question": "Second?", "options": ["B"]]]],
        ]
        let q1: Item = try q1JSON.decode()
        let q2: Item = try q2JSON.decode()
        let pending = [q1, q2]
        let model = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(),
            transportKeys: InMemoryTransportKeyStore(), removals: InMemoryPendingRemovalStore())
        let session = model.store.editComposer(ThreadKey(host: "h", thread: "t"))

        func destination() -> Dictation.Destination {
            let resolved = DockedRequests.resolve(
                pending: pending,
                selectedID: session.selectedDockedRequestID,
                isCollapsed: session.isDockedCollapsed
            )
            let target = resolved?.composerTarget
            let answerID: String? = target?.singleQuestion == nil ? nil : target?.id
            let questionID = target?.singleQuestion?.id
            let binding: Binding<ComposerDraft> = if let answerID {
                Binding(
                    get: { session.questionDraft(for: answerID) },
                    set: { session.setQuestionDraft($0, for: answerID) }
                )
            } else {
                Binding(get: { session.draft }, set: { session.draft = $0 })
            }
            let gen = binding.wrappedValue.generation
            return Dictation.Destination(text: binding.text(for: gen)) {
                let live = DockedRequests.resolve(
                    pending: pending,
                    selectedID: session.selectedDockedRequestID,
                    isCollapsed: session.isDockedCollapsed
                )?.composerTarget
                guard let current = live?.singleQuestion else { return answerID == nil }
                return live?.id == answerID && current.id == questionID
            }
        }

        let voice = Dictation(input: input)
        await voice.checkSupport()

        // 1. Collapsing during transcription rejects words meant for q1.
        voice.start(destination())
        let emit1 = try #require(await input.starts.stream.first { @Sendable _ in true })
        emit1(.recording)
        await flush()
        voice.finish()
        session.isDockedCollapsed = true
        emit1(.final("meant for q1"))
        await flush()
        #expect(session.questionDraft(for: "q1").text.isEmpty && session.draft.text.isEmpty)
        #expect(voice.problem != nil)

        // 2. Expanding during normal-message transcription rejects words meant for chat.
        voice.start(destination())
        let emit2 = try #require(await input.starts.stream.first { @Sendable _ in true })
        emit2(.recording)
        await flush()
        voice.finish()
        session.isDockedCollapsed = false
        emit2(.final("meant for chat"))
        await flush()
        #expect(session.draft.text.isEmpty && session.questionDraft(for: "q1").text.isEmpty)
        #expect(voice.problem != nil)

        // 3. Stepping q1 -> q2 during transcription rejects words meant for q1.
        voice.start(destination())
        let emit3 = try #require(await input.starts.stream.first { @Sendable _ in true })
        emit3(.recording)
        await flush()
        voice.finish()
        session.selectedDockedRequestID = "q2"
        emit3(.final("still for q1"))
        await flush()
        #expect(session.questionDraft(for: "q1").text.isEmpty && session.questionDraft(for: "q2").text.isEmpty)
        #expect(voice.problem != nil)
    }
}
