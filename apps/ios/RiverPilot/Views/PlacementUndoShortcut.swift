import RiverPilotKit
import SwiftUI

/// Lives with the shell, not the bar. Both hardware Undo and the history
/// deadline keep working when Threads isn't the selected tab or is pushed over.
struct PlacementUndoShortcut: View {
    let store: ThreadStore
    @State private var editing = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let history = store.placementUndo
        let deadline = history.nextDeadline
        Color.clear
            .overlay {
                if !editing, history.latest != nil {
                    Button("Undo thread move") {
                        // Check again at dispatch, including during a focus handoff.
                        if !Self.editingText { store.undoLatestPlacement() }
                    }
                    .keyboardShortcut("z", modifiers: .command)
                }
            }
            .frame(width: 0, height: 0)
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // Withdraw the shortcut itself. No fall-through from an empty
            // editor, a composing IME or an exhausted text Undo stack.
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { _ in editing = true }
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { _ in editing = true }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in editing = false }
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) { _ in editing = false }
            .onChange(of: phase, initial: true) {
                if phase == .active {
                    editing = Self.editingText
                    history.expire()
                }
            }
            .task(id: deadline) {
                guard let deadline else { return }
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                history.expire()
            }
    }

    static var editingText: Bool {
        let probe = EditingProbe()
        UIApplication.shared.sendAction(#selector(UIResponder.checkPlacementFocus(_:)), to: nil, from: probe, for: nil)
        return probe.editing
    }

    static func editingText(in responder: UIResponder) -> Bool {
        var candidate: UIResponder? = responder
        while let current = candidate {
            if current is any UIKeyInput { return true }
            candidate = current.next
        }
        return false
    }
}

@MainActor
private final class EditingProbe: NSObject {
    var editing = false
}

extension UIResponder {
    @objc fileprivate func checkPlacementFocus(_ probe: EditingProbe) {
        probe.editing = PlacementUndoShortcut.editingText(in: self)
    }
}
