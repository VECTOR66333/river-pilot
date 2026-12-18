import RiverPilotKit
import SwiftUI

/// The shell's two layouts in one tree: the tabs alone in a narrow window,
/// and in a wide one the tabs as a list on the left, a divider to drag, and
/// the open page on the right. The tabs keep their place in the tree across
/// a fold, so the list stays where it was scrolled.
struct SplitLayout<Leading: View, Detail: View>: View {
    let fold: FoldState
    let twoPane: Bool
    /// The window's whole width, and how much of it the leading safe area takes.
    let total: CGFloat
    let leadingInset: CGFloat
    let defaults: UserDefaults
    @ViewBuilder let leading: Leading
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(spacing: 0) {
            leading
                .frame(width: twoPane ? SplitLogic.clamp(fold.listWidth, total: total - leadingInset) : nil)
                .frame(maxWidth: twoPane ? nil : .infinity)
            if twoPane {
                SplitDivider(fold: fold, total: total, leadingInset: leadingInset, defaults: defaults)
                    .zIndex(1)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// The line between the panes. A drag moves it with the finger; it snaps at
/// the default width and at the fold's seam, with a tick, and the width is
/// saved when the finger lifts.
private struct SplitDivider: View {
    let fold: FoldState
    let total: CGFloat
    let leadingInset: CGFloat
    let defaults: UserDefaults
    @State private var start: CGFloat?
    @State private var detent: CGFloat?

    /// The list width that puts the divider on the seam.
    private var seam: CGFloat? { fold.seam.map { $0.midX - leadingInset - 0.5 } }
    private var room: CGFloat { total - leadingInset }

    var body: some View {
        Rectangle()
            .fill(Theme.Palette.border)
            .frame(width: 1)
            .ignoresSafeArea()
            .overlay {
                Capsule()
                    .fill(start == nil ? Theme.Palette.subtle : Theme.Palette.accent)
                    .frame(width: 4, height: 36)
            }
            .overlay {
                Color.clear
                    .frame(width: 22)
                    .contentShape(Rectangle())
                    .gesture(drag)
                    .hoverEffect(.highlight)
            }
            .accessibilityElement()
            .accessibilityLabel("Thread list width")
            .accessibilityValue("\(Int(fold.listWidth)) points")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 20 : -20
                set(SplitLogic.clamp(fold.listWidth + step, total: room))
                save()
            }
            .accessibilityIdentifier("split-divider")
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let from = start ?? SplitLogic.clamp(fold.listWidth, total: room)
                if start == nil {
                    start = from
                    detent = SplitLogic.resolve(from, total: room, seam: seam).detent
                }
                let next = SplitLogic.resolve(from + value.translation.width, total: room, seam: seam)
                if let snapped = next.detent, snapped != detent { Haptics.detent() }
                detent = next.detent
                set(next.width)
            }
            .onEnded { _ in
                start = nil
                detent = nil
                save()
            }
    }

    private func set(_ width: CGFloat) {
        if fold.listWidth != width { fold.listWidth = width }
    }

    private func save() { defaults.set(Double(fold.listWidth), forKey: SplitLogic.listWidthKey) }
}

/// The pane beside the list with nothing open in it.
struct SplitPlaceholder: View {
    let tab: AppTab
    let compose: () -> Void

    private var title: String {
        switch tab {
        case .threads: "Select or start a thread"
        case .docs: "Select a plan or a brief"
        case .pullRequests, .search: "Select a thread"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.Palette.muted)
                .multilineTextAlignment(.center)
            if tab == .threads {
                Button("New thread", systemImage: "plus", action: compose)
                    .buttonStyle(OutlineButtonStyle())
                    .accessibilityIdentifier("split-new-thread")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.page)
        .accessibilityIdentifier("split-empty")
    }
}
