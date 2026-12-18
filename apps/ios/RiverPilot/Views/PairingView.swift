import RiverPilotKit
import SwiftUI

/// Pairs this phone with a River Pilot, a page at a time on River Pilot's navy: a
/// welcome on the first run, where to click on the computer, then the camera
/// for the code it shows. A link can be pasted in the camera's place, and the
/// Camera app still opens this app with one.
struct PairingView: View {
    enum Page { case welcome, computer, scan }

    let model: AppModel
    /// Shown inside Settings to add another computer; the first-run screen otherwise.
    let adding: Bool
    /// Optional name of the specific unpaired computer being added, for step 1's words.
    let targetHostName: String?
    /// Reached from the sample's Settings: Back from the first step returns to the sample.
    let fromSample: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(SampleMode.self) private var sampleMode: SampleMode?
    @State private var page: Page
    /// Kept here, since an attempt under way takes the scan step's place.
    @State private var entry = PairingEntry()

    init(model: AppModel, adding: Bool = false, targetHostName: String? = nil, page: Page? = nil, fromSample: Bool = false) {
        self.fromSample = fromSample
        self.model = model
        self.adding = adding
        self.targetHostName = targetHostName
        // Someone whose computer was removed has seen the welcome: say why, and how to pair again.
        _page = State(initialValue: page ?? (adding || model.notice != nil ? .computer : .welcome))
    }

    /// The page before this one within the wizard, if it has one to go back to.
    private var previous: Page? {
        guard !model.pairingState.isPairing else { return nil }
        switch page {
        case .welcome: return nil
        case .computer: return adding || model.notice != nil ? nil : .welcome
        case .scan: return .computer
        }
    }

    var body: some View {
        ZStack {
            LaunchGround().ignoresSafeArea()
            if model.pairingState.isPairing {
                PairingProgress(model: model)
            } else {
                switch page {
                case .welcome: PairingWelcome { go(.computer) }
                case .computer:
                    PairingComputerStep(notice: adding ? nil : model.notice, hostName: targetHostName) {
                        // Back from making a code: take whatever the camera sees, even the last one.
                        entry.scans.reset()
                        go(.scan)
                    }
                case .scan: PairingScanStep(model: model, entry: $entry)
                }
            }
        }
        .foregroundStyle(Theme.Launch.ink)
        .tint(Theme.Launch.ink)
        .environment(\.colorScheme, .dark)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(previous != nil)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            if let previous {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back", systemImage: "chevron.left") {
                        // The welcome is not where someone who came from the sample was.
                        if fromSample, page == .computer, let sampleMode { sampleMode.enter() } else { go(previous) }
                    }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("pairing-back")
                }
            }
        }
        .onChange(of: model.pairingState) { _, state in
            // Where a failed attempt says why, and where the next one starts.
            if case .failed = state { page = .scan }
        }
        .onChange(of: model.pairingCompletions) { _, _ in
            entry = PairingEntry()
            if adding { dismiss() }
        }
    }

    private func go(_ next: Page) {
        withAnimation(still ? nil : .smooth(duration: 0.35)) { page = next }
    }
}

/// What the user gave the scan step: codes read, or a link being typed.
struct PairingEntry: Equatable {
    var scans = PairingScans()
    var typing = false
    var link = ""
}

/// The first thing a new user sees: whose app this is, what it is for, and one way on.
struct PairingWelcome: View {
    let next: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var arrived = false
    @ScaledMetric(relativeTo: .largeTitle) private var headline: CGFloat = 46

