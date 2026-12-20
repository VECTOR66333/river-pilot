import RiverPilotKit
import Testing

@Suite struct ChatPictureTests {
    @Test func picturesKeepTheirPositionLabelsAndHostPaths() {
        let blocks = MarkdownParser.blocks("""
            **Before** ![Light mode](out/light%20mode.png) and ![](<out/dark mode.jpg>)
            ![Detail](/tmp/detail.webp)

            After
            """)
        #expect(blocks == [
            .paragraph(id: 1, inline: "**Before**"),
            .picture(id: 2, path: "out/light mode.png", label: "Light mode"),
            .paragraph(id: 3, inline: "and"),
            .picture(id: 4, path: "out/dark mode.jpg", label: "dark mode.jpg"),
            .picture(id: 5, path: "/tmp/detail.webp", label: "Detail"),
            .paragraph(id: 6, inline: "After"),
        ])
    }

    @Test func windowsDriveLettersAreNotURLSchemes() {
        let blocks = MarkdownParser.blocks(#"""
            ![One](C:/Users/ada/shot.png)
            ![Two](d:%5Cplots%5Cchart.png)
            ![Three](file:///C:/My%20Files/sample.jpg)
            ![Four](E:\plots\raw.png)
            """#)
        #expect(blocks == [
            .picture(id: 1, path: "C:/Users/ada/shot.png", label: "One"),
            .picture(id: 2, path: #"d:\plots\chart.png"#, label: "Two"),
            .picture(id: 3, path: "C:/My Files/sample.jpg", label: "Three"),
            .picture(id: 4, path: #"E:\plots\raw.png"#, label: "Four"),
        ])
        #expect(!MarkdownParser.isWindowsDrivePath("C:relative.png"))
        #expect(!MarkdownParser.isWindowsDrivePath("https://example.org/shot.png"))
    }

    @Test func onlyHostImagesBecomePictureRequests() {
        let blocks = MarkdownParser.blocks("""
            ![Remote](https://example.org/photo.png) ![CDN](//example.org/path)
            ![Other](file://other/tmp/p.png) ![Embedded](data:image/png;base64,AQID)
            ![Encoded](https%3A%2F%2Fexample.org/p.png) [Link](out/chart.png) `![Code](out/code.png)`

            ```md
            ![Example](out/example.png)
            ```
            """)
        guard blocks.count == 2, case .paragraph(_, let text) = blocks.first, case .code = blocks.last else {
            Issue.record("Unexpected picture request: \(blocks)")
            return
        }
        #expect(text.contains("Remote"))
        #expect(text.contains("[Link](out/chart.png)"))
    }

    @Test func linkedScreenshotsKeepTheirLinkAndUseTheHostFilePath() {
        let blocks = MarkdownParser.blocks("[![Open](file:///tmp/my%20plot.png#detail)](out/report.md)")
        #expect(blocks == [
            .paragraph(id: 1, inline: "[Open](out/report.md)"),
            .picture(id: 2, path: "/tmp/my plot.png", label: "Open"),
        ])
    }

    @Test func formattedPicturesStayInReadingOrderAndKeepTaskMarkers() {
        let blocks = MarkdownParser.blocks("**Before ![A](a.png) between ![B](b.png) after**")
        guard blocks.count == 5, case .paragraph(_, let before) = blocks[0],
            case .picture(_, "a.png", "A") = blocks[1], case .paragraph(_, let between) = blocks[2],
            case .picture(_, "b.png", "B") = blocks[3], case .paragraph(_, let after) = blocks[4]
        else { Issue.record("Unexpected picture order: \(blocks)"); return }
        #expect(before.contains("Before"))
        #expect(between.contains("between"))
        #expect(after.contains("after"))
        let task = MarkdownParser.blocks("- [x] ![Result](result.png)")
        guard case .list(_, _, let items) = task.first, case .paragraph(_, let marker) = items.first?.first else {
            Issue.record("Missing task marker"); return
        }
        #expect(MarkdownParser.task(marker)?.done == true)
        #expect(items[0].last?.showsPicture(at: "result.png") == true)
    }

    @Test func recognizesTheSameAttachmentInNestedMarkdown() {
        let blocks = MarkdownParser.blocks("> - ![Result][chart]\n\n[chart]: ~/plots/a.png")
        #expect(blocks.contains { $0.showsPicture(at: "~/plots/a.png") })
        #expect(!blocks.contains { $0.showsPicture(at: "~/other/a.png") })
    }

    @Test func anAttachmentOnlyReplyIsNotFoldedIntoWork() {
        var reply = Item(id: "a", threadId: "t", kind: .assistant, text: " ", state: .complete)
        #expect(!reply.isUpdate)
        reply.attachments = [Attachment(path: "out/chart.png", name: "Plot", mediaType: "image/png")]
        #expect(TranscriptEntry.blocks([reply]) == [.item(reply)])
        reply.display = "background"
        #expect(!reply.isUpdate)
    }
}
