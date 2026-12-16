import RiverPilotKit
import SwiftUI

/// Read-only Plans & Briefs: a root page that fetches them from the host on
/// appear, or the same page pushed for one host, and detail views that render Markdown.
struct DocsView: View {
    let model: AppModel
    var hostId: String?
    var preloadedPlans: [PlanSummary]?
    var preloadedBriefs: [BriefSummary]?
    var preloadedPreviews: [String: DocPreview] = [:]

    @State var segment = DocSegment.plans
    @State private var plans: [PlanSummary] = []
    @State private var briefs: [BriefSummary] = []
    /// The host has answered, so an empty list is known to be empty.
    @State private var loaded = false
    /// The host whose documents show: they stay while it is asked again.
    @State private var shownHost: String?
    /// Documents read so far, by `DocCard.version`.
    @State private var previews: [String: DocPreview] = [:]
    @State private var error: String?
    @State private var scrolled = false
    @Environment(\.dynamicTypeSize) private var textSize

    /// One document a row, so its caption has room.
    private var large: Bool { textSize.isAccessibilitySize }

    private var store: ThreadStore { model.store }
    private var resolvedHost: String? { hostId ?? model.selectedHost?.id }

    var body: some View {
        let host = resolvedHost.flatMap { store.host($0) }
        let supported = preloadedPlans != nil || host?.snapshot?.capabilities?.documents == true
        let waiting = preloadedPlans == nil && resolvedHost != nil && host?.snapshot == nil
        let page = ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if supported {
                    list
                } else if waiting {
                    ContentUnavailableView("Loading…", systemImage: "clock",
                        description: Text("Waiting for your computer to respond."))
                } else if resolvedHost != nil {
                    ContentUnavailableView("Update your computer", systemImage: "arrow.clockwise",
                        description: Text("Plans & Briefs require a newer River Pilot on your computer."))
                } else {
                    ContentUnavailableView("No computer connected", systemImage: "desktopcomputer",
                        description: Text("Connect to a River Pilot to see its plans and briefs."))
                }
            }
            .padding(.horizontal, Theme.Metrics.margin)
        }
        .contentMargins(.bottom, Theme.Metrics.dockClearance, for: .scrollContent)
        .onAppear { refresh() }
        .onChange(of: resolvedHost) { _, _ in refresh() }
        // A computer that answers after the page opened is asked then.
        .onChange(of: supported) { _, now in if now { refresh() } }
        .refreshable { refresh() }
        if hostId == nil {
            page.onScrolledPastHeader($scrolled).rootChrome(model: model, title: "Docs", scrolled: scrolled)
        } else {
            page.background(Theme.Palette.page).navigationTitle("Docs").navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private var list: some View {
        PillSwitch(selection: $segment, name: "docs", segments: [
            .init(value: .plans, title: "Plans"), .init(value: .briefs, title: "Briefs"),
        ])
        .padding(.top, 8)
        .padding(.bottom, 18)
        if let error {
            Text(error).foregroundStyle(Theme.Palette.error).font(.footnote)
        } else if !loaded {
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading…").foregroundStyle(Theme.Palette.muted)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        } else if segment == .plans ? plans.isEmpty : briefs.isEmpty {
            DocsEmpty(segment: segment)
        } else {
            let cards = segment == .plans ? plans.map(DocCard.init) : briefs.map(DocCard.init)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: large ? 300 : 150), spacing: 14, alignment: .top)], spacing: 22) {
                ForEach(cards) { card in
                    Button { open(card) } label: {
                        DocCardView(card: card, preview: preloadedPreviews[card.id] ?? previews[card.version])
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("\(segment == .plans ? "plan" : "brief")-\(card.id)")
                    // Read as its card comes on screen, so a long list opens at once.
                    .task(id: card.version) { await read(card, in: segment) }
                }
            }
            // Plans and briefs never hand a card's state to each other.
            .id(segment)
        }
    }

    private func open(_ card: DocCard) {
        guard let host = resolvedHost else { return }
        model.push(segment == .plans ? .plan(hostId: host, id: card.id) : .brief(hostId: host, id: card.id))
    }

    /// Reads the start of `card`'s document, once for each version of it. One
    /// that cannot be read shows its summary, and opening it says why.
    private func read(_ card: DocCard, in segment: DocSegment) async {
        guard preloadedPlans == nil, previews[card.version] == nil, let host = resolvedHost else { return }
        let preview: DocPreview
        do {
            switch segment {
            case .plans:
                let plan = try await store.call(host: host, "plan", args: ["id": .string(card.id)]).decode(PlanDetail.self)
                preview = DocPreview(title: card.title, steps: plan.todos, text: plan.text ?? plan.summary)
            case .briefs:
                let brief = try await store.call(host: host, "read_brief", args: ["id": .string(card.id)]).decode(BriefDetail.self)
                preview = DocPreview(title: card.title, text: brief.text ?? brief.summary)
            }
        } catch {
            guard !Task.isCancelled else { return }
            preview = DocPreview(title: card.title, text: card.summary)
        }
        guard resolvedHost == host else { return }
        previews[card.version] = preview
    }

    private func refresh() {
        if let preloadedPlans {
            plans = preloadedPlans
            briefs = preloadedBriefs ?? []
            loaded = true
            return
        }
        guard let host = resolvedHost else { return }
        error = nil
        if shownHost != host {
            shownHost = host
            loaded = false
            plans = []
            briefs = []
            previews = [:]
        }
        Task {
            do {
                let plansResult = try await store.call(host: host, "plans")
                guard resolvedHost == host else { return }
                var decoded = ((try? plansResult.decode([PlanSummary].self)) ?? decodePlans(plansResult))
                    .filter { $0.kind == "plan" || $0.kind == nil }
                var threadIndex: [String: String] = [:]
                if case .object(let obj) = plansResult {
                    if case .array(let arr) = obj["threads"] {
                        for t in arr {
                            if let id = t["id"]?.stringValue, let title = t["title"]?.stringValue {
                                threadIndex[id] = title
                            }
                        }
                    } else if case .object(let dict) = obj["threads"] {
                        for (id, val) in dict {
                            threadIndex[id] = val.stringValue ?? val["title"]?.stringValue ?? ""
                        }
                    }
                    for i in decoded.indices {
                        if decoded[i].threadTitle == nil, let tid = decoded[i].threadId,
                           let title = threadIndex[tid] {
                            decoded[i].threadTitle = title
                        }
                    }
                }
                plans = decoded
                let briefsResult = try await store.call(host: host, "read_brief", args: [:])
                guard resolvedHost == host else { return }
                briefs = decodeBriefs(briefsResult).map { brief in
                    var brief = brief
                    if brief.threadTitle == nil { brief.threadTitle = brief.threadId.flatMap { threadIndex[$0] } }
                    return brief
                }
                loaded = true
            } catch {
                guard resolvedHost == host else { return }
                // What showed before stays, rather than an error in its place.
                if !loaded { self.error = "Could not load: \(error.localizedDescription)" }
            }
        }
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

struct PlanSummary: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var state: String?
    var threadId: String?
    var threadTitle: String?
    var summary: String?
    var kind: String?
    var tasks: DocProgress?
    var at: String?
    var revision: Double?
}

