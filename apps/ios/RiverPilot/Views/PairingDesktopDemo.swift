import SwiftUI

/// One moment of the toy desktop's loop: the pointer travels to a control,
/// presses it, and the toy window answers, until it shows the code.
enum PairingDemoBeat: Int, CaseIterable {
    case start, toPhones, phones, toPair, pair, code

    /// How long this moment stays before the next.
    var pause: Duration {
        switch self {
        case .start: .milliseconds(900)
        case .toPhones, .toPair: .milliseconds(900)
        case .phones: .milliseconds(1300)
        case .pair: .milliseconds(450)
        case .code: .milliseconds(2600)
        }
    }

    var next: PairingDemoBeat { PairingDemoBeat(rawValue: rawValue + 1) ?? .start }

    /// The click this moment is about, 1 or 2; the code stays with the click that made it.
    var step: Int {
        switch self {
        case .start, .toPhones, .phones: 1
        case .toPair, .pair, .code: 2
        }
    }

    var phonesOpen: Bool { rawValue >= Self.phones.rawValue }
    var pressing: Bool { self == .phones || self == .pair }

    /// Where the pointer's tip is, on the toy window's own canvas.
    var pointer: CGPoint {
        switch self {
        case .start: CGPoint(x: 150, y: 250)
        case .toPhones, .phones: CGPoint(x: 306, y: 23)
        case .toPair, .pair, .code: CGPoint(x: 262, y: 188)
        }
    }
}

/// River Pilot's window on the computer, drawn as a toy that runs off the
/// screen's left edge, as large as the room it is given: its top right
/// corner, where the phone button opens the Phones popover. A pointer clicks
/// what the user has to; or it asks, as the computer does, about this phone.
/// A picture only: the words beside it say the same.
struct PairingDesktopDemo: View {
    let beat: PairingDemoBeat
    /// The computer waits for Allow.
    var asking = false

    /// The part of the window the drawing needs; what lies left of it may be cut off.
    static let canvas = CGSize(width: 369, height: 372)
    /// The desktop's light theme (`src/style.css`), whatever the phone's appearance.
    private enum Ink {
        static let text = Color(white: 0.15)
        static let muted = Color(red: 0.35, green: 0.36, blue: 0.34)
        static let canvas = Color(red: 0.98, green: 0.98, blue: 0.976)
        static let panel = Color(red: 0.96, green: 0.96, blue: 0.953)
        static let selected = Color(red: 0.898, green: 0.898, blue: 0.882)
        static let border = Color(red: 0.863, green: 0.871, blue: 0.851)
    }

    var body: some View {
        GeometryReader { room in
            let scale = min(room.size.width / Self.canvas.width, room.size.height / Self.canvas.height)
            // Past the screen's edge, however narrow a short screen makes the drawing.
            let width = scale > 0 ? room.size.width / scale + 40 : Self.canvas.width
            window(width: width)
                .scaleEffect(max(scale, 0.01), anchor: .topTrailing)
                .frame(width: room.size.width, height: room.size.height, alignment: .topTrailing)
        }
        // A drawing: its labels keep their place whatever the text size.
        .dynamicTypeSize(.large)
        .accessibilityHidden(true)
    }

