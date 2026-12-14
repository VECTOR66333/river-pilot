package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNull

class AttachmentPreviewsTest {
    @Test
    fun classifiesFileKindsAndCategories() {
        assertEquals("PDF", Attachment("/a/invoice.pdf", "invoice.pdf", "application/pdf").fileKind)
        assertEquals(
            AttachmentFileCategory.Pdf,
            classifyAttachmentFile("invoice.pdf", "application/pdf"),
        )

        assertEquals("PNG", Attachment("/a/1.png", "Image 1", "image/png").fileKind)
        assertEquals("MD", Attachment("/a/hello.md", "hello.md", "text/markdown").fileKind)
        assertEquals(
            AttachmentFileCategory.Markdown,
            classifyAttachmentFile("hello.md", "text/markdown"),
        )

        assertEquals(
            AttachmentFileCategory.Spreadsheet,
            classifyAttachmentFile("metrics.csv", "text/csv"),
        )
        assertEquals(AttachmentFileCategory.Code, classifyAttachmentFile("server.rs", "text/plain"))
        assertEquals(
            AttachmentFileCategory.Code,
            classifyAttachmentFile("Dockerfile", "text/plain"),
        )
        assertEquals(
            AttachmentFileCategory.Data,
            classifyAttachmentFile("config.json", "application/json"),
        )
        assertEquals(
            AttachmentFileCategory.Archive,
            classifyAttachmentFile("bundle.zip", "application/zip"),
        )
        assertEquals(AttachmentFileCategory.Media, classifyAttachmentFile("demo.mp4", "video/mp4"))
    }

    @Test
    fun parsesCsvAndTsvTables() {
        val csv =
            parseTabularPreview("Service,RPS,P99\n\"api,edge\",1420,11.8ms\nworker,2310,5.0ms\n")!!
        assertEquals(listOf("Service", "RPS", "P99"), csv.headers)
        assertEquals(
            listOf(listOf("api,edge", "1420", "11.8ms"), listOf("worker", "2310", "5.0ms")),
            csv.rows,
        )

        val tsv = parseTabularPreview("ColA\tColB\nalpha\tbeta\n", delimiter = '\t')!!
        assertEquals(listOf("ColA", "ColB"), tsv.headers)
        assertEquals(listOf(listOf("alpha", "beta")), tsv.rows)
    }

    @Test
    fun extractsLocalPreviewsAndHandlesUtf8BoundariesAndPdf() {
        assertNull(extractLocalAttachmentPreview("%PDF-1.4\n...".encodeToByteArray()))

        val binary =
            extractLocalAttachmentPreview(
                byteArrayOf(0x50, 0x4B, 0x03, 0x04, 0x00),
                totalSize = 24_576L,
            )
        val bin = assertIs<AttachmentFilePreview.Binary>(binary)
        assertEquals(24_576L, bin.size)
        assertEquals("24 KB", formatAttachmentSize(bin.size))

        // UTF-8 BOM + split multi-byte emoji right across the 8192-byte head boundary.
        val line = ("a".repeat(99) + "\n").encodeToByteArray() // 100 bytes per line
        val out = java.io.ByteArrayOutputStream()
        out.write(byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()))
        repeat(81) { out.write(line) } // 8103 bytes
        out.write("b".repeat(87).encodeToByteArray()) // 8190 bytes
        out.write("🚀".encodeToByteArray()) // 4 bytes: 2 inside 8192, 2 past 8192!
        val full = out.toByteArray()
        val textPreview = assertIs<AttachmentFilePreview.Text>(extractLocalAttachmentPreview(full))
        assertEquals(full.size.toLong(), textPreview.size)
        assertEquals(20, textPreview.text.lines().size)
    }
}