struct BriefSummary: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var summary: String?
    var threadId: String?
    var threadTitle: String?
    var at: String?
    var revision: Double?
}

struct PlanDetail: Codable {
    var id: String
    var title: String?
    var summary: String?
    var text: String?
    var state: String?
    var threadId: String?
    var threadTitle: String?
    var todos: [PlanTask]?
    var kind: String?
}

struct PlanTask: Codable, Identifiable, Hashable {
    var id: String
    var content: String
    var status: String?
}

struct BriefDetail: Codable {
    var id: String
    var title: String?
    var summary: String?
    var text: String?
    var threadId: String?
    var threadTitle: String?
}

func decodePlans(_ value: JSONValue) -> [PlanSummary] {
    guard case .array(let items) = value else {
        if case .object(let obj) = value, case .array(let items) = obj["plans"] ?? obj["items"] ?? .null {
            return items.compactMap { decodePlanSummary($0) }
        }
        return []
    }
    return items.compactMap { decodePlanSummary($0) }
}

private func decodePlanSummary(_ value: JSONValue) -> PlanSummary? {
    guard case .object(let obj) = value,
          let id = obj["id"]?.stringValue, obj["trashed"]?.boolValue != true else { return nil }
    let tasks = obj["tasks"]
    return PlanSummary(
        id: id,
        title: obj["title"]?.stringValue ?? obj["name"]?.stringValue ?? "Untitled",
        state: obj["state"]?.stringValue,
        threadId: obj["threadId"]?.stringValue,
        threadTitle: obj["threadTitle"]?.stringValue,
        summary: obj["summary"]?.stringValue ?? obj["overview"]?.stringValue,
        kind: obj["kind"]?.stringValue,
        tasks: tasks?["total"]?.numberValue.map { DocProgress(done: Int(tasks?["done"]?.numberValue ?? 0), total: Int($0)) },
        at: obj["at"]?.stringValue,
        revision: obj["revision"]?.numberValue)
}

