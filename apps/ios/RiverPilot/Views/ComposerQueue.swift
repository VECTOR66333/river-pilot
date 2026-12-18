import RiverPilotKit
import SwiftUI

/// A message that waits for the turn to end, above the message box: what it
/// says, and Send now, Edit and Delete. What the phone asked for shows at
/// once; the computer's list settles it.
struct QueuedPill: View {
    let message: QueuedMessage
    let control: QueueControl
    /// The box is free to take the message's text.
    let canEdit: Bool
    let online: Bool
    let sendNow: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    /// Lets a message another device left held for editing wait for the turn again.
    let release: () -> Void

    private var editingHere: Bool { control.editing == message.id }
    private var sending: Bool { control.sendingNow.contains(message.id) || message.isSending }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: editingHere ? "pencil" : "clock")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.Palette.muted)
            VStack(alignment: .leading, spacing: 1) {
                Text(summary)
                    .font(.footnote)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if sending || (editingHere && control.saving) {
                ProgressView().controlSize(.small).padding(.trailing, 6)
            } else if editingHere {
                EmptyView()
            } else if message.isEditing {
                Button("Keep queued", action: release)
                    .font(.footnote.weight(.semibold))
                    .disabled(!online)
                    .accessibilityIdentifier("queued-release-\(message.id)")
            } else {
                Button("Send now", action: sendNow)
                    .font(.footnote.weight(.semibold))
                    .disabled(!online)
                    .accessibilityIdentifier("queued-send-now-\(message.id)")
                icon("pencil", label: "Edit queued message", action: edit)
                    .disabled(!online || !canEdit)
                    .accessibilityIdentifier("queued-edit-\(message.id)")
                icon("trash", label: "Delete queued message", action: delete)
                    .disabled(!online)
                    .accessibilityIdentifier("queued-delete-\(message.id)")
            }
        }
        .tint(Theme.Palette.accent)
        .buttonStyle(.plain)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minHeight: 44)
        .background(Theme.Palette.panel, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queued-\(message.id)")
    }

    private var summary: String {
        let text = message.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = message.attachments?.count ?? 0
        if text.isEmpty { return files == 1 ? "1 attachment" : "\(files) attachments" }
        return files == 0 ? text : "\(text) · \(files) attached"
    }

    private var note: String {
        if editingHere { return control.saving ? "Saving…" : "Editing in the message box" }
        if sending { return "Sending now…" }
        if message.isEditing { return "Held for editing" }
        return "Queued after this turn"
    }

    private func icon(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}

/// Why something asked of a queued message did not happen, beside the messages, until it is put away.
struct QueueNotice: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(Theme.Palette.error)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("queue-notice")
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("dismiss-queue-notice")
        }
        .padding(.horizontal, 6)
    }
}

/// Above the message box while it holds a queued message's text: says so, and ends the edit unsaved.
struct QueuedEditBar: View {
    let saving: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil").font(.caption.weight(.semibold))
            Text("Editing a queued message").font(.footnote.weight(.medium))
            Spacer(minLength: 0)
            Button("Cancel", action: cancel)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.plain)
                .disabled(saving)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
                .accessibilityIdentifier("cancel-queued-edit")
        }
        .foregroundStyle(Theme.Palette.muted)
        .padding(.horizontal, 8)
    }
}

/// The jump controls over the conversation's foot: to where the newest reply starts, and to the latest.
struct JumpControls: View {
    let showsNewReply: Bool
    let toNewReply: () -> Void
    let toLatest: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if showsNewReply {
                Button(action: toNewReply) {
                    Label("Jump to new reply", systemImage: "arrow.up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Theme.Palette.panel, in: Capsule())
                        .overlay(Capsule().stroke(Theme.Palette.border, lineWidth: 1))
                        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                        .frame(height: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Scrolls to where the newest reply starts")
                .accessibilityIdentifier("jump-to-new-reply")
                .transition(.scale.combined(with: .opacity))
            }
            Button(action: toLatest) {
                Image(systemName: "arrow.down")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Theme.Palette.panel, in: Circle())
                    .overlay(Circle().stroke(Theme.Palette.border, lineWidth: 1))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Jump to the latest")
            .accessibilityIdentifier("jump-to-latest")
        }
    }
}
