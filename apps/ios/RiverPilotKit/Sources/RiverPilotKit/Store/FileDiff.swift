import Foundation

/// What a file-edit tool call changed in one file, line by line: the lines it
/// took out, the lines it put in, and the lines around them. An `edit_file`
/// call carries the text before and after, so the lines are numbered within
/// that text, not within the file.
public struct FileDiff: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable {
        case context, added, removed
        /// Lines left out between two changes.
        case gap
    }

    public struct Line: Hashable, Sendable {
        public let kind: Kind
        public let text: String

        public init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    public let id: String
    public let path: String
    public let added: Int
    public let removed: Int
    public let lines: [Line]
    /// Lines the diff holds no more of: a file longer than `limit` lines.
    public let dropped: Int

    /// The most lines one diff keeps.
    public static let limit = 4_000
    /// Lines kept around a change.
    public static let context = 3

    /// The file's name, without its folders.
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// "+12 −3"
    public var counts: String { "+\(added) −\(removed)" }

    /// The diffs of an `edit_file` or `write_file` call, one for each edit; none for any other tool.
    public static func diffs(id: String, _ tool: ToolCall) -> [FileDiff] {
        let arguments = ToolSummary.arguments(tool.arguments)
        func str(_ value: JSONValue?) -> String { value?.stringValue ?? "" }
        let path = str(arguments["path"])
        switch tool.name {
        case "write_file":
            return [between(id: id, path: path, old: "", new: str(arguments["content"]))]
        case "edit_file":
            if let edits = arguments["edits"]?.arrayValue, !edits.isEmpty {
                return edits.enumerated().map { index, edit in
                    let own = str(edit["path"])
                    return between(
                        id: "\(id)#\(index)", path: own.isEmpty ? path : own, old: str(edit["old_string"]), new: str(edit["new_string"]))
                }
            }
            if arguments["old_string"] != nil || arguments["new_string"] != nil {
                return [between(id: id, path: path, old: str(arguments["old_string"]), new: str(arguments["new_string"]))]
            }
            return unified(id: id, path: path, text: tool.output ?? "").map { [$0] } ?? []
        default:
            return []
        }
    }

    /// The lines that turn `old` into `new`, with `context` lines around each change.
    public static func between(id: String, path: String, old: String, new: String, context: Int = FileDiff.context) -> FileDiff {
        let a = split(old), b = split(new)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let midA = Array(a[head..<(a.count - tail)]), midB = Array(b[head..<(b.count - tail)])

        var all: [Line] = a[..<head].map { Line(kind: .context, text: String($0)) }
        all.append(contentsOf: middle(midA, midB))
        all.append(contentsOf: a[(a.count - tail)...].map { Line(kind: .context, text: String($0)) })
        let added = all.lazy.filter { $0.kind == .added }.count
        let removed = all.lazy.filter { $0.kind == .removed }.count
        return FileDiff(id: id, path: path, added: added, removed: removed, folding: all, context: context)
    }

    /// A unified diff as a tool printed it; nil when `text` holds no hunk.
    public static func unified(id: String, path: String, text: String) -> FileDiff? {
        guard text.contains("@@") else { return nil }
        var lines: [Line] = []
        var added = 0, removed = 0
        var inHunk = false
        for raw in split(text) {
            if raw.hasPrefix("@@") {
                if inHunk { lines.append(Line(kind: .gap, text: "")) }
                inHunk = true
            } else if !inHunk || raw.hasPrefix("+++") || raw.hasPrefix("---") || raw.hasPrefix("\\") {
                continue
            } else if raw.hasPrefix("+") {
                added += 1
                lines.append(Line(kind: .added, text: String(raw.dropFirst())))
            } else if raw.hasPrefix("-") {
                removed += 1
                lines.append(Line(kind: .removed, text: String(raw.dropFirst())))
            } else {
                lines.append(Line(kind: .context, text: String(raw.dropFirst())))
            }
        }
        guard added + removed > 0 else { return nil }
        return FileDiff(id: id, path: path, added: added, removed: removed, lines: Array(lines.prefix(limit)), dropped: max(0, lines.count - limit))
    }

    private init(id: String, path: String, added: Int, removed: Int, lines: [Line], dropped: Int) {
        self.id = id
        self.path = path
        self.added = added
        self.removed = removed
        self.lines = lines
        self.dropped = dropped
    }

    /// Keeps `context` lines around each change and folds the rest to a gap.
    private init(id: String, path: String, added: Int, removed: Int, folding all: [Line], context: Int) {
        var keep = [Bool](repeating: false, count: all.count)
        for (index, line) in all.enumerated() where line.kind != .context {
            for near in max(0, index - context)...min(all.count - 1, index + context) { keep[near] = true }
        }
        var lines: [Line] = []
        var gap = false
        for (index, line) in all.enumerated() {
            if keep[index] {
                lines.append(line)
                gap = false
            } else if !gap, !lines.isEmpty {
                lines.append(Line(kind: .gap, text: ""))
                gap = true
            }
        }
        if lines.last?.kind == .gap { lines.removeLast() }
        self.init(id: id, path: path, added: added, removed: removed, lines: Array(lines.prefix(Self.limit)), dropped: max(0, lines.count - Self.limit))
    }

    private static func split(_ text: String) -> [Substring] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// The changed middle, by longest common subsequence; texts too long for
    /// its table are shown as all taken out, then all put in.
    private static func middle(_ a: [Substring], _ b: [Substring]) -> [Line] {
        guard !a.isEmpty, !b.isEmpty, a.count * b.count <= 1_000_000 else {
            return a.map { Line(kind: .removed, text: String($0)) } + b.map { Line(kind: .added, text: String($0)) }
        }
        let n = a.count, m = b.count, width = m + 1
        var table = [Int32](repeating: 0, count: (n + 1) * width)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i * width + j] =
                    a[i] == b[j] ? table[(i + 1) * width + j + 1] + 1 : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var lines: [Line] = []
        var i = 0, j = 0
        while i < n, j < m {
            if a[i] == b[j] {
                lines.append(Line(kind: .context, text: String(a[i])))
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                lines.append(Line(kind: .removed, text: String(a[i])))
                i += 1
            } else {
                lines.append(Line(kind: .added, text: String(b[j])))
                j += 1
            }
        }
        lines.append(contentsOf: a[i...].map { Line(kind: .removed, text: String($0)) })
        lines.append(contentsOf: b[j...].map { Line(kind: .added, text: String($0)) })
        return lines
    }
}