    private func window(width: CGFloat) -> some View {
        let covered = asking || beat == .code
        return ZStack(alignment: .topTrailing) {
            ZStack(alignment: .topTrailing) {
                Ink.canvas
                thread
                titleBar
                // Everything the pointer meets, at its place on the canvas.
                ZStack(alignment: .topLeading) {
                    if beat.phonesOpen && !asking {
                        popover
                            .offset(x: 72, y: 46)
                            .transition(.scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                    }
                    if beat != .code && !asking {
                        ToyPointer(pressing: beat.pressing).offset(x: beat.pointer.x, y: beat.pointer.y)
                    }
                }
                .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .topLeading)
            }
            // As the desktop app does behind its dialogs.
            .compositingGroup()
            .blur(radius: asking ? 1.5 : covered ? 4 : 0)
            .background(Ink.canvas)
            if covered {
                // Dimmed as by a dialog for the code; only faded behind the drawing.
                asking ? Ink.canvas.opacity(0.6) : Color.black.opacity(0.32)
                Group {
                    if asking { ToyQuestion() } else { code }
                }
                .frame(width: Self.canvas.width, height: Self.canvas.height)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
        }
        .foregroundStyle(Ink.text)
        .frame(width: width, height: Self.canvas.height, alignment: .topTrailing)
        .clipShape(Theme.shape(14))
        .shadow(color: .black.opacity(0.45), radius: 26, y: 18)
    }

    private var titleBar: some View {
        HStack(spacing: 16) {
            Spacer()
            Image(systemName: "ellipsis")
            // The desktop's own phone icon, an outline.
            Theme.shape(3)
                .stroke(Ink.text, lineWidth: 1.6)
                .frame(width: 11, height: 18)
                .overlay(alignment: .bottom) { Capsule().fill(Ink.text).frame(width: 4, height: 1.5).padding(.bottom, 2.5) }
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .background(beat.phonesOpen ? Ink.selected : .clear, in: Theme.shape(7))
                .padding(.horizontal, -6)
            Image(systemName: "sidebar.right")
        }
        .font(.system(size: 17))
        .foregroundStyle(Ink.muted)
        .padding(.trailing, 16)
        .frame(height: 44)
        .background(Ink.panel)
        .overlay(alignment: .bottom) { Ink.border.frame(height: 1) }
        .overlay { Text("River Pilot").font(.system(size: 13.5, weight: .semibold)).offset(x: -20) }
    }

    /// A thread under way, behind the popover.
    private var thread: some View {
        VStack(alignment: .leading, spacing: 22) {
            lines([210, 286, 170])
            lines([262, 224])
            lines([290, 196, 250])
            Spacer()
            Theme.shape(12)
                .fill(.white)
                .overlay(Theme.shape(12).stroke(Ink.border, lineWidth: 1))
                .frame(height: 58)
        }
        .padding(EdgeInsets(top: 72, leading: 22, bottom: 18, trailing: 22))
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .topLeading)
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Phones").font(.system(size: 17, weight: .semibold))
                Spacer()
                Image(systemName: "gearshape").font(.system(size: 14)).foregroundStyle(Ink.muted)
            }
            .frame(height: 24)
            lines([212, 232, 150]).padding(.top, 18)
            Text("Pair a phone")
                .font(.system(size: 15.5, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(beat == .pair ? Ink.selected : .white, in: Theme.shape(10))
                .overlay(Theme.shape(10).stroke(Color(white: 0.8), lineWidth: 1))
                .padding(.top, 18)
        }
        .padding(16)
        .frame(width: 280)
        .background(.white, in: Theme.shape(14))
        .overlay(Theme.shape(14).stroke(Ink.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
    }

    /// Lines of text not worth reading.
    private func lines(_ widths: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(widths.enumerated()), id: \.offset) { _, width in
                Capsule().fill(Ink.selected).frame(width: width, height: 8)
            }
        }
    }

    private var code: some View {
        VStack(spacing: 14) {
            Text("Pair a phone").font(.system(size: 17, weight: .semibold))
            ToyCode().frame(width: 104, height: 104).padding(.vertical, 4)
            Capsule().fill(Ink.selected).frame(width: 104, height: 7)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(.white, in: Theme.shape(18))
    }
}

/// The Mac's arrow, its tip at the top left corner, with a ring where it presses.
private struct ToyPointer: View {
    let pressing: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .fill(Theme.Launch.ground[2].opacity(0.14))
                .stroke(Theme.Launch.ground[2], lineWidth: 2.5)
                .frame(width: 42, height: 42)
                .scaleEffect(pressing ? 1 : 0.4)
                .opacity(pressing ? 1 : 0)
                .offset(x: -21, y: -21)
            PointerShape()
                .fill(.black)
                .overlay(PointerShape().stroke(.white, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round)))
                .frame(width: 19, height: 28)
                .scaleEffect(pressing ? 0.86 : 1, anchor: .topLeading)
                .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
        }
    }
}

