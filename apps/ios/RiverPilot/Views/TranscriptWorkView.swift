import RiverPilotKit
import SwiftUI

/// Every step of a run of work on a sheet of its own: where a run too long
/// to read in place is read whole.
struct TranscriptWorkView: View {
    let model: AppModel
    let key: ThreadKey
    let workID: String
    let itemIDs: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var visibleItemID: String?

    var body: some View {
        let transcript = model.store.transcript(key)
        let entry = transcript.entries.first { $0.id == transcript.scrollAnchor?.entryID } ?? transcript.entries.first { entry in
            if entry.id == "work-\(workID)" { return true }
            if case .work(_, let current, _) = entry, let first = itemIDs.first { return current.contains(first) }
            return false
        }
        let ids: Set<String> = {
            guard let entry else { return Set(itemIDs) }
            switch entry {
            case .work(_, let current, _): return Set(current)
            case .item(let item): return [item.id]
            }
        }()
        let items = transcript.items.filter { ids.contains($0.id) }
        let host = model.store.host(key.host)
        let titles = host?.snapshot?.titles ?? [:]
        let cwd = host?.snapshot?.threads.first { $0.id == key.thread }?.cwd

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(items) { item in
                    WorkItemRow(
                        item: item, hostId: key.host, store: model.store,
                        fromTitle: item.from.flatMap { titles[$0] },
                        cwd: cwd,
                        onOpenThread: {
                            dismiss()
                            model.open(host: key.host, thread: $0)
                        })
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
            .padding(16)
        }
        .scrollPosition(id: $visibleItemID, anchor: .top)
        .onAppear { visibleItemID = transcript.scrollAnchor?.itemID ?? items.first?.id }
        .onChange(of: visibleItemID) { _, itemID in
            if let itemID, let entry {
                model.store.setTranscriptAnchor(key, entryID: entry.id, itemID: itemID)
            }
        }
        .onChange(of: transcript.scrollAnchor) { _, anchor in
            if let anchor { visibleItemID = anchor.itemID }
        }
        .environment(\.referenceContext, ReferenceContext(model: model, key: key, cwd: cwd, leave: { dismiss() }))
        .background(Theme.Palette.card)
        .navigationTitle(WorkSummary(items: items).title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("work-details")
    }
}

/// One item of a run of work, as the sheet lists it.
struct WorkItemRow: View {
    let item: Item
    let hostId: String
    let store: ThreadStore
    let fromTitle: String?
    var cwd: String?
    let onOpenThread: (String) -> Void

    var body: some View {
        Group {
            if item.kind == .tool, let tool = item.tool {
                switch ToolKind(tool.name) {
                case .edit: DiffStep(item: item, thread: nil)
                case .command where tool.name != "code_execution": ShellCard(item: item, cwd: cwd, store: store, hostId: hostId, thread: nil)
                default: ToolRow(summary: ToolSummary(tool, state: item.state))
                }
            } else if item.from != nil, item.kind != .assistant {
                PeerMessageCard(item: item, fromTitle: fromTitle, onOpenThread: onOpenThread)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.kind.rawValue.capitalized)
                        .font(Theme.Typeface.label)
                        .textCase(.uppercase)
                        .tracking(1.2)
                        .foregroundStyle(Theme.Palette.muted)
                    MessageView(item: item, hostId: hostId, store: store, fromTitle: fromTitle, onOpenThread: onOpenThread)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("work-detail-\(item.id)")
    }
}

// MARK: - Work opened in place

/// Which runs of work, and which steps inside them, are open in each thread.
/// Kept while the app runs: a thread left and opened again shows its work as
/// it was left.
@MainActor
@Observable
final class WorkExpansion {
    static let shared = WorkExpansion()

    /// The runs opened, and the steps whose own state was changed from how they start.
    private var changed: [ThreadKey: Set<String>] = [:]

    func isOpen(_ key: ThreadKey, _ id: String, default open: Bool = false) -> Bool {
        (changed[key]?.contains(id) ?? false) != open
    }

