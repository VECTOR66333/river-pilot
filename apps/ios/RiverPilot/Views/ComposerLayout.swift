import SwiftUI

nonisolated enum ComposerSlot: Hashable, Sendable {
    case input
    case attach
    case model
    case trailing
}

nonisolated struct ComposerSlotKey: LayoutValueKey {
    static let defaultValue: ComposerSlot = .input
}

/// Arranges the thread composer in one single-line bar when collapsed
/// (unfocused and empty) and in two rows when expanded (focused or non-empty):
/// - Row 1: full-width input text (zero side insets reserved for buttons).
/// - Row 2: attach (`+`) and borderless model selector on the left; Stop and
///   Send on the right.
///
/// Keeping the input `TextField` as one unchanging child across both states
/// prevents recreating the field or dropping keyboard focus on tap.
nonisolated struct ComposerLayout: Layout {
    let expanded: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 360
        let slots = resolve(subviews)
        if !expanded {
            let outer: CGFloat = 5
            let attachSize = slots.attach?.sizeThatFits(.unspecified) ?? .zero
            let trailingSize = slots.trailing?.sizeThatFits(.unspecified) ?? .zero
            let inputLeading: CGFloat = slots.attach != nil ? outer + attachSize.width + 4 : outer + 12
            let inputTrailing: CGFloat = outer + trailingSize.width + 4
            let inputWidth = max(0, width - inputLeading - inputTrailing)
            let inputSize = slots.input?.sizeThatFits(ProposedViewSize(width: inputWidth, height: nil)) ?? .zero
            let contentHeight = max(40, attachSize.height, trailingSize.height, inputSize.height)
            return CGSize(width: width, height: contentHeight + outer * 2)
        }

        let horizontalInset: CGFloat = 14
        let inputTop: CGFloat = 11
        let inputBottom: CGFloat = 4
        let controlsGap: CGFloat = 2
        let controlsBottom: CGFloat = 6

        let inputWidth = max(0, width - horizontalInset * 2)
        let inputSize = slots.input?.sizeThatFits(ProposedViewSize(width: inputWidth, height: nil)) ?? .zero
        let row1Height = max(24, inputSize.height)

        let attachSize = slots.attach?.sizeThatFits(.unspecified) ?? .zero
        let trailingSize = slots.trailing?.sizeThatFits(.unspecified) ?? .zero
        let row2Height = max(36, attachSize.height, trailingSize.height)

        let totalHeight = inputTop + row1Height + inputBottom + controlsGap + row2Height + controlsBottom
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let slots = resolve(subviews)
        if !expanded {
            let outer: CGFloat = 5
            let midY = bounds.midY
            let attachSize = slots.attach?.sizeThatFits(.unspecified) ?? .zero
            let trailingSize = slots.trailing?.sizeThatFits(.unspecified) ?? .zero

            if let attach = slots.attach {
                attach.place(
                    at: CGPoint(x: bounds.minX + outer, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(attachSize)
                )
            }
            if let trailing = slots.trailing {
                trailing.place(
                    at: CGPoint(x: bounds.maxX - outer, y: midY),
                    anchor: .trailing,
                    proposal: ProposedViewSize(trailingSize)
                )
            }
            if let input = slots.input {
                let inputLeading: CGFloat = slots.attach != nil ? outer + attachSize.width + 4 : outer + 12
                let inputTrailing: CGFloat = outer + trailingSize.width + 4
                let inputWidth = max(0, bounds.width - inputLeading - inputTrailing)
                let inputSize = input.sizeThatFits(ProposedViewSize(width: inputWidth, height: nil))
                input.place(
                    at: CGPoint(x: bounds.minX + inputLeading, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(width: inputWidth, height: max(40, inputSize.height))
                )
            }
            return
        }

        let horizontalInset: CGFloat = 14
        let inputTop: CGFloat = 11
        let inputBottom: CGFloat = 4
        let controlsGap: CGFloat = 2
        let controlsSide: CGFloat = 6

        let inputWidth = max(0, bounds.width - horizontalInset * 2)
        let inputSize = slots.input?.sizeThatFits(ProposedViewSize(width: inputWidth, height: nil)) ?? .zero
        let row1Height = max(24, inputSize.height)

        if let input = slots.input {
            input.place(
                at: CGPoint(x: bounds.minX + horizontalInset, y: bounds.minY + inputTop),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: inputWidth, height: row1Height)
            )
        }

        let attachSize = slots.attach?.sizeThatFits(.unspecified) ?? .zero
        let trailingSize = slots.trailing?.sizeThatFits(.unspecified) ?? .zero
        let row2Height = max(36, attachSize.height, trailingSize.height)
        let row2MidY = bounds.minY + inputTop + row1Height + inputBottom + controlsGap + row2Height / 2

        if let attach = slots.attach {
            attach.place(
                at: CGPoint(x: bounds.minX + controlsSide, y: row2MidY),
                anchor: .leading,
                proposal: ProposedViewSize(attachSize)
            )
        }
        if let trailing = slots.trailing {
            trailing.place(
                at: CGPoint(x: bounds.maxX - controlsSide, y: row2MidY),
                anchor: .trailing,
                proposal: ProposedViewSize(trailingSize)
            )
        }
        if let model = slots.model {
            let modelX = bounds.minX + (slots.attach != nil ? controlsSide + attachSize.width + 2 : horizontalInset - 6)
            let trailingLeft = bounds.maxX - controlsSide - trailingSize.width - 8
            let maxModelWidth = max(0, trailingLeft - modelX)
            let measured = model.sizeThatFits(ProposedViewSize(width: maxModelWidth, height: row2Height))
            let modelWidth = min(measured.width, maxModelWidth)
            model.place(
                at: CGPoint(x: modelX, y: row2MidY),
                anchor: .leading,
                proposal: ProposedViewSize(width: modelWidth, height: min(measured.height, row2Height))
            )
        }
    }

    private struct Slots {
        var input: LayoutSubview?
        var attach: LayoutSubview?
        var model: LayoutSubview?
        var trailing: LayoutSubview?
    }

    private func resolve(_ subviews: Subviews) -> Slots {
        var slots = Slots()
        for subview in subviews {
            switch subview[ComposerSlotKey.self] {
            case .input: slots.input = subview
            case .attach: slots.attach = subview
            case .model: slots.model = subview
            case .trailing: slots.trailing = subview
            }
        }
        return slots
    }
}
