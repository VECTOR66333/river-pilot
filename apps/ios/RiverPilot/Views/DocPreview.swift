import RiverPilotKit
import SwiftUI

/// What a document's card shows besides its page: all of it from the list, so it needs no document read.
struct DocCard: Identifiable, Hashable {
    let id: String
    let title: String
    var thread: String?
    var summary: String?
    var progress: DocProgress?
    var completed = false
    var at: String?
    var revision: Double?
    /// The computer asked for the document, and the one that owns it: empty for a card drawn from nothing.
    var host = ""
    var owner = ""
    /// The owner's name, when more than one computer's documents share the list.
    var computer: String?

    /// The version a preview was read for: a changed document is read again.
    var version: String { "\(id)|\(revision ?? 0)|\(at ?? "")" }
    /// The card among every computer's.
    var key: String { "\(owner)|\(id)" }
    var ref: DocRef { DocRef(host: host, id: id) }

    init(_ plan: PlanSummary) {
        self.init(id: plan.id, title: plan.title, thread: plan.threadTitle, summary: plan.summary, progress: plan.tasks,
            completed: plan.state == "completed", at: plan.at, revision: plan.revision)
    }

    init(_ brief: BriefSummary) {
        self.init(id: brief.id, title: brief.title, thread: brief.threadTitle, summary: brief.summary, at: brief.at, revision: brief.revision)
    }

    init(_ plan: Listed<PlanSummary>, computer: String? = nil) {
        self.init(plan.doc)
        (host, owner, self.computer) = (plan.host, plan.owner, computer)
    }

    init(_ brief: Listed<BriefSummary>, computer: String? = nil) {
        self.init(brief.doc)
        (host, owner, self.computer) = (brief.host, brief.owner, computer)
    }

    private init(
        id: String, title: String, thread: String?, summary: String?, progress: DocProgress? = nil, completed: Bool = false,
        at: String?, revision: Double?
    ) {
        (self.id, self.title, self.thread, self.summary) = (id, title, thread, summary)
        (self.progress, self.completed, self.at, self.revision) = (progress, completed, at, revision)
    }
}

/// A plan's steps done, of those not dropped.
struct DocProgress: Codable, Hashable {
    var done: Int
    var total: Int
}

/// The start of a document, as much as its card has room for.
struct DocPreview: Equatable {
    struct Line: Equatable {
        var text: String
        var heading = false
    }

    var steps: [PlanTask] = []
    var lines: [Line] = []

    /// More than fits on a card is never parsed or laid out.
    private static let limit = 8
    private static let characters = 1200

    init(title: String, steps: [PlanTask]? = nil, text: String?) {
        self.steps = Array((steps ?? []).filter { $0.status != "cancelled" }.prefix(Self.limit))
        guard self.steps.isEmpty, let text else { return }
        for block in MarkdownParser.blocks(String(text.prefix(Self.characters))) {
            lines += Self.lines(block)
            if lines.count > Self.limit { break }
        }
        // The card shows the title already.
        if let first = lines.first, first.heading, first.text == title { lines.removeFirst() }
        lines = Array(lines.prefix(Self.limit))
    }

    private static func lines(_ block: MarkdownBlock) -> [Line] {
        switch block {
        case .paragraph(_, let inline): [Line(text: plain(inline))]
        case .picture(_, _, let label): [Line(text: label)]
        case .heading(_, _, let inline): [Line(text: plain(inline), heading: true)]
        case .code(_, _, let text): [Line(text: text)]
        case .quote(_, let blocks): blocks.flatMap(lines)
        case .list(_, let ordered, let items):
            items.prefix(limit).enumerated().flatMap { index, item in
                item.flatMap(lines).enumerated().map { at, line in
                    Line(text: at == 0 ? "\(ordered ? "\(index + 1)." : "•") \(line.text)" : line.text)
                }
            }
        case .table(_, let header, let rows): ([header] + rows.prefix(limit)).map { Line(text: $0.map(plain).joined(separator: "  ")) }
        case .rule: []
        }
    }