    func toggle(_ key: ThreadKey, _ id: String) {
        if changed[key]?.remove(id) == nil { changed[key, default: []].insert(id) }
    }
}

/// A run of work in the conversation: one line, which a tap opens in place
/// into its steps and a second tap closes. Closed, it costs one line. Under
/// it, a card for each plan or brief the run wrote.
struct WorkEntryRow: View, Equatable {
    let model: AppModel
    let key: ThreadKey
    let id: String
    let items: [Item]
    let live: Bool
    /// The run's items are still summaries: there is nothing to open yet.
    let disabled: Bool
    let cwd: String?
    /// Opens the sheet that lists every step.
    let onShowAll: () -> Void

    nonisolated static func == (lhs: WorkEntryRow, rhs: WorkEntryRow) -> Bool {
        lhs.key == rhs.key && lhs.id == rhs.id && lhs.live == rhs.live && lhs.disabled == rhs.disabled && lhs.cwd == rhs.cwd
            && lhs.items == rhs.items
    }

    var body: some View {
        let open = !disabled && WorkExpansion.shared.isOpen(key, "work-\(id)")
        let summary = WorkSummary(items: items)
        let artifacts = live ? [] : WorkArtifact.found(in: items)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    Haptics.fold(collapsing: open)
                    toggle()
                } label: {
                    WorkLine(summary: summary, live: live)
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityIdentifier("work-\(id)")
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityHint(open ? "Close the work" : "Show the work here")
                if open {
                    InlineWorkBlock(model: model, key: key, items: items, cwd: cwd, onShowAll: onShowAll)
                        .transition(.opacity)
                }
            }
            .overlay {
                if open { StickyCollapse(events: items.count, action: toggle) }
            }
            ForEach(artifacts) { artifact in
                ArtifactCard(artifact: artifact, model: model, key: key)
            }
        }
    }

    private func toggle() {
        withAnimation(.snappy(duration: 0.2)) { WorkExpansion.shared.toggle(key, "work-\(id)") }
    }
}

/// "Collapse work (N events)", held at the top of the screen while an open
/// run taller than the screen is scrolled through. Only this view is drawn
/// again as the run scrolls.
private struct StickyCollapse: View {
    let events: Int
    let action: () -> Void
    /// Where the control sits within the run; nil while the run's own line shows, or the run fits the screen.
    @State private var pin: CGFloat?

    var body: some View {
        // Read here, on the main actor: the geometry closure below is not on it.
        let barBottom = Self.barBottom
        Color.clear
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat?.self) { proxy in
                let frame = proxy.frame(in: .scrollView)
                guard let viewport = proxy.bounds(of: .scrollView)?.height, frame.height > viewport, frame.minY < -36, frame.maxY > 140 else {
                    return nil
                }
                // The scroll view may run under the title bar: the control stays below both.
                let top = max(-frame.minY, barBottom - proxy.frame(in: .global).minY)
                return min(top + 8, frame.height - 52).rounded()
            } action: { pin = $0 }
            .overlay(alignment: .top) {
                if let pin {
                    Button(action: action) {
                        Label("Collapse work (\(events) \(events == 1 ? "event" : "events"))", systemImage: "chevron.up")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .riverPilotGlass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .offset(y: pin)
                    .accessibilityIdentifier("collapse-work")
                }
            }
    }

    /// The bottom of the title bar, in the window.
    private static var barBottom: CGFloat {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return ((windows.first(where: \.isKeyWindow) ?? windows.first)?.safeAreaInsets.top ?? 0) + 44
    }
}

/// The steps of an open run. Not lazy, as the conversation is not, so it
/// draws only the newest steps of a long run and sends the rest to the sheet.
private struct InlineWorkBlock: View {
    let model: AppModel
    let key: ThreadKey
    let items: [Item]
    let cwd: String?
    let onShowAll: () -> Void

    /// The most steps drawn in place.
    static let limit = 30

