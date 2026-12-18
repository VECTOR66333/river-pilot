import RiverPilotKit
import SwiftUI

/// Controls shown on the header of a docked question or approval card:
/// collapse into the one-line pill, and step between requests when several wait.
struct DockedRequestChrome {
    let index: Int
    let count: Int
    let onStep: (Int) -> Void
    let onCollapse: () -> Void
}

/// Coordinates a thread's docked pending requests above the composer:
/// - Collapsed: a one-line warm-amber pill (`DockedRequestPill`) that frees
///   both the transcript and the composer.
/// - Expanded with keyboard focused on the composer:
///   - Single question: a compact answering bar (`DockedCompactAnswerBar`)
///     that keeps the prompt, any selected option, and an Options toggle in view.
///   - Approval or multi-question: tucks to the pill while typing a normal
///     message; tapping re-opens the full card.
/// - Expanded (idle composer): the full docked `QuestionCard` or `ApprovalCard`
///   with a collapse chevron and optional `‹ 1/N ›` stepper.
struct DockedRequestPanel: View {
    let selection: DockedSelection
    let hostId: String
    let store: ThreadStore
    @Binding var written: String
    let composerFocused: Bool
    var actionsDisabled = false
    let onClearWritten: (String) -> Void
    let onCollapse: () -> Void
    let onExpand: () -> Void
    let onStep: (Int) -> Void

    private var chrome: DockedRequestChrome {
        DockedRequestChrome(
            index: selection.index,
            count: selection.count,
            onStep: onStep,
            onCollapse: onCollapse
        )
    }

    private var selectedSingleOptions: [String] {
        guard let question = selection.current.singleQuestion else { return [] }
        let key = ThreadKey(host: hostId, thread: selection.current.threadId)
        return store.composers[key]?.answers[selection.current.id]?[question.id]?.selected ?? []
    }

    private var singleQuestionFailed: Bool {
        let key = ThreadKey(host: hostId, thread: selection.current.threadId)
        return store.composers[key]?.submission(for: selection.current.id).isQuestionFailed == true
    }

    var body: some View {
        Group {
            if selection.isCollapsed {
                DockedRequestPill(selection: selection, onExpand: onExpand)
            } else if composerFocused {
                if selection.current.singleQuestion != nil {
                    DockedCompactAnswerBar(
                        selection: selection,
                        selectedOptions: selectedSingleOptions,
                        failed: singleQuestionFailed,
                        chrome: chrome,
                        onShowOptions: onExpand
                    )
                } else {
                    DockedRequestPill(selection: selection, onExpand: onExpand)
                }
            } else if selection.current.kind == .question {
                // The card scrolls a long question itself and keeps Skip and Answer in view.
                QuestionCard(
                    item: selection.current,
                    hostId: hostId,
                    store: store,
                    placement: .docked,
                    written: $written,
                    onClearWritten: onClearWritten,
                    chrome: chrome,
                    actionsDisabled: actionsDisabled
                )
            } else {
                ApprovalCard(
                    item: selection.current,
                    hostId: hostId,
                    store: store,
                    placement: .docked,
                    chrome: chrome,
                    actionsDisabled: actionsDisabled
                )
            }
        }
    }
}

/// The one-line amber capsule shown above the composer when the decision panel
/// is collapsed. Tap or swipe up to expand.
struct DockedRequestPill: View {
    let selection: DockedSelection
    let onExpand: () -> Void

    private var fill: Color {
        Theme.Palette.card.mix(with: Theme.Palette.needsYou, by: 0.14)
    }

    private var preview: String {
        DockedRequests.previewText(for: selection.current)
    }

