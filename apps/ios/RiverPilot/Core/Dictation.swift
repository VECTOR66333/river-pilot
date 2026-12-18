import AVFoundation
import Accelerate
import Speech
import SwiftUI

nonisolated enum SpeechEvent: Sendable {
    case prompting, recording, level(CGFloat), partial(String), final(String), failed(String), unsupported, interrupted

    static let denied = Self.failed("Allow Speech Recognition and Microphone access in Settings to dictate.")
}

nonisolated protocol SpeechInput: Actor {
    var supported: Bool { get }
    func start(_ id: UUID, emit: @escaping @Sendable (SpeechEvent) -> Void) async
    func end(_ id: UUID, cancel: Bool)
}

@Observable
final class Dictation {
    enum Phase: Equatable {
        case idle, starting, prompting, recording(Date), transcribing, review

        var canFinish: Bool {
            switch self {
            case .recording, .review: true
            default: false
            }
        }
    }

    struct Destination {
        let text: Binding<String>
        let isCurrent: @MainActor () -> Bool
    }

    private(set) var phase = Phase.idle
    private(set) var supported: Bool?
    private(set) var partial = ""
    private(set) var level: CGFloat = 0
    var problem: String?
    private let input: any SpeechInput
    private var session: UUID?
    private var startup: Task<Void, Never>?
    private var draft: Destination?
    /// Called as dictation starts, for usage analytics.
    @ObservationIgnored var onStart: (() -> Void)?

    init(input: any SpeechInput = Microphone.shared) {
        #if DEBUG && targetEnvironment(simulator)
            if CommandLine.arguments.contains("-dictation-test") {
                self.input = SimulatedSpeech()
                return
            }
        #endif
        self.input = input
    }

    func checkSupport() async {
        supported = await input.supported
    }

    func start(_ destination: Destination) {
        guard supported == true, phase == .idle else { return }
        onStart?()
        let id = UUID()
        session = id
        draft = destination
        problem = nil
        phase = .starting
        startup = Task { [weak self, input] in
            await input.start(id) { [weak self] event in
                DispatchQueue.main.async { self?.receive(event, for: id) }
            }
        }
    }

    /// The system permission sheet can take the initial touch before finger-up.
    /// A background transition or an explicit Cancel still cancels unconditionally.
    func touchCancelled() {
        if phase != .prompting { cancel() }
    }

    func sceneChanged(to scene: ScenePhase) {
        if scene == .background || (scene == .inactive && phase != .prompting) { interrupt() }
    }

    func interrupt() {
        guard session != nil else { return }
        problem = "Dictation stopped. No words were added."
        cancel()
    }

    func finish() {
        guard let session else { return }
        switch phase {
        case .starting, .prompting: cancel()
        case .recording:
            phase = .transcribing
            Task { [input] in await input.end(session, cancel: false) }
        case .review: append(partial)
        case .transcribing, .idle: break
        }
    }

    func cancel() {
        guard let session else { return }
        self.session = nil
        draft = nil
        startup?.cancel()
        startup = nil
        phase = .idle
        partial = ""
        level = 0
        Task { [input] in await input.end(session, cancel: true) }
    }

    private func receive(_ event: SpeechEvent, for id: UUID) {
        guard session == id, phase != .review else { return }
        switch event {
        case .prompting: phase = .prompting
        case .recording: phase = .recording(.now)
        case .level(let value):
            if case .recording = phase { level = value }
        case .partial(let text): partial = text
        case .final(let text):
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if words.isEmpty {
                cancel()
            } else if phase == .transcribing {
                append(words)
            } else {
                // Speech can end while the finger is still down. Keep Cancel available until Done or release.
                phase = .review
                partial = words
                Task { [input] in await input.end(id, cancel: true) }
            }
        case .unsupported:
            supported = false
            cancel()
        case .failed(let message):
            problem = message
            cancel()
        case .interrupted: interrupt()
        }
    }

    private func append(_ words: String) {
        // A host update can beat SwiftUI's onChange for the docked question.
        guard let draft, draft.isCurrent() else { return interrupt() }
        let typed = draft.text.wrappedValue
        let space = typed.last.map { !$0.isWhitespace } ?? false
        draft.text.wrappedValue = typed + (space ? " " : "") + words
        cancel()
    }
}

