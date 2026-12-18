import RiverPilotKit
import SwiftUI

/// The strip on the conversation's right edge: a touch or a drag down it
/// steps through the user's turns, with the turn under the finger said
/// beside it. At rest it is one still mark: it draws nothing a frame, and
/// its index is built off the main thread when the messages change.
struct TurnScrubber: View, Equatable {
    /// What the index is built from: it is built again only when this changes.
    nonisolated struct Source: Equatable, Sendable {
        let count: Int
        let first: String?
    }

    let source: Source
    let entries: () -> [TranscriptEntry]
    let onScrub: (String) -> Void

    @State private var index = TurnIndex.empty
    @State private var selected: Int?
    /// How far down the strip the finger is, in points.
    @State private var touchY: CGFloat = 0

    static let width: CGFloat = 22
    static let tickLimit = 28

    nonisolated static func == (a: TurnScrubber, b: TurnScrubber) -> Bool { a.source == b.source }

    var body: some View {
        let usable = index.stops.count > 1
        GeometryReader { proxy in
            let height = max(1, proxy.size.height)
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { touch in pick(at: touch.location.y, height: height) }
                        .onEnded { _ in selected = nil }
                )
                .overlay(alignment: .trailing) {
                    if let selected {
                        ticks(selected: selected, height: height)
                    } else {
                        Capsule().fill(Theme.Palette.subtle.opacity(0.45)).frame(width: 3, height: 34).padding(.trailing, 3)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let selected, index.stops.indices.contains(selected) {
                        preview(index.stops[selected], number: selected + 1)
                            .offset(x: -(Self.width + 6), y: min(max(0, touchY - 24), max(0, height - 56)))
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
        }
        .frame(width: Self.width)
        .padding(.vertical, 10)
        .opacity(usable ? 1 : 0)
        .allowsHitTesting(usable)
        .animation(.easeOut(duration: 0.12), value: selected != nil)
        .sensoryFeedback(.selection, trigger: selected) { _, now in now != nil }
        .task(id: source) {
            let entries = entries()
            let built = await Task.detached(priority: .utility) { TurnIndex.build(entries) }.value
            guard !Task.isCancelled, built != index else { return }
            index = built
        }
        .accessibilityElement()
        .accessibilityLabel("Your turns")
        .accessibilityValue("\(index.stops.count) turns")
        .accessibilityHint("Swipe up or down to step through them")
        .accessibilityAdjustableAction { direction in step(direction == .increment ? 1 : -1) }
        .accessibilityHidden(!usable)
        .accessibilityIdentifier("turn-scrubber")
    }

    private func pick(at y: CGFloat, height: CGFloat) {
        guard let next = index.index(at: Double(y / height)) else { return }
        touchY = y
        guard next != selected else { return }
        selected = next
        onScrub(index.stops[next].id)
    }

    /// VoiceOver's step: from the turn last gone to, or the newest.
    @State private var stepped: Int?

    private func step(_ by: Int) {
        guard !index.stops.isEmpty else { return }
        let next = min(index.stops.count - 1, max(0, (stepped ?? index.stops.count) + by))
        stepped = next
        onScrub(index.stops[next].id)
        UIAccessibility.post(notification: .announcement, argument: "Turn \(next + 1): \(index.stops[next].preview)")
    }

    private func ticks(selected: Int, height: CGFloat) -> some View {
        let marked = index.tick(for: selected, limit: Self.tickLimit)
        return ZStack(alignment: .topTrailing) {
            ForEach(Array(index.ticks(limit: Self.tickLimit).enumerated()), id: \.offset) { tick, fraction in
                Capsule()
                    .fill(tick == marked ? Color.primary : Theme.Palette.subtle.opacity(0.6))
                    .frame(width: tick == marked ? 14 : 7, height: 2)
                    .offset(y: CGFloat(fraction) * height - 1)
            }
        }
        .frame(width: Self.width, height: height, alignment: .topTrailing)
        .padding(.trailing, 3)
    }

    private func preview(_ stop: TurnIndex.Stop, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Turn \(number) of \(index.stops.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.Palette.muted)
            Text(stop.preview)
                .font(.footnote)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: 230, alignment: .leading)
        .background(Theme.Palette.panel, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.1), radius: 8, y: 2)
        .accessibilityIdentifier("turn-scrubber-preview")
    }
}
