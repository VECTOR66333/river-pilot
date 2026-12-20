import RiverPilotKit
import SwiftUI

/// One search over every computer's threads, briefs, plans, pull requests and
/// recorded results, grouped by kind under a bar that stays in reach. Before
/// anything is typed it lists the recent results, newest first, so looking
/// back is one tab.
struct SearchView: View {
    let model: AppModel
    @State private var query: String
    @State private var scrolled = false

    init(model: AppModel, query: String = "") {
        self.model = model
        _query = State(initialValue: query)
    }

    var body: some View {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        ScrollView {
            Group {
                if typed.isEmpty { RecentResults(model: model) } else { FoundResults(model: model, query: typed) }
            }
            .padding(.top, 14)
            .padding(.horizontal, Theme.Metrics.margin)
        }
        .scrollDismissesKeyboard(.interactively)
        .contentMargins(.bottom, Theme.Metrics.dockClearance, for: .scrollContent)
        .onScrolledPastHeader($scrolled)
        .safeAreaInset(edge: .top, spacing: 0) {
            SearchField(text: $query, prompt: "Threads, briefs, plans, PRs…")
                // The system's bar keeps its own margin around its field.
                .padding(.horizontal, Theme.Metrics.margin - 8)
                .background(Theme.Palette.page)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Theme.Palette.border).frame(height: 0.5).opacity(scrolled ? 1 : 0)
                }
        }
        .rootChrome(model: model, title: "Search", scrolled: scrolled)
        // Asked again each time the page shows, and when a computer comes within reach.
        .task(id: DocumentIndex.sources(store: model.store)) { await model.documents.refresh(store: model.store) }
        .refreshable {
            async let dashboard: Void = model.dashboard.refresh(store: model.store)
            async let documents: Void = model.documents.refresh(store: model.store)
            _ = await (dashboard, documents)
        }
    }
}

/// What matches, the threads first.
private struct FoundResults: View {
    let model: AppModel
    let query: String

    var body: some View {
        let store = model.store
        let history = store.hosts.flatMap { host in
            (model.dashboard.snapshot(for: host, store: store)?.history ?? []).map { HostedHistory(hostId: host.id, entry: $0) }
        }
        let results = SearchResults(
            query, threads: Fleet.threads(
                hosts: store.hosts, backlog: true, orderingHost: model.orderingHost,
                preferredOrderingHost: model.unifiedOrderingHost, liveHosts: ThreadIndicators.liveHosts(store)),
            documents: model.documents.documents(store: store), pullRequests: model.dashboard.pullRequests(store: store), history: history)
        VStack(alignment: .leading, spacing: 0) {
            if results.isEmpty {
                if model.documents.firstLoad {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
            section("Threads", results.threads) { thread in
                Button { model.push(.thread(thread.key)) } label: {
                    let connection = ThreadIndicators.connectionLabel(store: store, host: thread.hostId)
                    AtDeadline(date: store.silentAt[thread.hostId]) { silent in
                        let mark = ThreadMark(thread.thread, alerts: thread.alerts, children: thread.childWork, silent: silent, live: connection == nil)
                        FleetRow(thread: thread, detail: detail(thread, connection: connection), chevron: true, plain: true, mark: mark)
                    }
                }
                .buttonStyle(.plain)
            }
            section("Briefs", results.briefs, row: document)
            section("Plans", results.plans, row: document)
            section("Pull requests", results.pullRequests) { PullRequestRow(model: model, hosted: $0, plain: true) }
            section("Results", results.history) { hosted in
                Button { model.push(.thread(hosted.key)) } label: { ResultRow(entry: hosted.entry) }
                    .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func section<Row: Identifiable>(_ title: String, _ rows: [Row], @ViewBuilder row: @escaping (Row) -> some View) -> some View {
        if !rows.isEmpty {
            SectionLabel(title: title, detail: "\(rows.count)")
            VStack(spacing: 0) {
                ForEach(rows) { item in
                    RowDivider(first: item.id == rows.first?.id, inset: 28)
                    row(item)
                }
            }
            .padding(.bottom, 28)
        }
    }

    private func document(_ document: HostedDocument) -> some View {
        Button {
            switch document.kind {
            case .plan: model.push(.plan(hostId: document.hostId, id: document.documentId))
            case .brief: model.push(.brief(hostId: document.hostId, id: document.documentId))
            }
        } label: {
            DocumentRow(document: document, detail: detail(document))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("found-\(document.documentId)")
    }

    private func matches(_ text: String?) -> Bool { SearchResults.matches(text, query) }

    /// Its warp and what it is doing, and the folder when only that matched.
    private func detail(_ thread: FleetThread, connection: String?) -> String {
        let folder = matches(thread.thread.title) || matches(thread.warpName) ? nil : thread.folder
        return [thread.warpName, folder, connection ?? thread.activity.label ?? (thread.thread.placement == .backlog ? "In the backlog" : nil)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// How far it is and its thread, or the summary when only that matched.
    private func detail(_ document: HostedDocument) -> String {
        if !matches(document.title), !matches(document.threadTitle), let summary = document.summary { return summary }
        return [document.progress, document.threadTitle].compactMap { $0 }.joined(separator: " · ")
    }
}

/// A plan or brief as a row: its title, its thread, and when it changed.
private struct DocumentRow: View {
    let document: HostedDocument
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: document.kind == .plan ? "checklist" : "doc.text")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(document.completed ? Theme.Palette.success : Theme.Palette.muted)
                .frame(width: 16)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(document.title)
                    .font(Theme.Typeface.rowTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !detail.isEmpty {
                    InlineText(detail).font(Theme.Typeface.detail).foregroundStyle(Theme.Palette.muted).lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            if let date = ISODate.parse(document.at) {
                Text(Theme.shortTime(date)).font(.footnote).foregroundStyle(Theme.Palette.subtle).monospacedDigit()
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The system's search bar, which SwiftUI offers only inside a navigation bar.
private struct SearchField: UIViewRepresentable {
    @Binding var text: String
    let prompt: String

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = prompt
        bar.autocorrectionType = .no
        bar.autocapitalizationType = .none
        bar.returnKeyType = .search
        bar.enablesReturnKeyAutomatically = false
        bar.searchTextField.accessibilityIdentifier = "search-field"
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.text = $text
        if bar.text != text { bar.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func searchBar(_ bar: UISearchBar, textDidChange value: String) { text.wrappedValue = value }
        func searchBarSearchButtonClicked(_ bar: UISearchBar) { bar.resignFirstResponder() }
    }
}