    var body: some View {
        LaunchPage {
            WelcomeMark()
                .scaleEffect(arrived || still ? 1 : 0.86)
                .opacity(arrived || still ? 1 : 0)
                .animation(still ? nil : .spring(duration: 0.7, bounce: 0.25), value: arrived)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
        } foot: {
            Text("Welcome to\nRiver Pilot")
                .font(.system(size: min(headline, 60), weight: .bold))
                .tracking(-1.6)
                .foregroundStyle(Theme.Launch.headline)
                .minimumScaleFactor(0.7)
                .accessibilityLabel("Welcome to River Pilot")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("pairing-welcome")
            LaunchText("Your agents keep working on your computer. Answer them, steer them and start new work from here.")
                .padding(.top, 10)
            Button("Connect your computer", action: next)
                .buttonStyle(LaunchButtonStyle())
                .padding(.top, 26)
                .accessibilityIdentifier("pairing-start")
        }
        .onAppear { arrived = true }
    }
}

/// River Pilot's mark on a tile of clear glass.
private struct WelcomeMark: View {
    private let tile = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        Image(.pilotMark)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(.white)
            .frame(width: 48)
            .frame(width: 96, height: 96)
            .modifier(ClearGlass(shape: tile))
            .shadow(color: .black.opacity(0.25), radius: 18, y: 11)
    }
}

private struct ClearGlass<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.clear, in: shape)
        } else {
            content
                .background(.ultraThinMaterial.opacity(0.5), in: shape)
                .overlay(shape.stroke(.white.opacity(0.35), lineWidth: 1))
        }
    }
}

/// Step 1: where to click on the computer, acted out on a toy of its
/// River Pilot, with the click of the moment in large words beneath.
struct PairingComputerStep: View {
    var notice: String?
    var hostName: String?
    let next: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var beat = PairingDemoBeat.start

    var body: some View {
        LaunchPage {
            if textSize.isAccessibilitySize {
                // No room for the toy: the two clicks, in words.
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(1...2, id: \.self) { words($0) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Metrics.margin)
                }
            } else {
                PairingDesktopDemo(beat: beat)
                    .padding(.trailing, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 26)
            }
        } foot: {
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(Theme.Typeface.body)
                    .accessibilityIdentifier("pairing-notice")
                    .padding(.bottom, 16)
            }
            if !textSize.isAccessibilitySize {
                HStack(spacing: 6) {
                    ForEach(1...2, id: \.self) { step in
                        Capsule()
                            .fill(Theme.Launch.ink.opacity(step <= beat.step ? 1 : 0.28))
                            .frame(width: 26, height: 4)
                    }
                }
                .padding(.bottom, 16)
                .accessibilityHidden(true)
                // Both keep their room, so nothing moves as they take turns.
                ZStack(alignment: .topLeading) {
                    ForEach(1...2, id: \.self) { step in
                        words(step).opacity(step == beat.step ? 1 : 0)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("On \(computer): \((1...2).map { Self.title($0) }.joined(separator: ". Then: ")).")
            }
            Button("I see the code", action: next)
                .buttonStyle(LaunchButtonStyle())
                .padding(.top, 24)
                .accessibilityIdentifier("pairing-next")
        }
        .task(id: still) {
            while !Task.isCancelled {
                // Without motion the window steps from click to click, with no pointer in flight.
                do { try await Task.sleep(for: still ? .seconds(3) : beat.pause) } catch { return }
                if still {
                    beat = beat == .phones ? .code : .phones
                } else {
                    withAnimation(.smooth(duration: beat.next.pressing ? 0.2 : 0.6)) { beat = beat.next }
                }
            }
        }
    }

    private var computer: String { hostName ?? "your computer" }

    private static func title(_ step: Int) -> String {
        switch step {
        case 1: "Click the phone icon"
        default: "Click Pair a phone"
        }
    }