    private static func plain(_ inline: String) -> String {
        guard let text = try? AttributedString(markdown: inline, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return inline }
        return String(text.characters).trimmingCharacters(in: .whitespaces)
    }
}

/// A document in the Docs grid: its page as it starts, then the thread it
/// came from, how far it got and when it last changed.
struct DocCardView: View {
    let card: DocCard
    /// `nil` until the document is read.
    let preview: DocPreview?
    /// A brief not yet read: a dot beside its name, which is set heavier.
    var unread = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            page
                .frame(height: 196)
                .padding(.bottom, 7)
                .accessibilityHidden(true)
            HStack(spacing: 5) {
                if unread {
                    Circle().fill(Theme.Palette.unread).frame(width: 7, height: 7)
                }
                Text(card.thread ?? card.title)
                    .font(.subheadline.weight(unread ? .semibold : .medium))
                    .lineLimit(1)
            }
            HStack(spacing: 4) {
                if let status {
                    Image(systemName: status.symbol).foregroundStyle(status.color)
                    Text(status.words).foregroundStyle(status.color)
                }
                if let caption {
                    Text(status == nil ? caption : "· \(caption)").foregroundStyle(Theme.Palette.muted)
                }
            }
            .font(.caption)
            .lineLimit(1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [card.title, card.thread, unread ? "Unread" : nil, status?.words, changed, card.computer].compactMap { $0 }.joined(separator: ", "))
    }

    /// When it last changed, and on which computer when there are several.
    private var caption: String? {
        let parts = [changed, card.computer].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var changed: String? { ISODate.parse(card.at).map { Theme.shortTime($0) } }

    private var status: (symbol: String, words: String, color: Color)? {
        if card.completed { return ("checkmark.circle.fill", "Done", Theme.Palette.success) }
        guard let progress = card.progress, progress.total > 0 else { return nil }
        return ("circle.dotted.circle", "\(progress.done) of \(progress.total)", Theme.Palette.muted)
    }

    /// Print at a page's scale: its size is the drawing's, whatever the text size.
    private var page: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(card.title)
                .font(.system(size: 11, weight: .bold))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 1)
            if let preview {
                ForEach(Array(preview.steps.enumerated()), id: \.offset) { _, step in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: DocStep.symbol(step.status)).foregroundStyle(DocStep.color(step.status))
                        Text(step.content)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(step.status == "completed" ? Theme.Palette.muted : .primary)
                    }
                }
                ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text)
                        .fontWeight(line.heading ? .semibold : .regular)
                        .foregroundStyle(.primary.opacity(line.heading ? 1 : 0.8))
                        // Whole lines, cut by the page's foot and not by an ellipsis.
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ForEach([0.95, 0.8, 0.9, 0.5], id: \.self) { share in
                    Capsule().fill(Color.primary.opacity(0.08)).frame(height: 5)
                        .containerRelativeFrame(.horizontal) { width, _ in width * 0.34 * share }
                }
            }
        }
        .font(.system(size: 9))
        .multilineTextAlignment(.leading)
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        // A page that goes on fades at its foot.
        .mask(LinearGradient(stops: [.init(color: .black, location: 0.74), .init(color: .clear, location: 0.98)], startPoint: .top, endPoint: .bottom))
        .background(Theme.Palette.card)
        .clipShape(Theme.shape(14))
        .overlay(Theme.shape(14).stroke(Theme.Palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 4)
    }
}

/// How a plan's step is marked, on its card and in the plan.
enum DocStep {
    static func symbol(_ status: String?) -> String {
        switch status {
        case "completed": "checkmark.circle.fill"
        case "in_progress": "circle.dotted.circle"
        case "cancelled": "xmark.circle"
        default: "circle"
        }
    }

    static func color(_ status: String?) -> Color {
        switch status {
        case "completed": Theme.Palette.success
        case "in_progress": Theme.Palette.accent
        default: Theme.Palette.muted
        }
    }
}