/// One owner of the app's audio session. Neither requesting permission nor bringing up
/// or tearing down the microphone runs on the main actor.
private actor Microphone: SpeechInput {
    static let shared = Microphone()
    var supported: Bool { SFSpeechRecognizer(locale: .current)?.supportsOnDeviceRecognition == true }

    private var session: UUID?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var previousCategory: AVAudioSession.Category?
    private var observer: NSObjectProtocol?

    @MainActor private static func foreground() async -> Bool {
        // Permission callbacks can beat the dismissal of the system sheet.
        if UIApplication.shared.applicationState == .inactive {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { break }
        }
        return UIApplication.shared.applicationState == .active && !Task.isCancelled
    }

    func start(_ id: UUID, emit: @escaping @Sendable (SpeechEvent) -> Void) async {
        guard !Task.isCancelled else { return }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined || AVAudioApplication.shared.recordPermission == .undetermined {
            emit(.prompting)
        }
        let allowed = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status == .authorized) }
        }
        guard !Task.isCancelled else { return }
        guard await Self.foreground() else { return emit(.interrupted) }
        guard allowed, await AVAudioApplication.requestRecordPermission() else {
            return emit(.denied)
        }
        guard await Self.foreground() else { return emit(.interrupted) }
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.supportsOnDeviceRecognition else {
            return emit(.unsupported)
        }
        guard recognizer.isAvailable else { return emit(.failed("Dictation is unavailable. Try again later.")) }

        guard !Task.isCancelled else { return }
        if let session { end(session, cancel: true) }
        session = id
        let audio = AVAudioSession.sharedInstance()
        previousCategory = audio.category
        do {
            try audio.setCategory(.record, mode: .measurement)
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audio.setActive(true)
            let engine = AVAudioEngine()
            self.engine = engine
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw CocoaError(.featureUnsupported) }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            request.taskHint = .dictation
            self.request = request
            Self.tap(input, format: format, request: request, emit: emit)
            engine.prepare()
            try Task.checkCancellation()
            try engine.start()
            emit(.recording)
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                emit(.interrupted)
            }
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            recognizer.queue = queue
            recognition = recognizer.recognitionTask(with: request) { @Sendable result, error in
                if let result, result.isFinal { emit(.final(result.bestTranscription.formattedString)) }
                else if error != nil { emit(.failed("Couldn’t transcribe that. Try again.")) }
                else if let result { emit(.partial(result.bestTranscription.formattedString)) }
            }
        } catch {
            end(id, cancel: true)
            emit(.failed("Couldn’t start the microphone. Try again."))
        }
    }

    // The audio tap runs on its own thread, not the actor's executor. Feed Speech
    // directly; only the level and transcript changes travel to the UI.
    private nonisolated static func tap(
        _ input: AVAudioInputNode, format: AVAudioFormat, request: SFSpeechAudioBufferRecognitionRequest,
        emit: @escaping @Sendable (SpeechEvent) -> Void
    ) {
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            request.append(buffer)
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let rms = vDSP.rootMeanSquare(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            emit(.level(min(1, CGFloat(sqrt(rms)) * 3)))
        }
    }

    func end(_ id: UUID, cancel: Bool) {
        guard id == session else { return }
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        if let engine {
            engine.stop()
            if let request {
                engine.inputNode.removeTap(onBus: 0)
                request.endAudio()
            }
            self.engine = nil
        }
        if cancel {
            recognition?.cancel()
            recognition = nil
            request = nil
            session = nil
        }
        if let previousCategory {
            let audio = AVAudioSession.sharedInstance()
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(false)
            try? audio.setCategory(previousCategory)
            self.previousCategory = nil
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
    private actor SimulatedSpeech: SpeechInput {
        let supported = !CommandLine.arguments.contains("-dictation-unsupported")
        private var session: UUID?
        private var emit: (@Sendable (SpeechEvent) -> Void)?

        func start(_ id: UUID, emit: @escaping @Sendable (SpeechEvent) -> Void) {
            if CommandLine.arguments.contains("-dictation-denied") { return emit(.denied) }
            if CommandLine.arguments.contains("-dictation-rejected") { return emit(.unsupported) }
            session = id
            self.emit = emit
            emit(.recording)
            emit(.level(0.7))
            emit(.partial("live words"))
        }

        func end(_ id: UUID, cancel: Bool) {
            guard session == id else { return }
            if !cancel { emit?(.final("dictated words")) }
            emit = nil
        }
    }
#endif