    private func words(_ step: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LaunchTitle(Self.title(step))
            switch step {
            case 1: LaunchText("At the top right of River Pilot on \(computer). No icon? Open Settings, then Phones.")
            default: LaunchText("A QR code appears on the screen.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Step 2: the camera over the whole screen, reading the code as soon as it
/// is in view, or the link pasted where there is no camera to use.
struct PairingScanStep: View {
    let model: AppModel
    @Binding var entry: PairingEntry
    @Environment(SampleMode.self) private var sample: SampleMode?
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var camera = PairingCamera.asking
    @State private var read = 0
    @State private var wrongCode = false

    /// Whether there is a camera to scan with, or may be once iOS has asked.
    private var hasCamera: Bool { camera == .ready || camera == .asking }
    /// The camera is off while a link is pasted, so a code in view never overrides it.
    private var scanning: Bool { hasCamera && !entry.typing }

    var body: some View {
        ZStack {
            if scanning {
                Color.black.ignoresSafeArea()
                if camera == .ready {
                    PairingScanner(running: !busy) { take($0) }
                        .ignoresSafeArea()
                        .accessibilityElement()
                        .accessibilityLabel("Camera. Point it at the QR code on your computer.")
                        .accessibilityIdentifier("pairing-scanner")
                }
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.55), location: 0), .init(color: .clear, location: 0.2),
                        .init(color: .clear, location: 0.58), .init(color: .black.opacity(0.85), location: 0.86),
                    ], startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            LaunchPage {
                if scanning {
                    FinderCorners()
                        .stroke(.white, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 268, maxHeight: .infinity)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            } foot: {
                foot
            }
        }
        .task { camera = await PairingCamera.request() }
        .sensoryFeedback(.success, trigger: read)
    }

    @ViewBuilder
    private var foot: some View {
        LaunchTitle(title)
            .accessibilityIdentifier("pairing-scan-title")
        if case .failed(let reason) = model.pairingState {
            Label(reason, systemImage: "exclamationmark.triangle")
                .font(Theme.Typeface.reading)
                .padding(.top, 10)
                .accessibilityIdentifier("pairing-error")
        } else if camera == .refused {
            LaunchText("River Pilot can’t use the camera. Allow it in this phone’s Settings, or paste the link shown with the code.")
                .padding(.top, 8)
        } else if camera == .missing {
            LaunchText("There is no camera here. Copy the link shown with the code.").padding(.top, 8)
        } else if !entry.typing {
            LaunchText(wrongCode ? "That isn’t a River Pilot pairing code." : "It’s on your computer’s screen, under Pair a phone.")
                .padding(.top, 8)
                .accessibilityIdentifier("pairing-scan-hint")
        }
        if camera == .ready && scanning && entry.scans.holdsLink {
            // A failed or cancelled code still in view must not start over by itself.
            Button("Scan the same code again") { entry.scans.reset() }
                .buttonStyle(LaunchGlassButtonStyle())
                .padding(.top, 20)
                .accessibilityIdentifier("pairing-rescan")
        }
        if camera == .refused {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(LaunchGlassButtonStyle())
            .padding(.top, 20)
        }
        if !scanning {
            linkForm.padding(.top, 20)
            if hasCamera {
                Button("Scan the code instead") {
                    entry.scans.reset()
                    entry.typing = false
                }
                .buttonStyle(LaunchGlassButtonStyle())
                .padding(.top, 12)
                .accessibilityIdentifier("pairing-use-camera")
            }
        } else {
            Button("Paste a link instead") { entry.typing = true }
                .buttonStyle(LaunchGlassButtonStyle())
                .padding(.top, 20)
                .accessibilityIdentifier("pairing-use-link")
        }
    }

    private var title: String {
        if case .failed = model.pairingState { return "That didn’t work" }
        return !scanning ? "Paste the link" : "Point at the code"
    }

    private var linkForm: some View {
        VStack(spacing: 14) {
            TextField("river-pilot://pair…", text: $entry.link, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(Theme.Typeface.code)
                .lineLimit(1...4)
                .padding(16)
                .background(.black.opacity(0.35), in: Theme.shape(Theme.Radius.control))
                .overlay(Theme.shape(Theme.Radius.control).stroke(.white.opacity(0.3), lineWidth: 1))
                .accessibilityLabel("Pairing link")
                .accessibilityIdentifier("pairing-link")
            // The same size, side by side; one above the other where the words are large.
            let row = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
            row {
                LaunchPasteButton { entry.link = $0 }
                    .frame(maxWidth: .infinity, minHeight: 54)
                Button("Connect") { connect(entry.link) }
                    .buttonStyle(LaunchButtonStyle())
                    .disabled(entry.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                    .accessibilityIdentifier("pairing-connect")
            }
        }
    }

    private var busy: Bool {
        model.pairingState.isPairing || (model.directPairingHostId != nil && !model.directPairIsAutomatic)
    }

    private func connect(_ link: String) {
        if let sample, SampleMode.isLink(link) { sample.enter() } else { model.pair(link: link) }
    }

    private func take(_ text: String) {
        guard !busy else { return }
        switch entry.scans.read(text) {
        case .link(let link):
            wrongCode = false
            read += 1
            connect(link)
        case .notPairing: wrongCode = true
        case .seen: break
        }
    }
}

/// An attempt under way, in the steps' place: connecting, then the six digits,
/// under a toy of the computer that asks about the same ones.
struct PairingProgress: View {
    let model: AppModel
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .largeTitle) private var figures: CGFloat = 64

    var body: some View {
        LaunchPage {
            if textSize.isAccessibilitySize {
                Color.clear.accessibilityHidden(true)
            } else {
                PairingDesktopDemo(beat: .code, asking: digits != nil)
                    .padding(.trailing, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 26)
            }
        } foot: {
            switch model.pairingState {
            case .idle, .failed:
                EmptyView()
            case .pairing(let name, let offline):
                HStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    LaunchTitle("Connecting to \(name)…")
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pairing-progress")
                if let offline { PairingOffline(reason: offline, ink: Theme.Launch.ink).padding(.top, 12) }
            case .awaitingApproval(let name, let digits):
                LaunchText("\(name) should show these digits. Choose Allow there only if they match.")
                    .accessibilityIdentifier("pairing-approval")
                Text(PairingDigits.shown(digits))
                    .font(.system(size: min(figures, 80), weight: .semibold, design: .monospaced))
                    .tracking(-2)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                    .padding(.top, 8)
                    .accessibilityLabel(PairingDigits.spoken(digits))
                    .accessibilityIdentifier("pairing-digits")
            }
            Button("Cancel", role: .cancel) { model.cancelPairing() }
                .buttonStyle(LaunchGlassButtonStyle())
                .padding(.top, 22)
                .accessibilityIdentifier("pairing-cancel")
        }
    }

    private var digits: String? {
        if case .awaitingApproval(_, let digits) = model.pairingState { digits } else { nil }
    }
}

// MARK: - The launch look

/// The hosted sign-in card's ground: navy opening into blue on a 135-degree
/// line, its monogram tiled and fading in toward the bottom right corner, as
/// `.how-promo` in the desktop's firstrun.css draws it.
private struct LaunchGround: View {
    var body: some View {
        Canvas(rendersAsynchronously: false) { context, size in
            // CSS's 135-degree gradient line, which reaches both corners.
            let half = (size.width + size.height) / 4
            let middle = CGPoint(x: size.width / 2, y: size.height / 2)
            let start = CGPoint(x: middle.x - half, y: middle.y - half)
            let end = CGPoint(x: middle.x + half, y: middle.y + half)
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .linearGradient(Gradient(colors: Theme.Launch.ground), startPoint: start, endPoint: end))
            var mark = context.resolve(Image(.monogram))
            mark.shading = .color(Theme.Launch.mark)
            var row = 0
            var y: CGFloat = 3
            while y < size.height {
                var x: CGFloat = row.isMultiple(of: 2) ? 2.5 : -7.5
                while x < size.width {
                    let along = ((x - start.x) + (y - start.y)) / (4 * half)
                    let shown = min(1, max(0, (along - 0.42) / 0.53))
                    if shown > 0 {
                        context.opacity = 0.14 * shown
                        context.draw(mark, in: CGRect(x: x, y: y, width: 15, height: 10.125))
                    }
                    x += 20
                }
                y += 16.105
                row += 1
            }
        }
        .accessibilityHidden(true)
    }
}

/// A page of the wizard: a picture in whatever room the words and the way on
/// leave it.
private struct LaunchPage<Stage: View, Foot: View>: View {
    @ViewBuilder let stage: Stage
    @ViewBuilder let foot: Foot

    var body: some View {
        VStack(spacing: 0) {
            stage.frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 0) { foot }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 26)
                .padding(.bottom, 12)
                .layoutPriority(1)
        }
    }
}

private struct LaunchTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.title.weight(.bold))
            .tracking(-0.6)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct LaunchText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Theme.Launch.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The way on: white on the navy, the width of the page.
