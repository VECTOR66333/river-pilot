import Foundation
import Markdown

/// Block-level Markdown the transcript renders. Inline content stays as
/// Markdown source so the view can hand it to `AttributedString(markdown:)`.
public enum MarkdownBlock: Hashable, Sendable, Identifiable {
    case paragraph(id: Int, inline: String)
    case picture(id: Int, path: String, label: String)
    case heading(id: Int, level: Int, inline: String)
    case code(id: Int, language: String?, text: String)
    case quote(id: Int, blocks: [MarkdownBlock])
    case list(id: Int, ordered: Bool, items: [[MarkdownBlock]])
    case table(id: Int, header: [String], rows: [[String]])
    case rule(id: Int)

    public var id: Int {
        switch self {
        case .paragraph(let id, _), .picture(let id, _, _), .heading(let id, _, _), .code(let id, _, _), .quote(let id, _),
            .list(let id, _, _), .table(let id, _, _), .rule(let id):
            id
        }
    }

    public func showsPicture(at path: String) -> Bool {
        switch self {
        case .picture(_, let source, _): source == path
        case .quote(_, let blocks): blocks.contains { $0.showsPicture(at: path) }
        case .list(_, _, let items): items.contains { $0.contains { $0.showsPicture(at: path) } }
        default: false
        }
    }
}

public enum MarkdownParser {
    public static func blocks(_ text: String) -> [MarkdownBlock] {
        let document = Document(parsing: text, options: [.parseBlockDirectives])
        var counter = 0
        return blocks(of: document.children, counter: &counter)
    }

    /// A task-list item's first paragraph, taken apart: whether its box is
    /// ticked, and the text after the box. Nil for any other text. The parser
    /// leads such a paragraph with "☑ " or "☐ ", which reads as it is
    /// wherever a view draws no mark of its own.
    public static func task(_ inline: String) -> (done: Bool, text: String)? {
        if inline.hasPrefix("☑ ") { return (true, String(inline.dropFirst(2))) }
        if inline.hasPrefix("☐ ") { return (false, String(inline.dropFirst(2))) }
        return nil
    }