nonisolated private struct PointerShape: Shape {
    func path(in rect: CGRect) -> Path {
        let points: [(CGFloat, CGFloat)] = [
            (0, 0), (0, 0.84), (0.27, 0.64), (0.45, 1), (0.64, 0.92), (0.47, 0.58), (0.85, 0.58),
        ]
        var path = Path()
        path.addLines(points.map { CGPoint(x: rect.minX + $0.0 * rect.width, y: rect.minY + $0.1 * rect.height) })
        path.closeSubpath()
        return path
    }
}

/// A QR code as a toy: three big corners and a few chunky blocks around a
/// phone, so nobody points a camera at it.
private struct ToyCode: View {
    /// The blocks between the corners, on a grid of 9.
    private static let blocks = [
        (4, 0), (4, 2), (0, 4), (2, 4), (8, 4), (6, 4), (4, 6), (4, 8), (6, 6), (8, 6), (6, 8), (8, 8),
    ]

    var body: some View {
        GeometryReader { room in
            let cell = room.size.width / 9
            let ink = Theme.Launch.ground[2]
            ZStack(alignment: .topLeading) {
                ForEach(Array([(0, 0), (6, 0), (0, 6)].enumerated()), id: \.offset) { _, at in
                    Theme.shape(cell * 0.85)
                        .strokeBorder(ink, lineWidth: cell * 0.62)
                        .overlay { Theme.shape(cell * 0.3).fill(ink).frame(width: cell, height: cell) }
                        .frame(width: cell * 3, height: cell * 3)
                        .offset(x: CGFloat(at.0) * cell, y: CGFloat(at.1) * cell)
                }
                ForEach(Array(Self.blocks.enumerated()), id: \.offset) { index, at in
                    Theme.shape(cell * 0.32)
                        .fill(ink.opacity(index.isMultiple(of: 3) ? 0.55 : 0.22))
                        .frame(width: cell * 0.9, height: cell * 0.9)
                        .offset(x: (CGFloat(at.0) + 0.05) * cell, y: (CGFloat(at.1) + 0.05) * cell)
                }
                Image(systemName: "iphone")
                    .font(.system(size: cell * 1.5, weight: .medium))
                    .foregroundStyle(ink)
                    .frame(width: room.size.width, height: room.size.height)
            }
        }
    }
}

/// The computer's question about this phone as a toy, in the toy code's blocks and
/// ink: no words, no digits and no real button, so nobody reads the digits from it
/// or taps it. The question itself is on the computer.
private struct ToyQuestion: View {
    private let ink = Theme.Launch.ground[2]

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "iphone")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(ink)
            // Where the computer shows the digits, three and three.
            HStack(spacing: 18) {
                ForEach(0..<2, id: \.self) { group in
                    HStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { block in
                            Theme.shape(6)
                                .fill(ink.opacity((group + block).isMultiple(of: 2) ? 0.55 : 0.22))
                                .frame(width: 20, height: 28)
                        }
                    }
                }
            }
            HStack(spacing: 12) {
                Capsule()
                    .strokeBorder(ink.opacity(0.35), lineWidth: 3)
                    .overlay { Image(systemName: "xmark").foregroundStyle(ink.opacity(0.45)) }
                Capsule()
                    .fill(ink)
                    .overlay { Image(systemName: "checkmark").foregroundStyle(.white) }
            }
            .font(.system(size: 15, weight: .heavy))
            .frame(width: 172, height: 36)
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 26)
        .background(.white, in: Theme.shape(26))
        .overlay(Theme.shape(26).strokeBorder(ink, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, dash: [9, 8])))
    }
}