private struct LaunchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Theme.Launch.ground[0].opacity(enabled ? 1 : 0.6))
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(.white.opacity(!enabled ? 0.4 : configuration.isPressed ? 0.82 : 1), in: Capsule())
            .contentShape(Capsule())
    }
}

/// Any other way, in glass.
private struct LaunchGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Theme.Launch.ink)
            .frame(maxWidth: .infinity, minHeight: 52)
            .riverPilotGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
    }
}

/// The system's Paste, which asks for no permission, as large as the button
/// beside it: SwiftUI's `PasteButton` keeps a size of its own.
private struct LaunchPasteButton: UIViewRepresentable {
    let paste: (String) -> Void

    func makeUIView(context: Context) -> UIPasteControl {
        let look = UIPasteControl.Configuration()
        look.cornerStyle = .capsule
        look.displayMode = .iconAndLabel
        // Solid: the system draws a see-through color as flat gray.
        look.baseBackgroundColor = UIColor(red: 0.29, green: 0.39, blue: 0.70, alpha: 1)
        look.baseForegroundColor = .white
        let control = UIPasteControl(configuration: look)
        control.target = context.coordinator
        return control
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        context.coordinator.paste = paste
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        let own = uiView.intrinsicContentSize
        return CGSize(width: max(proposal.width ?? own.width, 0), height: max(54, own.height))
    }

