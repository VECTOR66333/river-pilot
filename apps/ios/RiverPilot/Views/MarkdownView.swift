import RiverPilotKit
import SwiftUI

struct MarkdownView: View {
    let text: String
    /// As wide as the page; a message bubble is only as wide as its text.
    var fills = true

    var body: some View {
        let blocks = MarkdownParser.blocks(text)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(blocks) { block in
                MarkdownBlockView(block: block)
            }
        }
        .lineSpacing(3.5)
        .frame(maxWidth: fills ? .infinity : nil, alignment: .leading)
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .paragraph(_, let inline):
            InlineText(inline)
        case .heading(_, let level, let inline):
            InlineText(inline).font(level <= 1 ? .title3.weight(.semibold) : level == 2 ? .headline : .callout.weight(.semibold))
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
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Group {
                            if ordered {
                                Text("\(index + 1).").monospacedDigit().foregroundStyle(Theme.Palette.muted)
                            } else {
                                Circle().fill(Theme.Palette.muted).frame(width: 5, height: 5)
                                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3.5 }
                            }
                        }
                        .frame(minWidth: 12, alignment: ordered ? .trailing : .center)
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(item) { MarkdownBlockView(block: $0) }
                        }
                    }
                }
            }
        case .table(_, let header, let rows):
            MarkdownTable(header: header, rows: rows)
        case .rule:
            Divider()
        }
    }
}

private extension View {
    /// The one ground for what an agent sets apart from its text: code and tables.
    func outputCard() -> some View {
        background(Theme.Palette.card)
            .clipShape(Theme.shape(Theme.Radius.control + 2))
            .overlay(Theme.shape(Theme.Radius.control + 2).stroke(Theme.Palette.border, lineWidth: 0.5))
    }
}

/// Code under its language's name, with a button that copies it.
private struct CodeCard: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.flatMap { $0.isEmpty ? nil : $0 } ?? "code")
                    .font(Theme.Typeface.codeSmall).foregroundStyle(Theme.Palette.muted)
                Spacer(minLength: 12)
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
            }
            .padding(.leading, 14)
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code).font(Theme.Typeface.code).textSelection(.enabled).padding(.horizontal, 14).padding(.vertical, 12)
            }
        }
        .outputCard()
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            copied = false
        }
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
struct InlineText: View {
    let source: String

    init(_ source: String) {
        self.source = source
    }

    var body: some View {
        Group {
            if let attributed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                Text(attributed)
            } else {
                Text(source)
            }
        }
        .textSelection(.enabled)
        // Wraps, and is never cut short, however little height it is offered.
        .fixedSize(horizontal: false, vertical: true)
    }
}