    var body: some View {
        let steps = WorkStep.steps(items)
        let shown = steps.suffix(Self.limit)
        let titles = model.store.host(key.host)?.snapshot?.titles ?? [:]
        VStack(alignment: .leading, spacing: 10) {
            if steps.count > shown.count {
                Button(action: onShowAll) {
                    Label("Show all \(steps.count) steps", systemImage: "rectangle.expand.vertical")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("work-show-all")
            }
            ForEach(shown) { step in
                switch step {
                case .reasoning(let item): ReasoningStep(item: item, thread: key)
                case .exploration(let id, let items): ExplorationStep(id: id, items: items, thread: key)
                case .edit(let item): DiffStep(item: item, thread: key)
                case .shell(let item): ShellCard(item: item, cwd: cwd, store: model.store, hostId: key.host, thread: key)
                case .tool(let item):
                    if let tool = item.tool {
                        ToolRow(summary: ToolSummary(tool, state: item.state))
                    } else {
                        Text("Tool call").font(.subheadline).foregroundStyle(Theme.Palette.muted)
                    }
                case .message(let item):
                    if item.from != nil, item.kind != .assistant {
                        PeerMessageCard(item: item, fromTitle: item.from.flatMap { titles[$0] }) { model.open(host: key.host, thread: $0) }
                    } else {
                        MessageView(
                            item: item, hostId: key.host, store: model.store, fromTitle: item.from.flatMap { titles[$0] },
                            onOpenThread: { model.open(host: key.host, thread: $0) })
                    }
                }
            }
            if steps.count <= shown.count {
                Button(action: onShowAll) {
                    Text("Open on its own page")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("work-show-all")
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { Rectangle().fill(Theme.Palette.border).frame(width: 1.5) }
        // A container of its own, so its name does not replace its buttons' names.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("work-steps")
    }
}

/// A step's own line: a glyph, what it says, and the chevron that opens it.
private struct StepHeader<Detail: View>: View {
    let symbol: String
    let open: Bool
    let identifier: String
    let action: () -> Void
    @ViewBuilder let detail: Detail

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.subheadline).foregroundStyle(Theme.Palette.muted).frame(width: 20)
                detail.lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.Palette.subtle)
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .font(.subheadline)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(identifier)
    }
}

/// Whether a step is open: remembered for the thread when it is in the conversation, the row's own on the sheet.
private struct StepState: DynamicProperty {
    let thread: ThreadKey?
    let id: String
    let starts: Bool
    @State private var flipped = false

    init(thread: ThreadKey?, id: String, starts: Bool) {
        self.thread = thread
        self.id = id
        self.starts = starts
    }

    var open: Bool {
        if let thread { return WorkExpansion.shared.isOpen(thread, id, default: starts) }
        return flipped != starts
    }

    func toggle() {
        if let thread { WorkExpansion.shared.toggle(thread, id) } else { flipped.toggle() }
    }
}

/// What the agent thought, folded to a line.
private struct ReasoningStep: View {
    let item: Item
    private var state: StepState

    init(item: Item, thread: ThreadKey?) {
        self.item = item
        state = StepState(thread: thread, id: item.id, starts: false)
    }

    var body: some View {
        let running = item.state == .running
        VStack(alignment: .leading, spacing: 8) {
            StepHeader(symbol: "brain", open: state.open, identifier: "reasoning-\(item.id)", action: state.toggle) {
                Text("\(Text(running ? "Thinking" : "Thought"))\(Text(Self.gist(item.text).map { "  \($0)" } ?? "").foregroundStyle(Theme.Palette.muted))")
            }
            if state.open {
                MarkdownView(text: ToolSummary.cut(item.text).map { $0 + "\n\n…" } ?? item.text)
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.muted)
                    .padding(.leading, 30)
            }
        }
    }

    /// The thought's first words, without Markdown's marks.
    private static func gist(_ text: String) -> String? {
        let line = text.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let plain = line.trimmingCharacters(in: CharacterSet(charactersIn: "*#_ `"))
        return plain.isEmpty ? nil : String(plain.prefix(80))
    }
}

