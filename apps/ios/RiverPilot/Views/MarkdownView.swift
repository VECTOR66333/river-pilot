import RiverPilotKit
import SwiftUI

struct MarkdownView: View {
    let text: String
    /// As wide as the page; a message bubble is only as wide as its text.
    var fills = true
    @Environment(\.findQuery) private var findQuery
    @Environment(\.referenceContext) private var references

    var body: some View {
        let blocks = MarkdownCache.blocks(text)
        let found = findQuery.flatMap { query in blocks.first { $0.holds(query) }?.id }
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks) { block in
                MarkdownBlockView(block: block)
                    // Where the conversation scrolls to: the first block that holds the text being found.
                    .background { if block.id == found { Color.clear.id(FindMark.anchor) } }
            }
        }
        .lineSpacing(3.5)
        .frame(maxWidth: fills ? .infinity : nil, alignment: .leading)
        .opensReferences(references)
    }
}

/// What a text parses to, kept while there is room: a message is parsed once, not each time it is drawn.
@MainActor
enum MarkdownCache {
    private final class Box<Value>: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private static let parsed: NSCache<NSString, Box<[MarkdownBlock]>> = {
        let cache = NSCache<NSString, Box<[MarkdownBlock]>>()
        cache.totalCostLimit = 8_000_000
        return cache
    }()
    private static let inlines: NSCache<NSString, Box<AttributedString>> = {
        let cache = NSCache<NSString, Box<AttributedString>>()
        cache.countLimit = 2_000
        return cache
    }()

    static func blocks(_ text: String) -> [MarkdownBlock] {
        let key = text as NSString
        if let hit = parsed.object(forKey: key) { return hit.value }
        let blocks = MarkdownParser.blocks(text)
        parsed.setObject(Box(blocks), forKey: key, cost: text.utf8.count)
        return blocks
    }

    static func inline(_ source: String, linking: Bool, make: () -> AttributedString?) -> AttributedString? {
        let key = "\(linking ? "1" : "0")\(source)" as NSString
        if let hit = inlines.object(forKey: key) { return hit.value }
        guard let made = make() else { return nil }
        inlines.setObject(Box(made), forKey: key)
        return made
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    @Environment(\.attachmentSource) private var source

    var body: some View {
        switch block {
        case .paragraph(_, let inline):
            InlineText(inline)
        case .picture(_, let path, let label):
            if let source, source.reads(path) {
                ChatPictureView(source: source, path: path, label: label)
            } else {
                Text(verbatim: label).foregroundStyle(.secondary)
            }
        case .heading(_, let level, let inline):
            InlineText(inline).font(level <= 1 ? .title3.weight(.bold) : level == 2 ? .headline : .callout.weight(.semibold))
        case .code(_, let language, let code):
            CodeCard(language: language, code: code)
        case .quote(_, let blocks):
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(blocks) { MarkdownBlockView(block: $0) }
                }
            }
        case .list(_, let ordered, let items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let task = Self.task(item)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if let task {
                                TaskMark(done: task.done)
                            } else if ordered {
                                Text("\(index + 1).").monospacedDigit().foregroundStyle(Theme.Palette.muted)
                            } else {
                                Circle().fill(Theme.Palette.muted).frame(width: 5, height: 5)
                                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3.5 }
                            }
                        }
                        .frame(minWidth: 12, alignment: ordered && task == nil ? .trailing : .center)
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(task?.blocks ?? item) { MarkdownBlockView(block: $0) }
                        }
                        .foregroundStyle(task?.done == true ? Theme.Palette.muted : Color.primary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(task.map { $0.done ? "Done" : "Not done" } ?? "")
                }
            }
        case .table(_, let header, let rows):
            MarkdownTable(header: header, rows: rows)
        case .rule:
            Divider()
        }
    }

    /// A task-list item: whether it is done, and its blocks without the box the parser wrote.
    private static func task(_ item: [MarkdownBlock]) -> (done: Bool, blocks: [MarkdownBlock])? {
        guard case .paragraph(let id, let inline) = item.first, let task = MarkdownParser.task(inline) else { return nil }
        if task.text.isEmpty { return (task.done, Array(item.dropFirst())) }
        return (task.done, [.paragraph(id: id, inline: task.text)] + item.dropFirst())
    }
}

/// A task's box, drawn: empty, or filled with its tick.
private struct TaskMark: View {
    let done: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(done ? Theme.Palette.success.opacity(0.9) : Color.clear)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(done ? Color.clear : Theme.Palette.controlBorder, lineWidth: 1.5)
            if done {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(Theme.Palette.card)
            }
        }
        .frame(width: 15, height: 15)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2.5 }
        .accessibilityHidden(true)
    }
}

/// Code under its language's name, in its colours. Its header wraps the
/// lines, opens the code on the whole screen, and copies it. A long block
/// shows its start here and the rest on that screen.
private struct CodeCard: View {
    let language: String?
    let code: String
    @State private var copied = false
    @State private var wrap = false
    @State private var whole = false
    @State private var coloured: AttributedString?
    @Environment(\.findQuery) private var findQuery

    /// The most lines a block shows in the conversation.
    private static let lines = 60