    private var accessibilityText: String {
        let noun: String
        if selection.count > 1 {
            noun = "\(selection.count) decisions waiting"
        } else if selection.current.kind == .approval {
            noun = "Approval waiting"
        } else {
            noun = "1 decision waiting"
        }
        return "\(noun): \(preview)"
    }

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 9) {
                StatusMark(mark: ThreadMark(status: .waiting, unread: false))
                Text(preview)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selection.count > 1 {
                    Text("\(selection.count)")
                        .font(.caption2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.Palette.needsYouInk)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(Theme.Palette.needsYou, in: Capsule())
                }
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.Palette.muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 16).onEnded { value in
                let dy = value.translation.height
                let dx = value.translation.width
                if dy < -24, abs(dy) > abs(dx) { onExpand() }
            }
        )
        .accessibilityLabel(accessibilityText)
        .accessibilityValue(selection.count > 1 ? "\(selection.count) waiting" : "")
        .accessibilityHint("Opens the decision panel")
        .accessibilityIdentifier("docked-request-pill")
    }
}

/// The heading row of a docked question or approval card: amber status mark,
/// title, optional `‹ 1/N ›` stepper, and collapse chevron. Tapping the title
/// area or swiping down on the header also collapses the card.
struct DockedRequestHeader: View {
    let title: String
    let chrome: DockedRequestChrome

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                StatusMark(mark: ThreadMark(status: .waiting, unread: false))
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: chrome.onCollapse)

            if chrome.count > 1 {
                DockedRequestStepper(index: chrome.index, count: chrome.count, onStep: chrome.onStep)
            }

            Button(action: chrome.onCollapse) {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(width: 30, height: 30)
                    .background(Theme.Palette.page.opacity(0.65), in: Circle())
                    .overlay(Circle().strokeBorder(Theme.Palette.border, lineWidth: 0.5))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Collapse decision panel")
            .accessibilityIdentifier("collapse-docked-request")
        }
        .frame(minHeight: 44)
        .simultaneousGesture(
            DragGesture(minimumDistance: 16).onEnded { value in
                let dy = value.translation.height
                let dx = value.translation.width
                if dy > 24, abs(dy) > abs(dx) { chrome.onCollapse() }
            }
        )
    }
}

/// Compact `‹ 1/N ›` capsule stepper shown in the docked header when multiple
/// requests wait in the same thread.
struct DockedRequestStepper: View {
    let index: Int
    let count: Int
    let onStep: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button { onStep(-1) } label: {
                Image(systemName: "chevron.left")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index <= 0)
            .foregroundStyle(index <= 0 ? Theme.Palette.muted.opacity(0.45) : Color.primary)
            .accessibilityLabel("Previous request")
            .accessibilityIdentifier("docked-request-prev")

            Text("\(index + 1)/\(count)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.Palette.muted)
                .padding(.horizontal, 1)
                .accessibilityIdentifier("docked-request-position")

            Button { onStep(1) } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 34, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index + 1 >= count)
            .foregroundStyle(index + 1 >= count ? Theme.Palette.muted.opacity(0.45) : Color.primary)
            .accessibilityLabel("Next request")
            .accessibilityIdentifier("docked-request-next")
        }
        .background {
            Capsule()
                .fill(Theme.Palette.page.opacity(0.65))
                .frame(height: 30)
                .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 0.5))
        }
    }
}

/// Compact reminder shown above the composer while typing a free-text answer
/// to an expanded single-question card, keeping the transcript visible even on
/// compact iPhones.
struct DockedCompactAnswerBar: View {
    let selection: DockedSelection
    let selectedOptions: [String]
    var failed = false
    let chrome: DockedRequestChrome
    let onShowOptions: () -> Void

    private var fill: Color {
        Theme.Palette.card.mix(with: Theme.Palette.needsYou, by: 0.14)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DockedRequestHeader(title: "Waiting on you", chrome: chrome)
            HStack(alignment: .center, spacing: 10) {
                Text(DockedRequests.previewText(for: selection.current))
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Options", action: onShowOptions)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(Theme.Palette.page.opacity(0.65), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("docked-show-options")
            }
            if !selectedOptions.isEmpty {
                Label(selectedOptions.joined(separator: " · "), systemImage: "checkmark")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Theme.Palette.page.opacity(0.65), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
            }
            if failed {
                Text("Your answer was not sent. Check the connection and try again.")
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.error)
            }
        }
        .padding(.top, 4)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .background(fill, in: Theme.shape(18))
        .overlay(Theme.shape(18).stroke(Theme.Palette.border, lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("docked-compact-answer")
    }
}