    func makeCoordinator() -> Target { Target(paste: paste) }

    /// What the control pastes into: text alone.
    final class Target: UIResponder {
        var paste: (String) -> Void

        init(paste: @escaping (String) -> Void) {
            self.paste = paste
            super.init()
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let text = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
            _ = text.loadObject(ofClass: String.self) { [weak self] pasted, _ in
                guard let pasted else { return }
                Task { @MainActor in self?.paste(pasted) }
            }
        }
    }
}

/// The four corners that frame the code.
nonisolated private struct FinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width, rect.height) * 0.19
        let round: CGFloat = 20
        var path = Path()
        for (x, y, dx, dy) in [
            (rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
            (rect.maxX, rect.maxY, -1.0, -1.0), (rect.minX, rect.maxY, 1.0, -1.0),
        ] {
            path.move(to: CGPoint(x: x, y: y + dy * arm))
            path.addLine(to: CGPoint(x: x, y: y + dy * round))
            path.addQuadCurve(to: CGPoint(x: x + dx * round, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x + dx * arm, y: y))
        }
        return path
    }
}

/// The six digits the computer and this phone both show while the
/// computer waits for Allow.
enum PairingDigits {
    /// "418 207": two groups of three, easier to compare at a glance.
    static func shown(_ digits: String) -> String {
        guard digits.count == 6 else { return digits }
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    /// One digit at a time, as VoiceOver reads a code.
    static func spoken(_ digits: String) -> String {
        digits.map(String.init).joined(separator: " ")
    }
}

/// Why a pairing attempt has not reached its River Pilot yet, while it keeps trying.
struct PairingOffline: View {
    let reason: String
    var ink = Theme.Palette.error

    var body: some View {
        Text("Not reached yet: \(reason.trimmingCharacters(in: CharacterSet(charactersIn: "."))). Still trying; check that this phone is on a network that reaches the computer.")
            .font(.footnote)
            .foregroundStyle(ink)
            .accessibilityIdentifier("pairing-offline")
    }
}
