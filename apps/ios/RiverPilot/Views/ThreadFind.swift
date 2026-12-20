import RiverPilotKit
import SwiftUI

/// Finding text in the messages a thread has loaded.
nonisolated enum ThreadFind {
    /// The entries whose own text holds `query`, the oldest first. A group of work
    /// shows none of its text in the conversation, so it holds no match.
    static func matches(_ query: String, in entries: [TranscriptEntry]) -> [String] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return entries.compactMap { entry in
            guard case .item(let item) = entry, item.text.localizedStandardContains(query) else { return nil }
            return entry.id
        }
    }
}

/// The found text within a message: its words are marked, and its first block
/// that holds them is where the conversation scrolls to.
nonisolated enum FindMark {
    /// The one block the conversation scrolls to, in the message found.
    static let anchor = "find-anchor"

    /// Marks each place `text` holds `query`, as it is shown.
    static func mark(_ query: String?, in text: inout AttributedString, with color: Color) {
        guard let query, !query.isEmpty else { return }
        var from = text.startIndex
        while from < text.endIndex,
              let range = text[from...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            text[range].backgroundColor = color
            from = range.upperBound
        }
    }
}

extension EnvironmentValues {
    /// The text being found, in the message the find bar is on; nil in every other.
    @Entry var findQuery: String?
}

extension MarkdownBlock {
    /// Whether any text of the block, or of a block within it, holds `query`.
    nonisolated func holds(_ query: String) -> Bool {
        switch self {
        case .paragraph(_, let inline), .heading(_, _, let inline): inline.localizedStandardContains(query)
        case .picture(_, let path, let label): label.localizedStandardContains(query) || path.localizedStandardContains(query)
        case .code(_, _, let text): text.localizedStandardContains(query)
        case .quote(_, let blocks): blocks.contains { $0.holds(query) }
        case .list(_, _, let items): items.contains { $0.contains { $0.holds(query) } }
        case .table(_, let header, let rows):
            header.contains { $0.localizedStandardContains(query) } || rows.contains { $0.contains { $0.localizedStandardContains(query) } }
        case .rule: false
        }
    }
}

/// What the find bar holds while it is open.
nonisolated struct FindState: Equatable {
    var query = ""
    /// The matching entries, the oldest first.
    var matches: [String] = []
    var index = 0
    /// The text `matches` answers, as searched; nil until the first answer. A count
    /// is shown, and words are marked, only for this.
    var answered: String?

    var current: String? { matches.indices.contains(index) ? matches[index] : nil }

    /// Moves to the match `by` places on, around the ends.
    mutating func step(_ by: Int) {
        guard !matches.isEmpty else { return }
        index = ((index + by) % matches.count + matches.count) % matches.count
    }

    /// Takes the matches of the query as it is now. It stays on the match it was on
    /// where that is still one, and otherwise starts from the newest, the one nearest
    /// where a conversation is read.
    mutating func take(_ found: [String], for query: String) {
        let was = current
        matches = found
        index = was.flatMap(found.firstIndex(of:)) ?? max(0, found.count - 1)
        answered = query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where the conversation should be: the match, and the text to mark in it.
    var target: FindTarget? { current.map { FindTarget(entry: $0, query: answered ?? "") } }
}

nonisolated struct FindTarget: Equatable {
    let entry: String
    let query: String
}

/// The bar under the thread's title that finds text in it.
struct FindBar: View {
    @Binding var find: FindState
    var focused: FocusState<Bool>.Binding
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.Palette.muted)
                TextField("Find in thread", text: $find.query)
                    .focused(focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    // Return goes on to the next older match and keeps the keyboard.
                    .onSubmit {
                        find.step(-1)
                        focused.wrappedValue = true
                    }
                    .accessibilityIdentifier("find-field")
                if let answered = find.answered, !answered.isEmpty, answered == find.query.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Text(find.matches.isEmpty ? "No matches" : "\(find.index + 1) of \(find.matches.count)")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityIdentifier("find-count")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Theme.Palette.inset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.trailing, 4)
            Group {
                Button("Previous match", systemImage: "chevron.up") { find.step(-1) }
                    .accessibilityIdentifier("find-previous")
                Button("Next match", systemImage: "chevron.down") { find.step(1) }
                    .accessibilityIdentifier("find-next")
            }
            .labelStyle(.iconOnly)
            .font(.body.weight(.medium))
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
            .disabled(find.matches.count < 2)
            Button("Done", action: onDone)
                .font(.body.weight(.semibold))
                .padding(.leading, 4)
                .accessibilityIdentifier("find-done")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, Theme.Metrics.reading)
        .padding(.vertical, 6)
        .background(Theme.Palette.canvas)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.Palette.border).frame(height: 0.5) }
        .onAppear { focused.wrappedValue = true }
    }
}