    var body: some View {
        let head = Self.head(code)
        let name = language.flatMap { $0.isEmpty ? nil : $0 }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(name ?? "code")
                    .font(Theme.Typeface.codeSmall).foregroundStyle(Theme.Palette.muted)
                Spacer(minLength: 12)
                CardGlyphButton(title: wrap ? "Do not wrap lines" : "Wrap lines", symbol: "arrow.turn.down.left", identifier: "code-wrap", on: wrap) {
                    wrap.toggle()
                }
                .accessibilityValue(wrap ? "On" : "Off")
                CardGlyphButton(title: "Open on the whole screen", symbol: "arrow.up.left.and.arrow.down.right", identifier: "code-whole") {
                    whole = true
                }
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.footnote).foregroundStyle(Theme.Palette.muted)
                        .frame(width: 44, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied" : "Copy code")
                .accessibilityIdentifier("code-copy")
            }
            .padding(.leading, 14)
            Divider()
            if wrap {
                text(head.text)
            } else {
                ScrollView(.horizontal, showsIndicators: false) { text(head.text) }
            }
            if head.more > 0 {
                Divider()
                Button {
                    whole = true
                } label: {
                    Text("Show all \(head.total) lines")
                        .font(.footnote.weight(.medium)).foregroundStyle(Theme.Palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("code-show-all")
            }
        }
        .outputCard()
        .task(id: head.text) {
            guard name != nil, CodeHighlight.cached(head.text, language: name) == nil else { return }
            coloured = await CodeHighlight.text(head.text, language: name)
        }
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
        .fullScreenCover(isPresented: $whole) {
            CodeScreen(title: name ?? "Code", content: .code(code, language: name, first: 1, marked: nil))
        }
    }

    private func text(_ head: String) -> some View {
        var shown = CodeHighlight.cached(head, language: language) ?? coloured ?? AttributedString(head)
        if let findQuery { FindMark.mark(findQuery, in: &shown, with: Theme.Palette.warning.opacity(0.4)) }
        return Text(shown)
            .font(Theme.Typeface.code).textSelection(.enabled)
            .fixedSize(horizontal: !wrap, vertical: true)
            .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 12)
    }

    /// The first `lines` lines of `code`, and how many it has in all.
    private static func head(_ code: String) -> (text: String, total: Int, more: Int) {
        var total = 1
        var cut: String.Index?
        for index in code.utf8.indices where code.utf8[index] == 0x0A {
            if total == lines { cut = index }
            total += 1
        }
        // A few lines over are shown rather than put behind a button.
        guard let cut, total > lines + 8 else { return (code, total, 0) }
        return (String(code[..<cut]), total, total - lines)
    }
}

/// A table across the page, its columns sharing the width; one too wide for it scrolls sideways.
private struct MarkdownTable: View {
    let header: [String]
    let rows: [[String]]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal, showsIndicators: false) { grid }
        }
        .outputCard()
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                    self.cell(cell).font(Theme.Typeface.detail.weight(.semibold)).foregroundStyle(Theme.Palette.muted)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        self.cell(cell).font(Theme.Typeface.body).monospacedDigit()
                    }
                }
            }
        }
    }

    private func cell(_ text: String) -> some View {
        InlineText(text)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Inline Markdown through Foundation's parser; falls back to plain text.
/// Where the conversation can open what text points at, the file paths,
/// thread, plan and brief names and web addresses in it are links.
struct InlineText: View {
    let source: String

    @Environment(\.findQuery) private var findQuery
    @Environment(\.referenceContext) private var references

    init(_ source: String) {
        self.source = source
    }

    var body: some View {
        Group {
            if let attributed = Self.attributed(source, finding: findQuery, linking: references != nil) {
                Text(attributed)
            } else {
                Text(source)
            }
        }
        .textSelection(.enabled)
        // Wraps, and is never cut short, however little height it is offered.
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func attributed(_ source: String, finding query: String?, linking: Bool) -> AttributedString? {
        guard var text = MarkdownCache.inline(source, linking: linking, make: { parsed(source, linking: linking) }) else { return nil }
        FindMark.mark(query, in: &text, with: Theme.Palette.warning.opacity(0.4))
        return text
    }

    private static func parsed(_ source: String, linking: Bool) -> AttributedString? {
        guard var text = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return nil }
        var links: [(Range<AttributedString.Index>, URL)] = []
        for run in text.runs {
            let code = run.inlinePresentationIntent?.contains(.code) == true
            if code { text[run.range].backgroundColor = Theme.Palette.code }
            guard linking, run.link == nil else { continue }
            let words = String(text[run.range].characters)
            if code {
                if let url = TextReference(target: words, bareFile: true)?.url { links.append((run.range, url)) }
                continue
            }
            for found in TextReference.scan(words) {
                guard let url = found.reference.url else { continue }
                let characters = text.characters
                let start = characters.index(run.range.lowerBound, offsetBy: words.distance(from: words.startIndex, to: found.range.lowerBound))
                let end = characters.index(start, offsetBy: words.distance(from: found.range.lowerBound, to: found.range.upperBound))
                links.append((start..<end, url))
            }
        }
        for (range, url) in links { text[range].link = url }
        return text
    }
}