    private static func blocks(of children: MarkupChildren, counter: inout Int) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        for child in children {
            counter += 1
            let id = counter
            switch child {
            case let paragraph as Paragraph:
                appendParagraph(paragraph, to: &result, counter: &counter)
            case let heading as Heading:
                result.append(.heading(id: id, level: heading.level, inline: inline(heading)))
            case let code as CodeBlock:
                var body = code.code
                if body.hasSuffix("\n") { body.removeLast() }
                result.append(.code(id: id, language: code.language, text: body))
            case let html as HTMLBlock:
                result.append(.code(id: id, language: "html", text: html.rawHTML))
            case let quote as BlockQuote:
                result.append(.quote(id: id, blocks: blocks(of: quote.children, counter: &counter)))
            case let list as UnorderedList:
                result.append(.list(id: id, ordered: false, items: items(of: list.children, counter: &counter)))
            case let list as OrderedList:
                result.append(.list(id: id, ordered: true, items: items(of: list.children, counter: &counter)))
            case let table as Table:
                let header: [String] = table.head.cells.map { inline($0) }
                let rows: [[String]] = table.body.rows.map { row in row.cells.map { inline($0) } }
                result.append(.table(id: id, header: header, rows: rows))
            case is ThematicBreak:
                result.append(.rule(id: id))
            default:
                let text = child.format()
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(.paragraph(id: id, inline: text))
                }
            }
        }
        return result
    }

    private static func items(of children: MarkupChildren, counter: inout Int) -> [[MarkdownBlock]] {
        children.compactMap { item in
            guard let item = item as? ListItem else { return nil }
            var blocks = blocks(of: item.children, counter: &counter)
            if let checked = item.checkbox {
                let marker = checked == .checked ? "☑ " : "☐ "
                if case .paragraph(let id, let inline) = blocks.first {
                    blocks[0] = .paragraph(id: id, inline: marker + inline)
                } else if case .picture = blocks.first {
                    counter += 1
                    blocks.insert(.paragraph(id: counter, inline: marker), at: 0)
                }
            }
            return blocks
        }
    }

    /// Split at pictures so prose, including text between adjacent screenshots, stays in order.
    private static func appendParagraph(_ paragraph: Paragraph, to blocks: inout [MarkdownBlock], counter: inout Int) {
        var text = ""
        let first = blocks.count
        func nextID() -> Int {
            if blocks.count > first { counter += 1 }
            return counter
        }
        func flush() {
            let inline = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            if !inline.isEmpty {
                let id = nextID()
                blocks.append(.paragraph(id: id, inline: inline))
            }
        }
        for child in paragraph.children {
            for piece in splitPictures(child) {
                switch piece {
                case .inline(let markup): text += inlineSource(markup)
                case .picture(let path, let label):
                    flush()
                    let id = nextID()
                    blocks.append(.picture(id: id, path: path, label: label))
                }
            }
        }
        if blocks.count == first {
            blocks.append(.paragraph(id: counter, inline: text))
        } else {
            flush()
        }
    }

    private enum Piece {
        case inline(Markup)
        case picture(String, String)
    }

    // Split the enclosing emphasis or link too, so one formatted span can contain
    // multiple pictures without moving the text between them ahead of both.
    private static func splitPictures(_ markup: Markup) -> [Piece] {
        if let image = markup as? Image {
            guard let source = image.source, let path = picturePath(source) else { return [.inline(image)] }
            let label = image.plainText.isEmpty ? (path as NSString).lastPathComponent : image.plainText
            return [.picture(path, label)]
        }
        guard markup.childCount > 0 else { return [.inline(markup)] }
        var result: [Piece] = []
        var run: [Markup] = []
        func flush() {
            guard !run.isEmpty else { return }
            result.append(.inline(markup.withUncheckedChildren(run)))
            run.removeAll()
        }
        for child in markup.children {
            for piece in splitPictures(child) {
                switch piece {
                case .inline(let node): run.append(node)
                case .picture(_, let label):
                    if markup is Link && markup.childCount == 1 { run.append(Text(label)) }
                    flush()
                    result.append(piece)
                }
            }
        }
        guard !result.isEmpty else { return [.inline(markup)] }
        flush()
        return result
    }

    /// A drive followed by a separator is absolute even when the phone has no thread folder.
    public static func isWindowsDrivePath(_ path: String) -> Bool {
        guard let drive = path.first, drive.isASCII, drive.isLetter else { return false }
        let suffix = path.dropFirst()
        return suffix.hasPrefix(":/") || suffix.hasPrefix(":\\")
    }

    // Match the host's local Markdown references. A file URL names a path on the
    // computer, never a URL to fetch or a file to open on the phone.
    private static func picturePath(_ source: String) -> String? {
        let target = String(source.prefix { $0 != "#" })
        var path = target.removingPercentEncoding ?? target
        if let url = URLComponents(string: target), url.scheme?.lowercased() == "file" {
            guard url.host == "" || url.host?.lowercased() == "localhost", url.path.hasPrefix("/") else { return nil }
            path = url.path
            if isWindowsDrivePath(String(path.dropFirst())) { path.removeFirst() }
        }
        guard !path.isEmpty, !path.hasPrefix("//"), !path.hasPrefix("\\\\"),
            !path.contains(where: { $0.isNewline || $0 == "\0" }),
            isWindowsDrivePath(path) || URLComponents(string: path)?.scheme == nil else { return nil }
        return path
    }

    private static func inline(_ markup: Markup) -> String {
        markup.children.map(inlineSource).joined()
    }

    private static func inlineSource(_ child: Markup) -> String {
        switch child {
        case is SoftBreak: return " "
        case is LineBreak: return "\n"
        case let image as Image: return image.plainText.isEmpty ? (image.source ?? "image") : image.plainText
        // Apart from its parent, or it brings a list's indent or a quote's mark along.
        default: return child.detachedFromParent.format()
        }
    }
}
