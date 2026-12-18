import Foundation

/// What a stretch of code is, for its colour.
public enum CodeTokenKind: Hashable, Sendable {
    case plain, keyword, string, number, comment, type, property, inserted, deleted
}

/// A stretch of code of one kind. The runs of a text, in order, are the text.
public struct CodeRun: Hashable, Sendable {
    public let kind: CodeTokenKind
    public let text: Substring

    public init(kind: CodeTokenKind, text: Substring) {
        self.kind = kind
        self.text = text
    }
}

/// A small tokenizer for the languages agents write most: enough to tell
/// keywords, strings, numbers, comments and type names apart. It reads
/// bytes once and never fails: text it does not know stays plain.
public enum CodeTokenizer {
    /// Text longer than this is not coloured.
    public static let limit = 200_000

    /// The runs of `code`; one plain run for a language it does not know.
    public static func runs(_ code: String, language: String?) -> [CodeRun] {
        guard !code.isEmpty else { return [] }
        guard let syntax = Syntax.named(language), code.utf8.count <= limit else {
            return [CodeRun(kind: .plain, text: code[...])]
        }
        let bytes = Array(code.utf8)
        let spans = syntax.isDiff ? diff(bytes) : scan(bytes, syntax)
        var runs: [CodeRun] = []
        runs.reserveCapacity(spans.count)
        let utf8 = code.utf8
        var index = utf8.startIndex
        var at = 0
        for span in spans where span.end > span.start {
            let start = utf8.index(index, offsetBy: span.start - at)
            let end = utf8.index(start, offsetBy: span.end - span.start)
            runs.append(CodeRun(kind: span.kind, text: code[start..<end]))
            index = end
            at = span.end
        }
        return runs
    }

    /// The runs line by line: a run that spans lines is cut at each line end,
    /// and the line ends themselves are left out.
    public static func lines(_ runs: [CodeRun]) -> [[CodeRun]] {
        var lines: [[CodeRun]] = [[]]
        for run in runs {
            var rest = run.text
            while let newline = rest.firstIndex(of: "\n") {
                if newline > rest.startIndex { lines[lines.count - 1].append(CodeRun(kind: run.kind, text: rest[..<newline])) }
                lines.append([])
                rest = rest[rest.index(after: newline)...]
            }
            if !rest.isEmpty { lines[lines.count - 1].append(CodeRun(kind: run.kind, text: rest)) }
        }
        return lines
    }

    /// The language a file's name says it holds, as a fence would name it.
    public static func language(forPath path: String) -> String? {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        switch name.lowercased() {
        case "dockerfile", "makefile", "justfile": return "sh"
        default: break
        }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        return String(name[name.index(after: dot)...]).lowercased()
    }

    // MARK: - Scanning

    struct Span: Equatable {
        var kind: CodeTokenKind
        var start: Int
        var end: Int
    }

