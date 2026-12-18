import RiverPilotKit
import SwiftUI

/// Plans & Briefs: every paired computer's as one list, or one computer's when
/// pushed for it. What was listed before shows at once and is asked for again
/// behind it. Briefs are unread until opened, and can be put away.
struct DocsView: View {
    let model: AppModel
    var hostId: String?
    var preloadedPlans: [PlanSummary]?
    var preloadedBriefs: [BriefSummary]?
    var preloadedPreviews: [String: DocPreview] = [:]

    @State var segment = DocSegment.plans
    @State var filter = BriefMarkState.Filter.all
    /// Documents read so far, by a card's `key` and `version`.
    @State private var previews: [String: DocPreview] = [:]
    @State private var scrolled = false
    @Environment(\.dynamicTypeSize) private var textSize

    /// One document a row, so its caption has room.
    private var large: Bool { textSize.isAccessibilitySize }

    private var store: ThreadStore { model.store }
    private var index: DocumentIndex { model.documents }
    private var marks: BriefMarks { model.briefMarks }
    /// The computers whose documents show.
    private var hosts: [String] { hostId.map { [$0] } ?? store.hosts.map(\.id) }

    var body: some View {
        let hosts = hosts
        let known = hosts.compactMap { store.host($0) }
        let listed = preloadedPlans != nil || hosts.contains { index.hasListed($0) }
        let supported = known.contains { $0.snapshot?.capabilities?.documents == true }
        let waiting = known.contains { $0.snapshot == nil }
        let page = ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if listed || supported {
                    list(hosts: hosts, listed: listed)
                } else if hosts.isEmpty || known.isEmpty {
                    ContentUnavailableView("No computer connected", systemImage: "desktopcomputer",
                        description: Text("Connect to a River Pilot to see its plans and briefs."))
                } else if waiting {
                    ContentUnavailableView("Loading…", systemImage: "clock",
                        description: Text("Waiting for your computer to respond."))
                } else {
                    ContentUnavailableView("Update your computer", systemImage: "arrow.clockwise",
                        description: Text("Plans & Briefs require a newer River Pilot on your computer."))
                }
            }
            .padding(.horizontal, Theme.Metrics.margin)
        }
        .contentMargins(.bottom, Theme.Metrics.dockClearance, for: .scrollContent)
        // Asked on opening, and again whenever a computer comes back or answers for the first time.
        .task(id: DocumentIndex.sources(store: store)) { await refresh() }
        .refreshable { await refresh() }
        if hostId == nil {
            page.onScrolledPastHeader($scrolled).rootChrome(model: model, title: "Docs", scrolled: scrolled)
        } else {
            page.background(Theme.Palette.page).navigationTitle("Docs").navigationBarTitleDisplayMode(.inline)
        }
    }

    private var plans: [Listed<PlanSummary>] {
        if let preloadedPlans { return preloadedPlans.map { Listed(host: "", owner: "", doc: $0, documentId: $0.id, at: $0.at) } }
        return index.plans(hosts: hosts)
    }

    private var briefs: [Listed<BriefSummary>] {
        if preloadedPlans != nil {
            return (preloadedBriefs ?? []).map { Listed(host: "", owner: "", doc: $0, documentId: $0.id, at: $0.at) }
        }
        return index.briefs(hosts: hosts)
    }

    /// A computer's name on its cards, once there is more than one computer to tell apart.
    private func computer(_ owner: String) -> String? {
        guard hostId == nil, store.hosts.count > 1 else { return nil }
        return store.host(owner)?.name
    }

    @ViewBuilder
    private func list(hosts: [String], listed: Bool) -> some View {
        Picker("Show", selection: $segment) {
            Text("Plans").tag(DocSegment.plans)
            Text("Briefs").tag(DocSegment.briefs)
        }
        .pickerStyle(.segmented)
        .padding(.top, 8)
        .padding(.bottom, segment == .briefs ? 12 : 18)
        .accessibilityIdentifier("docs-segment")
        if !listed {
            // Nothing was ever listed: why, when every computer asked has failed, or that it is on its way.
            if let error = hosts.compactMap({ index.errors[$0] }).first, !index.firstLoad {
                Text("Could not load: \(error)").foregroundStyle(Theme.Palette.error).font(.footnote)
            } else if !DocumentIndex.sources(store: store).contains(where: hosts.contains) {
                Text("Plans and briefs show here once your computer is back online.")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Palette.muted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading…").foregroundStyle(Theme.Palette.muted)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
            }
        } else if segment == .plans {
            let plans = plans
            if plans.isEmpty {
                DocsEmpty(segment: .plans)
            } else {
                grid(plans.map { DocCard($0, computer: computer($0.owner)) }) { card in
                    Button { model.push(.plan(hostId: card.host, id: card.id)) } label: {
                        DocCardView(card: card, preview: preview(card))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("plan-\(card.id)")
                }
            }
        } else {
            let briefs = briefs
            if briefs.isEmpty {
                DocsEmpty(segment: .briefs)
            } else {
                let marks = marks
                let shown = briefs.filter { marks.shows(filter, $0) }
                BriefFilterBar(filter: $filter, unread: briefs.count { marks.shows(.unread, $0) })
                    .padding(.bottom, 18)
                if shown.isEmpty {
                    Text(filter == .unread ? "You’ve read every brief." : filter == .archived ? "No archived briefs." : "Every brief is archived.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Palette.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                        .accessibilityIdentifier("briefs-none-shown")
                } else {
                    let byKey = Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    grid(shown.map { DocCard($0, computer: computer($0.owner)) }) { card in
                        if let brief = byKey[card.key] {
                            briefCard(card, brief, among: shown)
                        }
                    }
                    // A filter never hands a card's state to another's.
                    .id(filter)
                }
            }
        }
    }

    private func grid<Cell: View>(_ cards: [DocCard], @ViewBuilder cell: @escaping (DocCard) -> Cell) -> some View {
        let segment = segment
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: large ? 300 : 150), spacing: 14, alignment: .top)], spacing: 22) {
            ForEach(cards, id: \.key) { card in
                cell(card)
                    // Read as its card comes on screen, so a long list opens at once.
                    .task(id: card.version) { await read(card, in: segment) }
            }
        }
        // Plans and briefs never hand a card's state to each other.
        .id(segment)
    }

    private func briefCard(_ card: DocCard, _ brief: Listed<BriefSummary>, among shown: [Listed<BriefSummary>]) -> some View {
        let marks = marks
        let unread = marks.isUnread(brief)
        let archived = marks.isArchived(brief)
        let read = BriefSwipeAction(
            label: unread ? "Mark as read" : "Mark as unread", symbol: unread ? "envelope.open" : "envelope.badge"
        ) { marks.setRead(unread, brief) }
        let archive = BriefSwipeAction(
            label: archived ? "Unarchive" : "Archive", symbol: archived ? "tray.and.arrow.up" : "archivebox"
        ) { withAnimation { marks.setArchived(!archived, brief) } }
        return BriefSwipe(leading: read, trailing: archive) {
            Button {
                // Previous and Next step through the list as it showed.
                index.shownBriefs = shown.map(\.ref)
                model.push(.brief(hostId: card.host, id: card.id))
            } label: {
                DocCardView(card: card, preview: preview(card), unread: unread && !archived)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("brief-\(card.id)")
        }
        .contextMenu {
            Button(read.label, systemImage: read.symbol, action: read.run).accessibilityIdentifier("brief-toggle-read")
            Button(archive.label, systemImage: archive.symbol, action: archive.run).accessibilityIdentifier("brief-toggle-archive")
        }
        .accessibilityAction(named: Text(read.label), read.run)
        .accessibilityAction(named: Text(archive.label), archive.run)
    }

    private func preview(_ card: DocCard) -> DocPreview? {
        preloadedPreviews[card.id] ?? previews["\(card.key)|\(card.version)"]
    }

    /// Reads the start of `card`'s document, once for each version of it. One
    /// that cannot be read shows its summary, and opening it says why.
    private func read(_ card: DocCard, in segment: DocSegment) async {
        let key = "\(card.key)|\(card.version)"
        guard preloadedPlans == nil, previews[key] == nil else { return }
        let preview: DocPreview
        do {
            switch segment {
            case .plans:
                let plan = try await index.readPlan(card.ref, store: store)
                preview = DocPreview(title: card.title, steps: plan.todos, text: plan.text ?? plan.summary)
            case .briefs:
                let brief = try await index.readBrief(card.ref, store: store)
                preview = DocPreview(title: card.title, text: brief.text ?? brief.summary)
            }
        } catch {
            guard !Task.isCancelled else { return }
            preview = DocPreview(title: card.title, text: card.summary)
        }
        previews[key] = preview
    }

    private func refresh() async {
        guard preloadedPlans == nil else { return }
        let asked = DocumentIndex.sources(store: store)
        await index.refresh(store: store)
        // A computer that answered knows which of its own briefs are left.
        for host in asked where index.errors[host] == nil && index.hasListed(host) {
            let own = index.briefs(hosts: [host]).filter { $0.owner == host }
            marks.prune(owner: host, keeping: Set(own.map(\.documentId)))
        }
    }
}

