package ai.river.pilot.kit

import java.util.UUID
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** All choices belong to one computer. In particular, attachment paths are not portable. */
@Serializable
data class NewThreadOptions(
    val host: String,
    val warp: String? = null,
    val cwd: String? = null,
    val createWorktree: Boolean = false,
    val branch: String = "",
    val model: String? = null,
    val effort: String? = null,
    val contextWindow: Long? = null,
) {
    val settings: ModelSettings?
        get() = model?.let { ModelSettings(it, effort.orEmpty(), contextWindow) }

    fun withModel(settings: ModelSettings?) =
        copy(
            model = settings?.model,
            effort = settings?.effort,
            contextWindow = settings?.contextWindow,
        )

    // Keep the original Android id scheme. Every edit (including changing an option) rotates
    // the draft id; a retry, even after process death, reads the very same id and choices.
    fun request(draftId: String, prompt: String, attachments: List<Attachment>): NewThreadRequest {
        fun name(part: String) =
            UUID.nameUUIDFromBytes(
                    listOf(draftId, host, warp.orEmpty(), part).joinToString("\n").toByteArray()
                )
                .toString()
        return NewThreadRequest(this, name("thread"), name("request"), prompt.trim(), attachments)
    }
}

/** First line of the new-message draft, stored atomically with the draft id and text. */
@Serializable
data class NewThreadMetadata(
    val options: NewThreadOptions,
    val attempted: Boolean,
    val attachments: List<Attachment>,
)

@Serializable
data class NewThreadRequest(
    val options: NewThreadOptions,
    val id: String,
    val request: String,
    val prompt: String,
    val attachments: List<Attachment> = emptyList(),
) {
    val host
        get() = options.host

    val hasOptions
        get() =
            with(options) {
                !cwd.isNullOrBlank() ||
                    createWorktree ||
                    !model.isNullOrBlank() ||
                    !effort.isNullOrBlank() ||
                    contextWindow != null ||
                    attachments.isNotEmpty()
            }

    val call
        get() = if (hasOptions) "create_thread_with_options" else "create_thread"

    fun args() = buildJsonObject {
        put("id", id)
        put("request", request)
        put("prompt", prompt)
        with(options) {
            warp?.takeIf { it.isNotBlank() }?.let { put("warp", it) }
            cwd?.takeIf { it.isNotBlank() }?.let { put("cwd", it) }
            if (createWorktree) {
                put("createWorktree", true)
                if (branch.isNotBlank()) put("branch", branch.trim())
            }
            model?.takeIf { it.isNotBlank() }?.let { put("model", it) }
            effort?.takeIf { it.isNotBlank() }?.let { put("effort", it) }
            contextWindow?.let { put("contextWindow", it) }
        }
        if (attachments.isNotEmpty()) put("attachments", attachments.toJson())
    }

    companion object {
        const val ATTACHMENT_LIMIT = 4
    }
}

@Serializable
data class RemoteFolder(val path: String, val entries: List<Entry> = emptyList()) {
    @Serializable
    data class Entry(val name: String, val path: String, val isGitRepo: Boolean = false)

    val parent: String?
        get() {
            val separator = if ('/' in path) '/' else '\\'
            val trimmed = path.trimEnd(separator)
            val cut = trimmed.lastIndexOf(separator)
            if (cut < 0) return null
            val head = trimmed.take(cut)
            return if (head.isEmpty() || separator == '\\' && head.endsWith(':')) head + separator
            else head
        }
}
