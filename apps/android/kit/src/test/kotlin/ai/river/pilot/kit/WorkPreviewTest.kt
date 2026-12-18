package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray

class WorkPreviewTest {
    @Test
    fun legacyEncodedEditsKeepContextAndPathsWithoutRenderingJson() {
        val arguments = buildJsonObject {
            put("path", "fallback")
            putJsonArray("edits") {
                add(
                    buildJsonObject {
                        put("path", "src/main.kt")
                        put("old_string", "first\n  old\nlast")
                        put("new_string", "first\n  new\nlast")
                    }
                )
                add(
                    buildJsonObject {
                        put("old_string", "gone")
                        put("new_string", "")
                    }
                )
            }
        }
        val edits = ToolCall("edit_file", JsonPrimitive(arguments.toString())).workPreviews()
        assertEquals(listOf("src/main.kt", "fallback"), edits.map { it.label })
        assertEquals(listOf("first", "  old", "  new", "last"), edits.first().lines.map { it.text })
        assertEquals(
            listOf(
                WorkPreview.Change.Context,
                WorkPreview.Change.Removed,
                WorkPreview.Change.Added,
                WorkPreview.Change.Context,
            ),
            edits.first().lines.map { it.change },
        )
        assertEquals(WorkPreview.Change.Removed, edits.last().lines.single().change)
    }

    @Test
    fun largeArgumentsAreClippedAndDoNotExposeOutput() {
        val write =
            ToolCall(
                "write_file",
                buildJsonObject {
                    put("path", "example")
                    put("content", "line\n".repeat(100000))
                },
                output = "separate",
            )
        val preview = write.workPreviews().single()
        assertTrue(preview.clipped)
        assertEquals(24, preview.lines.size)
        assertTrue(preview.lines.all { it.text == "line" })
        val array =
            ToolCall(
                    "tool",
                    buildJsonObject {
                        putJsonArray("args") { add(JsonPrimitive("x".repeat(3000))) }
                    },
                )
                .workPreviews()
                .single()
        assertTrue(array.clipped)
        assertEquals(2048, array.lines.single().text.length)
        val legacy =
            ToolCall(
                    "edit_file",
                    buildJsonObject {
                        put("old_string", "x")
                        put("new_string", "y".repeat(1000000))
                    },
                )
                .workPreviews()
                .single()
        assertTrue(legacy.clipped)
        assertEquals(2048, legacy.lines.last().text.length)
        assertTrue(
            ToolCall("edit_file", buildJsonObject { put("path", "unknown") })
                .workPreviews()
                .isEmpty()
        )
    }
}