    private static func scan(_ b: [UInt8], _ syntax: Syntax) -> [Span] {
        var spans: [Span] = []
        var i = 0
        let n = b.count
        func emit(_ kind: CodeTokenKind, _ start: Int, _ end: Int) {
            guard end > start else { return }
            if kind == .plain, let last = spans.last, last.kind == .plain, last.end == start {
                spans[spans.count - 1].end = end
            } else {
                spans.append(Span(kind: kind, start: start, end: end))
            }
        }
        func matches(_ text: [UInt8], at index: Int) -> Bool {
            guard index + text.count <= n else { return false }
            for (offset, byte) in text.enumerated() where b[index + offset] != byte { return false }
            return true
        }
        func lineEnd(_ from: Int) -> Int {
            var j = from
            while j < n, b[j] != 0x0A { j += 1 }
            return j
        }
        /// The next byte that is not a space or tab, at or after `from`.
        func next(_ from: Int) -> UInt8? {
            var j = from
            while j < n, b[j] == 0x20 || b[j] == 0x09 { j += 1 }
            return j < n ? b[j] : nil
        }
        scanning: while i < n {
            let c = b[i]
            if let block = syntax.block, matches(block.open, at: i) {
                var j = i + block.open.count
                while j < n, !matches(block.close, at: j) { j += 1 }
                let end = min(n, j + block.close.count)
                emit(.comment, i, end)
                i = end
                continue
            }
            for prefix in syntax.line where matches(prefix, at: i) {
                // `#` opens a comment only at a line's start or after a space: `$#` and `a#b` are not.
                if prefix == [0x23], i > 0, !isSpace(b[i - 1]) { break }
                let end = lineEnd(i)
                emit(.comment, i, end)
                i = end
                continue scanning
            }
            if syntax.quotes.contains(c) {
                let start = i
                if syntax.triple, i + 2 < n, b[i + 1] == c, b[i + 2] == c {
                    var j = i + 3
                    while j < n, !(b[j] == c && j + 2 < n && b[j + 1] == c && b[j + 2] == c) { j += 1 }
                    i = min(n, j + 3)
                } else {
                    var j = i + 1
                    let multiline = c == 0x60
                    while j < n, b[j] != c {
                        if b[j] == 0x5C { j += 1 } else if b[j] == 0x0A, !multiline { break }
                        j += 1
                    }
                    i = min(n, j < n && b[j] == c ? j + 1 : j)
                }
                let key = syntax.key.map { next(i) == $0 } ?? false
                emit(key && syntax.stringKeys ? .property : .string, start, i)
                continue
            }
            if isDigit(c), i == 0 || !isWord(b[i - 1]) {
                var j = i + 1
                while j < n, isWord(b[j]) || (b[j] == 0x2E && j + 1 < n && isDigit(b[j + 1])) { j += 1 }
                emit(.number, i, j)
                i = j
                continue
            }
            if isWordStart(c) || (syntax.markup && c == 0x3C) {
                var start = i
                var j = i
                if syntax.markup, c == 0x3C {
                    // A tag's name, after `<` or `</`.
                    j += 1
                    if j < n, b[j] == 0x2F { j += 1 }
                    emit(.plain, i, j)
                    start = j
                    guard j < n, isWordStart(b[j]) else {
                        i = j
                        continue
                    }
                }
                while j < n, isWord(b[j]) || (syntax.dashed && b[j] == 0x2D) { j += 1 }
                let word = String(decoding: b[start..<j], as: UTF8.self)
                let kind: CodeTokenKind
                if syntax.markup {
                    kind = start > i ? .keyword : next(j) == 0x3D ? .property : .plain
                } else if syntax.keywords.contains(syntax.folds ? word.lowercased() : word) {
                    kind = .keyword
                } else if let key = syntax.key, !syntax.stringKeys, next(j) == key, key != 0x3A || (j < n && b[j] == 0x3A) {
                    kind = .property
                } else if syntax.types, b[start] >= 0x41, b[start] <= 0x5A {
                    kind = .type
                } else {
                    kind = .plain
                }
                emit(kind, start, j)
                i = j
                continue
            }
            emit(.plain, i, i + 1)
            i += 1
        }
        return spans
    }

    private static func diff(_ b: [UInt8]) -> [Span] {
        var spans: [Span] = []
        var i = 0
        while i < b.count {
            var j = i
            while j < b.count, b[j] != 0x0A { j += 1 }
            let end = min(b.count, j + 1)
            let kind: CodeTokenKind
            switch b[i] {
            case 0x2B: kind = .inserted
            case 0x2D: kind = .deleted
            case 0x40: kind = .keyword
            default: kind = .plain
            }
            spans.append(Span(kind: kind, start: i, end: end))
            i = end
        }
        return spans
    }

    private static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
    private static func isWordStart(_ c: UInt8) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c >= 0x80
    }
    private static func isWord(_ c: UInt8) -> Bool { isWordStart(c) || isDigit(c) }
}

/// How one family of languages is written.
struct Syntax: Sendable {
    var keywords: Set<String> = []
    /// What opens a comment that runs to the line's end.
    var line: [[UInt8]] = []
    var block: (open: [UInt8], close: [UInt8])?
    var quotes: Set<UInt8> = [0x22]
    /// Three quotes open a string that spans lines.
    var triple = false
    /// A name with a capital first letter is a type.
    var types = true
    /// Keywords are matched whatever their case.
    var folds = false
    /// The byte after a name that makes it a key: `:` or `=`.
    var key: UInt8?
    /// Keys are strings, as in JSON.
    var stringKeys = false
    /// Names may hold dashes, as in CSS.
    var dashed = false
    var markup = false
    var isDiff = false

    private static func words(_ text: String) -> Set<String> { Set(text.split(separator: " ").map(String.init)) }
    private static let slashes: [UInt8] = Array("//".utf8)
    private static let star = (open: Array("/*".utf8), close: Array("*/".utf8))
    private static let hash: [UInt8] = [0x23]

