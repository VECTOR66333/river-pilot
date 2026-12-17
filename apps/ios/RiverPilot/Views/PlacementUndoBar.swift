import RiverPilotKit
import SwiftUI

/// A sibling of the list, never an overlay on its rows or the dock.
struct PlacementUndoBar: View {
    let store: ThreadStore
    let moves: [PlacementMove]
    @Binding var expanded: Bool
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = 58.0
    @State private var hovering = false
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var reading: Bool

    private var history: PlacementHistory { store.placementUndo }
    private var paused: Bool { expanded || hovering || focused || reading }

    var body: some View {
        VStack(spacing: 0) {
            if let latest = moves.first(where: { !history.queued($0) }) ?? moves.first {
                HStack(spacing: 0) {
                    summary(latest).padding(.trailing, 8)
                    if expanded && moves.count > 1 {
                        Button("Undo all") { store.undoPlacements(moves) }
                            .buttonStyle(UndoButtonStyle())
                            .disabled(!moves.contains(where: history.canUndo))
                    } else {
                        undoButton(latest, last: moves.count > 1)
                    }
                    Button { history.dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.Palette.muted)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Dismiss")
                }
                .padding(.leading, 14)
                .padding(.vertical, 8)
                .layoutPriority(1)
            }
            if expanded && moves.count > 1 {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(moves) { move in
                            HStack {
                                description(move.title, status(move))
                                undoButton(move, last: false)
                            }
                            .padding(.horizontal, 14)
                            .frame(height: rowHeight)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: rowHeight * CGFloat(moves.count))
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { countdown }
        .riverPilotCard()
        .shadow(color: .black.opacity(0.10), radius: 8, y: 2)
        .focused($focused)
        .accessibilityFocused($reading)
        .onHover { hovering = $0 }
        .onChange(of: paused, initial: true) { history.pause(paused) }
        .onDisappear { history.pause(false) }
    }

    private var batchTitle: String {
        if moves.contains(where: { $0.state == .undoFailed }) { return "Undo incomplete" }
        if moves.contains(where: { $0.state == .unconfirmed }) { return "Move unconfirmed" }
        if moves.contains(where: { $0.state == .moving || history.queued($0) }) { return "\(moves.count) thread moves" }
        let retired = moves.filter { $0.to == .retired }.count
        let backlog = moves.count - retired
        if retired == 0 { return "\(backlog) moved to Backlog" }
        if backlog == 0 { return "\(retired) retired" }
        return "\(retired) retired · \(backlog) to Backlog"
    }

    @ViewBuilder
    private func summary(_ latest: PlacementMove) -> some View {
        if moves.count > 1 {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    description(batchTitle, "Latest: \(latest.title) · \(status(latest))")
                    Image(systemName: expanded ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.Palette.muted)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .multilineTextAlignment(.leading)
            .accessibilityHint(expanded ? "Collapse moves" : "Review each move")
        } else {
            HStack(spacing: 8) {
                Image(systemName: latest.to == .retired ? "archivebox" : "pause.fill")
                    .foregroundStyle(Theme.Palette.muted)
                description(latest.title, status(latest))
            }
        }
    }

    private func description(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).minimumScaleFactor(0.85)
            Text(verbatim: detail).font(.caption).foregroundStyle(Theme.Palette.muted).truncationMode(.middle)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ move: PlacementMove) -> String {
        if history.queued(move) { return "Undoing…" }
        switch move.state {
        case .moving: return move.to == .retired ? "Retiring…" : "Moving to Backlog…"
        case .moved: return move.to == .retired ? "Retired" : "Moved to Backlog"
        case .unconfirmed: return "Move unconfirmed"
        case .undoFailed: return "Couldn’t confirm Undo"
        }
    }

    private func undoButton(_ move: PlacementMove, last: Bool) -> some View {
        Button(last ? "Undo last" : "Undo") { store.undoPlacements([move]) }
            .buttonStyle(UndoButtonStyle())
            .accessibilityLabel("Undo move of \(move.title)")
            .disabled(!history.canUndo(move))
    }

    private var countdown: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: history.dismissAt == nil)) { context in
            Capsule().fill(Theme.Palette.surface)
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.Palette.subtle).scaleEffect(x: history.fraction(at: context.date), anchor: .leading)
                }
        }
        .frame(height: 2)
        .padding(.horizontal, Theme.Radius.card)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct UndoButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .fixedSize()
            .foregroundStyle(Theme.Palette.page)
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .background(Theme.Palette.accent, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
    }
}