/// All, Unread and Archived: which briefs the list shows.
private struct BriefFilterBar: View {
    @Binding var filter: BriefMarkState.Filter
    let unread: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(BriefMarkState.Filter.allCases, id: \.self) { choice in
                let chosen = choice == filter
                Button {
                    filter = choice
                } label: {
                    Text(name(choice))
                        .font(.subheadline.weight(chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? Theme.Palette.card : Color.primary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(chosen ? Theme.Palette.accent : Color.clear, in: Capsule())
                        .overlay { if !chosen { Capsule().stroke(Theme.Palette.controlBorder, lineWidth: 1) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("brief-filter-\(choice.rawValue)")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func name(_ choice: BriefMarkState.Filter) -> String {
        switch choice {
        case .all: "All"
        case .unread: unread > 0 ? "Unread \(unread)" : "Unread"
        case .archived: "Archived"
        }
    }
}

private struct BriefSwipeAction {
    let label: String
    let symbol: String
    let run: () -> Void
}

/// A brief's card, swiped: right marks it read or unread, left archives it or
/// brings it back. The card follows the finger and the action shows behind it;
/// past the threshold, letting go does it.
private struct BriefSwipe<Content: View>: View {
    let leading: BriefSwipeAction
    let trailing: BriefSwipeAction
    @ViewBuilder var content: Content

    @State private var offset: CGFloat = 0
    /// Whether this drag is a swipe across: decided once, as it starts, so a scroll stays a scroll.
    @State private var across: Bool?

    private static var threshold: CGFloat { 64 }

    var body: some View {
        content
            .offset(x: offset)
            .background(alignment: offset > 0 ? .leading : .trailing) {
                if offset != 0 {
                    let action = offset > 0 ? leading : trailing
                    let armed = abs(offset) >= Self.threshold
                    VStack(spacing: 4) {
                        Image(systemName: action.symbol).font(.title3)
                        Text(action.label).font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(armed ? Color.primary : Theme.Palette.muted)
                    .frame(width: 84)
                    .multilineTextAlignment(.center)
                    .accessibilityHidden(true)
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 18)
                    .onChanged { drag in
                        if across == nil { across = abs(drag.translation.width) > abs(drag.translation.height) * 1.5 }
                        guard across == true else { return }
                        offset = max(-96, min(96, drag.translation.width))
                    }
                    .onEnded { _ in
                        let action = offset >= Self.threshold ? leading : offset <= -Self.threshold ? trailing : nil
                        across = nil
                        withAnimation(.snappy(duration: 0.2)) { offset = 0 }
                        action?.run()
                    })
    }
}

/// What Docs shows before there are any: a page drawn as one would look, and
/// what will be kept here.
private struct DocsEmpty: View {
    let segment: DocSegment

    var body: some View {
        VStack(spacing: 6) {
            DocsSketch(segment: segment)
                .padding(.bottom, 22)
            Text(segment == .plans ? "No plans yet" : "No briefs yet")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(segment == .plans
                ? "Plans your agents write show up here, with each step checked off as it’s done."
                : "Briefs your agents write show up here: what they found, and what they decided.")
                .font(.subheadline)
                .foregroundStyle(Theme.Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 290)
        .frame(maxWidth: .infinity)
        .padding(.top, 84)
    }
}

/// A plan's checked steps, or a brief's paragraphs, on a sheet with another behind it.
private struct DocsSketch: View {
    let segment: DocSegment

    var body: some View {
        ZStack {
            sheet.frame(width: 128, height: 148).rotationEffect(.degrees(7)).offset(x: 15, y: 3).opacity(0.6)
            sheet.frame(width: 128, height: 148)
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 13) {
                        line(62, height: 7, Color.primary.opacity(0.75))
                        if segment == .plans {
                            step("checkmark.circle.fill", 66, Theme.Palette.success)
                            step("checkmark.circle.fill", 50, Theme.Palette.success)
                            step("circle.dotted.circle", 70, Theme.Palette.accent)
                            step("circle", 42, Theme.Palette.subtle)
                        } else {
                            paragraph([96, 88, 60])
                            paragraph([92, 96, 40])
                        }
                    }
                    .padding(16)
                }
                .rotationEffect(.degrees(-3))
        }
        .frame(height: 168)
        .accessibilityHidden(true)
    }

    private var sheet: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Theme.Palette.card)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.Palette.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
    }

    private func line(_ width: CGFloat, height: CGFloat = 5, _ color: Color = Color.primary.opacity(0.14)) -> some View {
        Capsule().fill(color).frame(width: width, height: height)
    }

    private func step(_ symbol: String, _ width: CGFloat, _ color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(color).frame(width: 14)
            line(width)
        }
        .frame(height: 12)
    }

    private func paragraph(_ widths: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 7) { ForEach(widths, id: \.self) { line($0) } }
    }
}

enum DocSegment: String, CaseIterable {
    case plans, briefs
}
