import Foundation
import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

struct ThreadFindTests {
    private func message(_ id: String, _ text: String, kind: ItemKind = .assistant) -> TranscriptEntry {
        .item(Item(id: id, threadId: "t", kind: kind, text: text, state: .complete))
    }

    /// Case and accents do not matter, and a group of work, which shows none of its text, holds no match.
    @Test func findsTheMessagesThatHoldTheTextOldestFirst() {
        let entries: [TranscriptEntry] = [
            message("a", "Loss jumped at step 48,200.", kind: .user),
            .work(id: "w", itemIDs: ["x"], running: false),
            message("b", "One data shard caused it."),
            message("c", "Every other SHARD was read once. Voilà."),
        ]
        #expect(ThreadFind.matches("shard", in: entries) == ["b", "c"])
        #expect(ThreadFind.matches("  voila ", in: entries) == ["c"])
        #expect(ThreadFind.matches("nothing like it", in: entries).isEmpty)
        #expect(ThreadFind.matches("   ", in: entries).isEmpty)
    }

    /// The newest match is nearest where a conversation is read, so it comes first.
    @Test func startsAtTheNewestMatchAndStepsAroundTheEnds() {
        var find = FindState(query: "shard")
        find.take(["a", "b", "c"], for: "shard")
        #expect(find.current == "c")
        find.step(1)
        #expect(find.current == "a")
        find.step(-1)
        #expect(find.current == "c")
        find.step(-1)
        #expect(find.current == "b")
        #expect(find.target == FindTarget(entry: "b", query: "shard"))
    }

    /// A message arriving, or a letter more, does not throw the reader off the match they are on.
    @Test func newMatchesKeepTheMatchBeingRead() {
        var find = FindState(query: "sha")
        find.take(["a", "b", "c"], for: "sha")
        find.step(-1)
        find.take(["b", "c", "d"], for: "shar ")
        #expect(find.current == "b")
        #expect(find.answered == "shar")
        find.take(["d"], for: "shard")
        #expect(find.current == "d")
        find.take([], for: "shards")
        #expect(find.current == nil)
        find.step(1)
        #expect(find.current == nil)
    }

    @Test func marksEveryPlaceTheTextIsShown() {
        var text = AttributedString("One data shard caused it. Shard 0412 was read.")
        FindMark.mark("shard", in: &text, with: .yellow)
        let marked = text.runs.filter { $0.backgroundColor != nil }.map { String(text[$0.range].characters) }
        #expect(marked == ["shard", "Shard"])
        var untouched = AttributedString("Nothing to find here.")
        FindMark.mark(nil, in: &untouched, with: .yellow)
        FindMark.mark("", in: &untouched, with: .yellow)
        #expect(untouched.runs.allSatisfy { $0.backgroundColor == nil })
    }

    /// The conversation scrolls to the first block that holds the text, wherever in it the text lies.
    @Test func aBlockHoldsTheTextOfTheBlocksWithinIt() {
        let blocks = MarkdownParser.blocks("Intro.\n\n- one\n- the shard counter\n\n```python\nloader.seek()\n```\n\n| a | b |\n|---|---|\n| x | epoch |")
        #expect(blocks.first { $0.holds("shard") }?.id == blocks[1].id)
        #expect(blocks.first { $0.holds("SEEK") }?.id == blocks[2].id)
        #expect(blocks.first { $0.holds("epoch") }?.id == blocks[3].id)
        #expect(!blocks.contains { $0.holds("absent") })
    }
}
