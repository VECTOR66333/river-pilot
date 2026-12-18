package ai.river.pilot.kit

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** A preview of the arguments, not a claim that an edit succeeded or a count of changed lines. */
data class WorkPreview(val label: String, val lines: List<Line>, val clipped: Boolean) {
    data class Line(val text: String, val change: Change = Change.Context)

    enum class Change {
        Context,
        Removed,
        Added,
    }
}

private const val PREVIEW_CHARS = 2048
private const val PREVIEW_LINES = 24
private const val PREVIEW_FIELDS = 4

/** Bound work even for a write_file with megabytes of content or thousands of edits. */
fun ToolCall.workPreviews(): List<WorkPreview> {
    val args = namedArguments()
    fun Map<String, JsonElement>.string(key: String) =
        (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
    val path = args.string("path").orEmpty()
    val edits = args["edits"] as? JsonArray
    if (name == "edit_file") {
        val changes =
            if (edits.isNullOrEmpty()) sequenceOf(args)
            else edits.asSequence().take(PREVIEW_FIELDS).filterIsInstance<JsonObject>()
        return changes
            .mapNotNull { edit ->
                val old = edit.string("old_string") ?: return@mapNotNull null
                val new = edit.string("new_string") ?: return@mapNotNull null
                editPreview(
                    edit.string("path") ?: path,
                    old,
                    new,
                    (edits?.size ?: 0) > PREVIEW_FIELDS,
                )
            }
            .toList()
    }
    if (name == "write_file") {
        val content = args.string("content") ?: return emptyList()
        return listOf(codePreview(path, content))
    }
    return args
        .asSequence()
        .take(PREVIEW_FIELDS)
        .mapNotNull { (key, value) ->
            val text =
                when (value) {
                    is JsonPrimitive -> value.content
                    is JsonArray ->
                        value.asSequence().take(32).filterIsInstance<JsonPrimitive>().joinToString(
                            " "
                        ) {
                            // Keep one overflow character so codePreview can mark truncation.
                            it.content.take(PREVIEW_CHARS + 1)
                        }
                    else -> return@mapNotNull null
                }
            codePreview(
                key,
                text,
                args.size > PREVIEW_FIELDS || (value is JsonArray && value.size > 32),
            )
        }
        .toList()
}

private fun String.previewLines(): List<String> =
    if (isEmpty()) emptyList()
    else take(PREVIEW_CHARS).lineSequence().take(PREVIEW_LINES + 1).toList()

private fun codePreview(label: String, content: String, more: Boolean = false): WorkPreview {
    val lines = content.previewLines()
    return WorkPreview(
        label,
        lines.take(PREVIEW_LINES).map { WorkPreview.Line(it) },
        more || content.length > PREVIEW_CHARS || lines.size > PREVIEW_LINES,
    )
}

private fun editPreview(path: String, old: String, new: String, more: Boolean): WorkPreview {
    val before = old.previewLines()
    val after = new.previewLines()
    val cut =
        old.length > PREVIEW_CHARS ||
            new.length > PREVIEW_CHARS ||
            before.size > PREVIEW_LINES ||
            after.size > PREVIEW_LINES
    var head = 0
    val overlap = minOf(before.size, after.size)
    while (head < overlap && before[head] == after[head]) head++
    var tail = 0
    while (
        !cut &&
            tail < overlap - head &&
            before[before.lastIndex - tail] == after[after.lastIndex - tail]
    ) tail++
    val lines = buildList {
        for (i in maxOf(0, head - 2) until head) add(WorkPreview.Line(before[i]))
        for (i in head until before.size - tail) add(
            WorkPreview.Line(before[i], WorkPreview.Change.Removed)
        )
        for (i in head until after.size - tail) add(
            WorkPreview.Line(after[i], WorkPreview.Change.Added)
        )
        for (i in after.size - tail until minOf(after.size, after.size - tail + 2)) add(
            WorkPreview.Line(after[i])
        )
    }
    return WorkPreview(path, lines, cut || more)
}