func decodeBriefs(_ value: JSONValue) -> [BriefSummary] {
    let items: [JSONValue]
    if case .array(let arr) = value {
        items = arr
    } else if case .object(let obj) = value, case .array(let arr) = obj["briefs"] ?? .null {
        items = arr
    } else {
        return []
    }
    return items.compactMap { item -> BriefSummary? in
        guard case .object(let obj) = item,
              let id = obj["id"]?.stringValue, obj["trashed"]?.boolValue != true else { return nil }
        return BriefSummary(
            id: id,
            title: obj["title"]?.stringValue ?? "Untitled",
            summary: obj["summary"]?.stringValue,
            threadId: obj["threadId"]?.stringValue,
            threadTitle: obj["threadTitle"]?.stringValue,
            at: obj["at"]?.stringValue,
            revision: obj["revision"]?.numberValue)
    }
}

struct PlanDetailView: View {
    let model: AppModel
    let hostId: String
    let planId: String
    var preloaded: PlanDetail?

    @State private var detail: PlanDetail?
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        ScrollView {
            if loading {
                ProgressView().padding()
            } else if let error {
                Text(error).foregroundStyle(Theme.Palette.error).padding()
            } else if let detail {
                planContent(detail)
            }
        }
        .background(Theme.Palette.page)
        .navigationTitle(detail?.title ?? "Plan")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let preloaded {
                detail = preloaded
                loading = false
            } else {
                load()
            }
        }
    }

    @ViewBuilder
    private func planContent(_ plan: PlanDetail) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title = plan.title {
                Text(title).font(.title2.weight(.bold))
            }
            if let state = plan.state {
                Text(state.capitalized)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(state == "completed" ? Theme.Palette.success.opacity(0.15) : Color.primary.opacity(0.07), in: Capsule())
            }
            if let summary = plan.summary, !summary.isEmpty {
                MarkdownView(text: summary)
            }
            if let todos = plan.todos, !todos.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Tasks").font(.headline)
                    ForEach(todos) { task in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: DocStep.symbol(task.status))
                                .font(.footnote)
                                .foregroundStyle(DocStep.color(task.status))
                                .frame(width: 16)
                            Text(task.content)
                                .font(.subheadline)
                                .strikethrough(task.status == "cancelled")
                                .foregroundStyle(task.status == "cancelled" ? .secondary : .primary)
                        }
                    }
                }
            }
            if let text = plan.text, !text.isEmpty {
                Divider()
                MarkdownView(text: text)
            }
        }
        .padding()
    }

    private func load() {
        loading = true
        Task {
            do {
                let result = try await model.store.call(host: hostId, "plan", args: ["id": .string(planId)])
                detail = try result.decode(PlanDetail.self)
            } catch {
                self.error = "Could not load plan: \(error.localizedDescription)"
            }
            loading = false
        }
    }
}

struct BriefDetailView: View {
    let model: AppModel
    let hostId: String
    let briefId: String
    var preloaded: BriefDetail?

    @State private var detail: BriefDetail?
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        ScrollView {
            if loading {
                ProgressView().padding()
            } else if let error {
                Text(error).foregroundStyle(Theme.Palette.error).padding()
            } else if let detail {
                briefContent(detail)
            }
        }
        .background(Theme.Palette.page)
        .navigationTitle(detail?.title ?? "Brief")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let preloaded {
                detail = preloaded
                loading = false
            } else {
                load()
            }
        }
    }

    @ViewBuilder
    private func briefContent(_ brief: BriefDetail) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title = brief.title {
                Text(title).font(.title2.weight(.bold))
            }
            if let summary = brief.summary, !summary.isEmpty {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let text = brief.text, !text.isEmpty {
                Divider()
                MarkdownView(text: text)
            }
        }
        .padding()
    }

    private func load() {
        loading = true
        Task {
            do {
                let result = try await model.store.call(host: hostId, "read_brief", args: ["id": .string(briefId)])
                detail = try result.decode(BriefDetail.self)
            } catch {
                self.error = "Could not load brief: \(error.localizedDescription)"
            }
            loading = false
        }
    }
}