/// Reads and searches in a row, as one line that opens into each.
private struct ExplorationStep: View {
    let items: [Item]
    private let id: String
    private var state: StepState

    init(id: String, items: [Item], thread: ThreadKey?) {
        self.id = id
        self.items = items
        state = StepState(thread: thread, id: "explore-\(id)", starts: false)
    }

    var body: some View {
        let active = items.contains { $0.state == .running || $0.state == .pending }
        VStack(alignment: .leading, spacing: 8) {
            StepHeader(symbol: "magnifyingglass", open: state.open, identifier: "exploration-\(id)", action: state.toggle) {
                Text(WorkStep.explorationLabel(items, active: active))
            }
            if state.open {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        if let tool = item.tool { ToolRow(summary: ToolSummary(tool, state: item.state)) }
                    }
                }
                .padding(.leading, 20)
            }
        }
    }
}

// MARK: - Diffs

/// A file-edit call as the diffs it made. The lines are found and coloured
/// off the main actor, once for the call; until then the call's one line shows.
private struct DiffStep: View {
    let item: Item
    let thread: ThreadKey?

    private struct Made: Sendable {
        let diff: FileDiff
        let lines: [CodeLine]
    }

    /// The most lines of one diff drawn in place.
    private static let limit = 40
    @State private var made: [Made]?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let made, !made.isEmpty {
                ForEach(made, id: \.diff.id) { DiffCard(diff: $0.diff, lines: $0.lines, thread: thread) }
            } else if let tool = item.tool {
                ToolRow(summary: ToolSummary(tool, state: item.state))
            }
        }
        .task(id: item) {
            let diffs = await CodeHighlight.diffs(item)
            let palette = SyntaxPalette.current
            let limit = Self.limit
            made = await Task.detached(priority: .userInitiated) {
                diffs.map { Made(diff: $0, lines: CodeLine.diff($0, palette: palette, limit: limit)) }
            }.value
        }
    }
}

/// One file's changes: its name and "+N −N", then the lines taken out and
/// put in on their grounds. Wrap folds long lines; the corner opens every
/// line on the whole screen.
private struct DiffCard: View {
    let diff: FileDiff
    let lines: [CodeLine]
    private var state: StepState
    @State private var wrap = false
    @State private var whole = false

