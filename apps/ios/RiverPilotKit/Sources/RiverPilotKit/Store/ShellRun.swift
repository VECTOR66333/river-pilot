import Foundation

/// One shell command as its card shows it: what ran, where, how it ended,
/// how long it took, and the end of what it printed.
public struct ShellRun: Hashable, Sendable {
    /// The tool call, which `cancel_tool` names.
    public let call: String
    /// The agent's few words for the command, or its first line.
    public let title: String
    public let command: String
    public let cwd: String?
    /// Zero for a command that finished and reported no failure; nil while it runs, or when it was killed.
    public let exitCode: Int?
    /// "420ms", "3.2s", "2m 5s"; nil until it ends.
    public let duration: String?
    /// The last lines of the output.
    public let tail: String
    /// The tail leaves out earlier output.
    public let clipped: Bool
    public let running: Bool

    /// The most lines, and characters, of output the card shows.
    public static let tailLines = 24
    public static let tailCharacters = 2_400

    public var failed: Bool { !running && exitCode != 0 }

    /// "exit 0", "exit 2", or "stopped" for a command that ended with no code.
    public var status: String? {
        if running { return nil }
        return exitCode.map { "exit \($0)" } ?? "stopped"
    }

    /// The whole output, for the screen that shows all of it.
    public static func output(_ tool: ToolCall) -> String {
        guard let raw = tool.output, !raw.isEmpty else { return "" }
        guard raw.first == "{", let data = raw.data(using: .utf8),
            let value = try? JSONCoding.decoder.decode(JSONValue.self, from: data), let object = value.objectValue
        else { return raw }
        let parts = [object["stdout"]?.stringValue, object["stderr"]?.stringValue].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? object["output"]?.stringValue ?? raw : parts.joined(separator: "\n")
    }

    /// Nil for an item that is not a shell call.
    public init?(item: Item, cwd: String?) {
        guard item.kind == .tool, let tool = item.tool, tool.name == "bash" || tool.name == "shell" else { return nil }
        let arguments = ToolSummary.arguments(tool.arguments)
        call = item.id
        command = arguments["command"]?.stringValue ?? ""
        let described = (arguments["description"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let first = command.split(separator: "\n").first.map(String.init) ?? ""
        title = [described, String(first.prefix(72)), "Command"].first { !$0.isEmpty } ?? "Command"
        self.cwd = cwd.flatMap { $0.isEmpty ? nil : $0 }
        running = item.state == .running || item.state == .pending
        let output = Self.output(tool)
        exitCode = running ? nil : Self.exitCode(raw: tool.output ?? "", output: output)
        duration = running ? nil : Self.duration(from: item.at, to: item.doneAt)
        (tail, clipped) = Self.tail(output)
    }

    static func exitCode(raw: String, output: String) -> Int? {
        if raw.first == "{", let data = raw.data(using: .utf8), let value = try? JSONCoding.decoder.decode(JSONValue.self, from: data),
            let code = value["exitCode"]?.numberValue ?? value["exit_code"]?.numberValue {
            return Int(code)
        }
        // The host ends a failed command's output with its code, and says so when it killed one.
        for line in output.split(separator: "\n").suffix(4).reversed() {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("exit code:") {
                return Int(line.dropFirst("exit code:".count).trimmingCharacters(in: .whitespaces))
            }
            // Out of time, ended by a signal, or out of memory (`ops.rs`, `Isolation::oom_message`).
            if line.hasPrefix("Error: command killed") || line.hasPrefix("Error: command terminated") || line.hasPrefix("Error: killed by OOM") {
                return nil
            }
        }
        return 0
    }

    static func duration(from start: String?, to end: String?) -> String? {
        guard let start = ISODate.parse(start), let end = ISODate.parse(end) else { return nil }
        let ms = Int((end.timeIntervalSince(start) * 1000).rounded())
        if ms < 0 { return nil }
        if ms < 1_000 { return "\(ms)ms" }
        if ms < 60_000 { return String(format: "%.1fs", Double(ms) / 1000) }
        return "\(ms / 60_000)m \(ms % 60_000 / 1000)s"
    }

    static func tail(_ output: String) -> (String, Bool) {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        while lines.last?.isEmpty == true { lines.removeLast() }
        var clipped = lines.count > tailLines
        var text = lines.suffix(tailLines).joined(separator: "\n")
        if text.count > tailCharacters {
            text = String(text.suffix(tailCharacters))
            clipped = true
        }
        return (text, clipped)
    }
}