    private static func cLike(_ keywords: String, quotes: Set<UInt8> = [0x22, 0x27], triple: Bool = false) -> Syntax {
        Syntax(keywords: words(keywords), line: [slashes], block: star, quotes: quotes, triple: triple)
    }

    private static let swift = cLike(
        "actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate final for func guard if import in indirect init inout internal is isolated lazy let mutating nil nonisolated open operator override private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws true try typealias var weak where while",
        quotes: [0x22], triple: true)
    private static let rust = cLike(
        "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while",
        quotes: [0x22])
    private static let script = cLike(
        "abstract any as async await boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in instanceof interface keyof let namespace new null number of private protected public readonly return set static string super switch this throw true try type typeof undefined var void while yield",
        quotes: [0x22, 0x27, 0x60])
    private static let go = cLike(
        "break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var",
        quotes: [0x22, 0x27, 0x60])
    private static let c = cLike(
        "abstract auto bool boolean break byte case catch char class const constexpr continue data default delete do double else enum explicit extends extern false final finally float for fun friend goto if implements import in inline int interface internal is long namespace new null nullptr object operator override package private protected public return sealed short signed sizeof static struct super switch template this throw throws true try typedef typename union unsigned using val var virtual void volatile when while",
        triple: false)
    private static let python = Syntax(
        keywords: words(
            "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield self"),
        line: [hash], quotes: [0x22, 0x27], triple: true)
    private static let ruby = Syntax(
        keywords: words(
            "alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo require rescue retry return self super then true undef unless until when while yield"),
        line: [hash], quotes: [0x22, 0x27])
    private static let shell = Syntax(
        keywords: words(
            "if then else elif fi for while until do done case esac in function return exit export local readonly set unset source echo cd"),
        line: [hash], quotes: [0x22, 0x27, 0x60], types: false)
    private static let yaml = Syntax(
        keywords: words("true false null yes no on off"), line: [hash], quotes: [0x22, 0x27], types: false, key: 0x3A, dashed: true)
    private static let toml = Syntax(
        keywords: words("true false"), line: [hash], quotes: [0x22, 0x27], triple: true, types: false, key: 0x3D, dashed: true)
    private static let json = Syntax(
        keywords: words("true false null"), line: [slashes], quotes: [0x22], types: false, key: 0x3A, stringKeys: true)
    private static let sql = Syntax(
        keywords: words(
            "add all alter and as asc begin between by case commit constraint create database default delete desc distinct drop else end exists foreign from group having if in index inner insert into is join key left like limit not null on or order outer primary references right rollback select set table then union unique update values view when where with"),
        line: [Array("--".utf8)], block: star, quotes: [0x27, 0x22], types: false, folds: true)
    private static let css = Syntax(
        keywords: words("important media import supports keyframes from to"), block: star, quotes: [0x22, 0x27], types: false, key: 0x3A,
        dashed: true)
    private static let markup = Syntax(
        block: (open: Array("<!--".utf8), close: Array("-->".utf8)), quotes: [0x22, 0x27], types: false, dashed: true, markup: true)
    private static let diff = Syntax(isDiff: true)

    static func named(_ name: String?) -> Syntax? {
        guard let name = name?.lowercased().split(whereSeparator: { $0 == " " || $0 == "," || $0 == "{" }).first else { return nil }
        switch name {
        case "swift": return swift
        case "rust", "rs": return rust
        case "js", "jsx", "ts", "tsx", "mjs", "cjs", "javascript", "typescript": return script
        case "go", "golang": return go
        case "c", "h", "cc", "cpp", "cxx", "hpp", "c++", "objc", "m", "mm", "java", "kotlin", "kt", "kts", "cs", "csharp", "scala", "dart",
            "php", "zig", "proto":
            return c
        case "py", "python": return python
        case "rb", "ruby": return ruby
        case "sh", "bash", "zsh", "shell", "fish", "console", "dockerfile", "makefile": return shell
        case "yaml", "yml": return yaml
        case "toml", "ini", "cfg", "conf", "properties", "env": return toml
        case "json", "jsonl", "json5", "jsonc": return json
        case "sql": return sql
        case "css", "scss", "less": return css
        case "html", "htm", "xml", "svg", "plist", "vue", "svelte": return markup
        case "diff", "patch": return diff
        default: return nil
        }
    }
}