    init(diff: FileDiff, lines: [CodeLine], thread: ThreadKey?) {
        self.diff = diff
        self.lines = lines
        state = StepState(thread: thread, id: "diff-\(diff.id)", starts: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button(action: state.toggle) {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil").font(.footnote).foregroundStyle(Theme.Palette.muted)
                        Text(diff.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text("+\(diff.added)").foregroundStyle(Theme.Palette.success)
                        Text("−\(diff.removed)").foregroundStyle(Theme.Palette.error)
                        Spacer(minLength: 4)
                    }
                    .font(Theme.Typeface.codeSmall.monospacedDigit())
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(diff.name), \(diff.added) added, \(diff.removed) removed")
                .accessibilityValue(state.open ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("diff-\(diff.id)")
                if state.open {
                    CardGlyphButton(title: wrap ? "Do not wrap lines" : "Wrap lines", symbol: "arrow.turn.down.left", identifier: "diff-wrap", on: wrap) {
                        wrap.toggle()
                    }
                    .accessibilityValue(wrap ? "On" : "Off")
                }
                CardGlyphButton(title: "Open on the whole screen", symbol: "arrow.up.left.and.arrow.down.right", identifier: "diff-whole") {
                    whole = true
                }
            }
            .padding(.leading, 12)
            if state.open, !lines.isEmpty {
                Divider()
                CodeLines(lines: lines, wrap: wrap)
                    .padding(.vertical, 6)
                if diff.lines.count > lines.count || diff.dropped > 0 {
                    Divider()
                    Button {
                        whole = true
                    } label: {
                        Text("Show all \(diff.lines.count + diff.dropped) lines")
                            .font(.footnote.weight(.medium)).foregroundStyle(Theme.Palette.muted)
                            .frame(maxWidth: .infinity, minHeight: 36).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("diff-show-all")
                }
            }
        }
        .outputCard()
        .fullScreenCover(isPresented: $whole) {
            CodeScreen(
                title: diff.name, subtitle: "\(diff.path)  \(diff.counts)", content: .diff(diff),
                note: diff.dropped > 0 ? "\(diff.dropped) more lines are not shown." : nil)
        }
    }
}

// MARK: - Shell

/// A shell command: what it was asked to do, the command, where it ran, how
/// it ended and how long it took, and the end of what it printed. While it
/// runs, Cancel stops the command without stopping the turn.
struct ShellCard: View {
    let item: Item
    let cwd: String?
    let store: ThreadStore
    let hostId: String
    private var state: StepState

    private enum Cancel {
        case idle, asking, refused
    }

    @State private var cancel = Cancel.idle
    @State private var whole = false

    init(item: Item, cwd: String?, store: ThreadStore, hostId: String, thread: ThreadKey?) {
        self.item = item
        self.cwd = cwd
        self.store = store
        self.hostId = hostId
        state = StepState(thread: thread, id: "shell-\(item.id)", starts: item.state == .running || item.state == .pending)
    }

    var body: some View {
        if let run = ShellRun(item: item, cwd: cwd) {
            // A command that was open while it ran stays open once it ends.
            let open = state.open
            VStack(alignment: .leading, spacing: 0) {
                Button(action: state.toggle) {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal").font(.footnote).foregroundStyle(Theme.Palette.muted)
                        Text(run.title).font(.subheadline).lineLimit(1)
                        Spacer(minLength: 4)
                        if run.running {
                            ProgressView().controlSize(.mini)
                        } else {
                            if let duration = run.duration { Text(duration).foregroundStyle(Theme.Palette.muted) }
                            if let status = run.status {
                                Text(status).foregroundStyle(run.failed ? Theme.Palette.error : Theme.Palette.muted)
                            }
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold)).foregroundStyle(Theme.Palette.subtle)
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .font(Theme.Typeface.codeSmall.monospacedDigit())
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel([run.title, run.running ? "running" : run.status, run.duration].compactMap { $0 }.joined(separator: ", "))
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("shell-\(item.id)")
                if open {
                    Divider()
                    details(run)
                }
            }
            .outputCard()
            .fullScreenCover(isPresented: $whole) {
                CodeScreen(
                    title: run.title, subtitle: run.command, content: .code(item.tool.map(ShellRun.output) ?? "", language: nil, first: 1, marked: nil))
            }
            .onChange(of: run.running) { _, running in
                if !running { cancel = .idle }
            }
        }
    }

    @ViewBuilder
    private func details(_ run: ShellRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(Text("$ ").foregroundStyle(Theme.Palette.subtle))\(run.command)")
                .font(Theme.Typeface.codeSmall)
                .lineLimit(8)
                .textSelection(.enabled)
            if let cwd = run.cwd {
                Label(cwd, systemImage: "folder")
                    .font(Theme.Typeface.codeTiny)
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .accessibilityLabel("Ran in \(cwd)")
            }
            if !run.tail.isEmpty {
                Text(run.tail)
                    .font(Theme.Typeface.codeTiny)
                    .foregroundStyle(run.failed ? Theme.Palette.error : Theme.Palette.muted)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Theme.Palette.surface, in: Theme.shape(8))
                    .accessibilityIdentifier("shell-output")
            }
            if run.running || run.clipped {
                HStack(spacing: 14) {
                    if run.running {
                        Button {
                            cancel = .asking
                            Task {
                                let taken = await store.act(host: hostId, .cancelTool(threadId: item.threadId, call: run.call))
                                if !taken { cancel = .refused }
                            }
                        } label: {
                            Label(cancel == .asking ? "Cancelling…" : "Cancel", systemImage: "stop.fill")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .overlay(Capsule().stroke(Theme.Palette.controlBorder, lineWidth: 1))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(cancel == .asking)
                        .accessibilityIdentifier("shell-cancel")
                        if cancel == .refused {
                            Text("The computer did not take it. Try again.").font(.caption).foregroundStyle(Theme.Palette.error)
                        }
                    }
                    if run.clipped {
                        Button("Show all output") { whole = true }
                            .buttonStyle(.plain)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.Palette.muted)
                            .frame(minHeight: 32)
                            .accessibilityIdentifier("shell-show-all")
                    }
                }
            }
        }
        .padding(12)
    }
}

