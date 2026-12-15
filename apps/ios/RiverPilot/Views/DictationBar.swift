import AVFoundation
import SwiftUI

/// Keep the gesture target in place through touch-down, changes of thread status,
/// and release. Stop belongs to the thread; it never controls the microphone.
struct DictationBar<Entry: View, Stop: View, Submit: View>: View {
    let destination: Dictation.Destination
    let generation: Int
    let requestID: String?
    let expanded: Bool
    @ViewBuilder let entry: () -> Entry
    @ViewBuilder let stop: () -> Stop
    @ViewBuilder let submit: () -> Submit
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var direction
    @Environment(Dictation.self) private var voice
    @State private var press: MicPress.Touch?
    @State private var showedMic = false

    var body: some View {
        let active = voice.phase != .idle
        let cancelling = press?.cancelling == true
        VStack(alignment: .leading, spacing: 0) {
            if active || voice.problem != nil {
                HStack {
                    DictationPreview(voice: voice, holding: press != nil, cancelling: cancelling)
                        .padding(.leading, 12)
                    if active {
                        Spacer(minLength: 0)
                        Button { voice.cancel() } label: {
                            Image(systemName: "xmark").frame(width: 40, height: 40).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("cancel-dictation")
                        .accessibilityLabel("Cancel dictation")
                    }
                }
                .padding(.top, 5)
                .padding(.trailing, 5)
            }
            ComposerLayout(expanded: expanded) {
                entry()
                HStack(spacing: 4) {
                    stop()
                    microphone(active: active)
                    // Done never occupies the Send target, even for a double tap.
                    submit().disabled(active).opacity(active ? 0.4 : 1)
                }
                .layoutValue(key: ComposerSlotKey.self, value: .trailing)
            }
        }
        .sensoryFeedback(.impact, trigger: voice.phase) { before, next in
            if case .recording = next { return true }
            if case .recording = before { return true }
            return false
        }
        .sensoryFeedback(.selection, trigger: cancelling)
        .task(id: scenePhase) {
            if scenePhase == .active { await voice.checkSupport() }
        }
        .onChange(of: scenePhase) { voice.sceneChanged(to: scenePhase) }
        .onChange(of: destination.text.wrappedValue) { voice.problem = nil }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                voice.interrupt()
            }
        }
        .onChange(of: generation) { voice.interrupt() }
        .onChange(of: requestID) { voice.interrupt() }
        .onDisappear { voice.cancel() }
    }

    @ViewBuilder
    private func microphone(active: Bool) -> some View {
        if voice.supported == true || active {
            Image(systemName: active ? "checkmark" : "mic.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(active ? Theme.Palette.page : Color.primary)
                .frame(width: 40, height: 40)
                .background(active ? Theme.Palette.accent : Color.clear, in: Circle())
                .opacity(active && !voice.phase.canFinish ? 0.4 : 1)
                .contentShape(Circle())
                .gesture(MicPress(voice: voice, destination: destination, press: $press, direction: direction))
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityHidden(active && !voice.phase.canFinish)
                .accessibilityLabel(active ? "Finish dictation" : "Dictate message")
                .accessibilityHint(active ? "Adds words to your draft" : "Tap to start, or hold to dictate and slide to cancel.")
                .accessibilityIdentifier(active ? "finish-dictation" : "mic")
                .accessibilityAction {
                    if voice.phase.canFinish { voice.finish() } else if !active { voice.start(destination) }
                }
                .onAppear { showedMic = true }
        } else if voice.supported == nil || showedMic {
            // Never put Stop under a second tap if the language becomes unavailable.
            Color.clear.frame(width: 40, height: 40).allowsHitTesting(false)
        }
    }
}

private struct MicPress: UIGestureRecognizerRepresentable {
    struct Touch {
        let x: CGFloat
        let time = ContinuousClock.now
        var cancelling = false
    }

    let voice: Dictation
    let destination: Dictation.Destination
    @Binding var press: Touch?
    let direction: LayoutDirection

    // Let UIKit identify multi-taps. A double tap on Done must not reopen the
    // mic if the final transcription arrives between the two touches.
    final class Gesture: UILongPressGestureRecognizer {
        var repeated = false

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            repeated = (touches.first?.tapCount ?? 1) > 1
            super.touchesBegan(touches, with: event)
        }
    }

    func makeUIGestureRecognizer(context: Context) -> Gesture {
        let gesture = Gesture()
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = .greatestFiniteMagnitude
        return gesture
    }

    func handleUIGestureRecognizerAction(_ gesture: Gesture, context: Context) {
        let x = gesture.location(in: nil).x * (direction == .rightToLeft ? -1 : 1)
        switch gesture.state {
        case .began:
            if voice.phase.canFinish { return voice.finish() }
            guard voice.phase == .idle, !gesture.repeated else { return }
            press = Touch(x: x)
            voice.start(destination)
        case .changed:
            guard let press else { return }
            let leading = x < press.x - 64
            if leading != press.cancelling { self.press?.cancelling = leading }
        case .ended:
            guard let press else { return }
            self.press = nil
            if press.cancelling || x < press.x - 64 { voice.cancel() }
            else if press.time.duration(to: .now) >= .milliseconds(300) { voice.finish() }
        case .cancelled, .failed:
            press = nil
            voice.touchCancelled()
        default: break
        }
    }
}

private struct DictationPreview: View {
    let voice: Dictation
    let holding: Bool
    let cancelling: Bool
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        HStack(spacing: 8) {
            if cancelling {
                Text("Release to cancel").foregroundStyle(Theme.Palette.error)
            } else {
                switch voice.phase {
                case .idle:
                    Text(voice.problem ?? "").foregroundStyle(Theme.Palette.error)
                        .accessibilityIdentifier("dictation-problem")
                case .starting, .prompting: Text("Starting…")
                case .transcribing: Text("Transcribing…")
                case .recording(let start):
                    RecordingDot(voice: voice)
                    Text(start, style: .timer).monospacedDigit().fixedSize()
                    if voice.partial.isEmpty {
                        if holding { Text(direction == .rightToLeft ? "Slide right to cancel" : "Slide left to cancel") }
                        else { Text("Listening…") }
                    }
                case .review: Text("Recording ended").layoutPriority(1)
                }
                if !voice.partial.isEmpty {
                    Text(voice.partial).lineLimit(1).truncationMode(.head)
                        .accessibilityIdentifier("dictation-preview")
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.Palette.muted)
    }
}

/// Only this fixed-size view observes the audio samples. No timer or meter
/// changes the layout of the composer or invalidates the transcript.
private struct RecordingDot: View {
    let voice: Dictation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle().fill(Theme.Palette.error)
            .frame(width: 8, height: 8)
            .scaleEffect(reduceMotion ? 1 : 1 + voice.level)
            .animation(reduceMotion ? nil : .linear(duration: 0.09), value: voice.level)
            .frame(width: 16, height: 16)
            .accessibilityLabel("Recording")
    }
}