// MARK: - Tools

/// A tool call as one line, what it did; a tap shows its arguments and output.
struct ToolRow: View {
    let summary: ToolSummary
    @State var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(ToolKind(summary.tool.name)))
                        .font(.subheadline)
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(width: 20)
                    Text("\(Text(summary.verb)) \(Text(summary.object).font(Theme.Typeface.codeSmall).foregroundStyle(Theme.Palette.muted))")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.Palette.subtle)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .font(.subheadline)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityLabel(summary.title)
            .accessibilityIdentifier("tool-row")
            if expanded {
                ForEach(summary.fields, id: \.name) { field in
                    ToolText(label: field.name, text: field.value)
                }
                if let output = summary.output {
                    ToolText(label: "output", text: output)
                }
            }
        }
    }

    static func symbol(_ kind: ToolKind) -> String {
        switch kind {
        case .command: "terminal"
        case .edit: "pencil"
        case .read: "doc.text"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .delegate: "arrow.triangle.branch"
        case .plan: "list.bullet"
        case .pullRequest: "arrow.triangle.pull"
        case .other: "wrench.and.screwdriver"
        }
    }
}

private struct ToolText: View {
    let label: String
    let text: String
    @State private var whole = false

    var body: some View {
        let cut = ToolSummary.cut(text)
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(cut ?? text)
                .font(Theme.Typeface.codeSmall)
                .textSelection(.enabled)
            if cut != nil {
                Button("Show all") { whole = true }
                    .font(.caption)
                    .accessibilityIdentifier("tool-show-all")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.Palette.surface)
        .clipShape(Theme.shape(Theme.Radius.block))
        .fullScreenCover(isPresented: $whole) {
            CodeScreen(title: label, content: .code(text, language: text.first == "{" || text.first == "[" ? "json" : nil, first: 1, marked: nil))
        }
    }
}

// MARK: - Messages from other threads

/// A message another thread sent this one: who it is from as a badge, the
/// message folded to its first lines until it is opened, and the way to
/// that thread.
struct PeerMessageCard: View {
    let item: Item
    let fromTitle: String?
    let onOpenThread: (String) -> Void
    @State private var flipped = false

    /// A message this short is shown whole from the start.
    private static let short = 280

    var body: some View {
        let open = (item.text.count <= Self.short) != flipped
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { flipped.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Label(fromTitle ?? "Another thread", systemImage: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.Palette.surface, in: Capsule())
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.Palette.subtle)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Message from \(fromTitle ?? "another thread")")
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("peer-\(item.id)")
            if open {
                MarkdownView(text: item.text)
                MessageAttachmentsView(attachments: item.attachments ?? [], text: item.text, received: true)
            } else {
                Text(item.text.prefix(240).split(whereSeparator: \.isNewline).joined(separator: " "))
                    .lineLimit(2)
                    .foregroundStyle(Theme.Palette.muted)
            }
            if let from = item.from, fromTitle != nil {
                Button {
                    onOpenThread(from)
                } label: {
                    Label("Open thread", systemImage: "arrow.up.forward")
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("peer-open-\(item.id)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.Palette.panel, in: Theme.shape(Theme.Radius.bubble))
        .overlay(Theme.shape(Theme.Radius.bubble).stroke(Theme.Palette.border, lineWidth: 0.5))
    }
}

// MARK: - What a turn left

/// A plan or brief a run of work wrote: its kind, title and first words. A tap opens it.
struct ArtifactCard: View {
    let artifact: WorkArtifact
    let model: AppModel
    let key: ThreadKey

    var body: some View {
        let found = document
        Button {
            guard let found else {
                model.push(.docs(key.host))
                return
            }
            model.push(artifact.kind == .plan ? .plan(hostId: found.host, id: found.id) : .brief(hostId: found.host, id: found.id))
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: artifact.kind == .plan ? "list.bullet.clipboard" : "doc.text")
                    .font(.body)
                    .foregroundStyle(Theme.Palette.muted)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(artifact.kind == .plan ? "Plan" : "Brief")
                        .font(Theme.Typeface.label).textCase(.uppercase).tracking(1.2).foregroundStyle(Theme.Palette.muted)
                    Text(found?.title ?? (artifact.title.isEmpty ? (artifact.kind == .plan ? "Plan" : "Brief") : artifact.title))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !artifact.summary.isEmpty {
                        Text(artifact.summary).font(.footnote).foregroundStyle(Theme.Palette.muted).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.subtle).padding(.top, 3)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .riverPilotCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("artifact-\(artifact.kind.rawValue)-\(artifact.id)")
        .accessibilityHint("Opens the \(artifact.kind.rawValue)")
    }

    /// The document the card stands for, among those its computer lists: by
    /// its ID, else this thread's one of that title, else this thread's only one.
    private var document: (host: String, id: String, title: String)? {
        func pick<Doc>(_ all: [Listed<Doc>], thread: (Doc) -> String?, title: (Doc) -> String) -> (String, String, String)? {
            let own = all.filter { thread($0.doc) == key.thread }
            let match =
                all.first { $0.documentId == artifact.document }
                ?? own.first { !artifact.title.isEmpty && title($0.doc) == artifact.title }
                ?? (own.count == 1 ? own.first : nil)
            return match.map { ($0.host, $0.documentId, title($0.doc)) }
        }
        switch artifact.kind {
        case .plan: return pick(model.documents.plans(hosts: [key.host]), thread: \.threadId, title: \.title)
        case .brief: return pick(model.documents.briefs(hosts: [key.host]), thread: \.threadId, title: \.title)
        }
    }
}

/// What a finished turn took, under its last message: how long, and how many tool calls.
struct TurnFooter: View {
    let totals: TurnTotals

    var body: some View {
        if let label = totals.label {
            Label(label, systemImage: "clock")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.Palette.subtle)
                .accessibilityLabel("This turn took \(label)")
                .accessibilityIdentifier("turn-totals")
        }
    }
}

/// A turn that stopped with an error, or a notice from the computer: what it
/// says, in full once opened, with a button that copies it.
struct NoticeCard: View {
    let item: Item
    @State private var copied = false
    @State private var whole = false

    private var isError: Bool { item.kind == .error }

    var body: some View {
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isError ? "exclamationmark.circle" : "info.circle")
                Text(isError ? "This turn stopped with an error." : "Notice").fontWeight(.semibold)
                Spacer(minLength: 0)
                if !text.isEmpty {
                    Button {
                        UIPasteboard.general.string = item.text
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .frame(width: 36, height: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? "Copied" : isError ? "Copy the error" : "Copy the notice")
                    .accessibilityIdentifier("notice-copy-\(item.id)")
                }
            }
            .font(.footnote)
            .foregroundStyle(isError ? Theme.Palette.error : Theme.Palette.muted)
            if !text.isEmpty {
                Text(text)
                    .font(isError ? Theme.Typeface.codeSmall : .footnote)
                    .foregroundStyle(isError ? Color.primary : Theme.Palette.muted)
                    .lineLimit(whole ? nil : 6)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if !whole, text.count > 420 || text.filter(\.isNewline).count >= 6 {
                    Button("Show all") { whole = true }
                        .buttonStyle(.plain)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(minHeight: 28)
                        .accessibilityIdentifier("notice-show-all-\(item.id)")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isError ? Theme.Palette.error.opacity(0.08) : Theme.Palette.panel), in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(isError ? Theme.Palette.error.opacity(0.25) : Theme.Palette.border, lineWidth: 0.5))
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
        .accessibilityIdentifier("\(isError ? "error" : "notice")-\(item.id)")
    }
}
