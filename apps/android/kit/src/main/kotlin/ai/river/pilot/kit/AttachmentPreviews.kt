package ai.river.pilot.kit

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.Base64
import java.util.Locale
import kotlinx.serialization.Serializable

private const val PREVIEW_HEAD_BYTES = 8192
private const val MAX_LINES = 20
private const val MAX_LINE_CHARS = 120

enum class AttachmentFileCategory {
    Pdf,
    Markdown,
    Code,
    Data,
    Spreadsheet,
    Archive,
    Media,
    Other,
}

data class TabularPreview(val headers: List<String>, val rows: List<List<String>>)

sealed interface AttachmentFilePreview {
    data class Image(
        val mediaType: String,
        val bytes: ByteArray,
        val size: Long? = null,
        val etag: String? = null,
    ) : AttachmentFilePreview

    data class Text(val text: String, val size: Long? = null, val etag: String? = null) :
        AttachmentFilePreview

    data class Binary(val size: Long, val etag: String? = null) : AttachmentFilePreview

    data class Unchanged(val etag: String? = null) : AttachmentFilePreview
}

@Serializable
data class MediaSliceReply(
    val path: String,
    val mediaType: String,
    val totalBytes: Long,
    val offset: Long,
    val bytesBase64: String,
    val eof: Boolean,
)

@Serializable
internal data class AttachmentPreviewReply(
    val kind: String? = null,
    val path: String? = null,
    val url: String? = null,
    val text: String? = null,
    val size: Long? = null,
    val etag: String? = null,
    val unchanged: Boolean? = null,
) {
    private fun decodeDataUrl(rawUrl: String): Pair<String, ByteArray>? {
        val header = rawUrl.substringBefore(',', "")
        if (!header.startsWith("data:") || !header.endsWith(";base64")) return null
        val mime = header.removePrefix("data:").removeSuffix(";base64")
        val bytes =
            runCatching { Base64.getDecoder().decode(rawUrl.substring(header.length + 1)) }
                .getOrNull() ?: return null
        return mime to bytes
    }

    fun toPreview(): AttachmentFilePreview? {
        if (unchanged == true) return AttachmentFilePreview.Unchanged(etag)
        return when (kind) {
            "image" -> {
                val (mime, bytes) = url?.let(::decodeDataUrl) ?: return null
                AttachmentFilePreview.Image(mime, bytes, size, etag)
            }
            "text" -> text?.let { AttachmentFilePreview.Text(it, size, etag) }
            "binary" -> size?.let { AttachmentFilePreview.Binary(it, etag) }
            else -> null
        }
    }
}

private val CODE_EXTENSIONS =
    setOf(
        "rs",
        "ts",
        "tsx",
        "js",
        "jsx",
        "mjs",
        "cjs",
        "py",
        "go",
        "swift",
        "kt",
        "kts",
        "java",
        "c",
        "cc",
        "cpp",
        "cxx",
        "h",
        "hh",
        "hpp",
        "cs",
        "rb",
        "php",
        "sh",
        "bash",
        "zsh",
        "fish",
        "ps1",
        "bat",
        "html",
        "htm",
        "svg",
        "css",
        "scss",
        "less",
        "vue",
        "svelte",
        "dart",
        "lua",
        "zig",
        "scala",
        "ex",
        "exs",
        "erl",
        "clj",
        "hs",
        "nim",
        "r",
        "m",
        "mm",
    )

private val CODE_FILENAMES = setOf("dockerfile", "makefile", "justfile", "cmakelists.txt")

private val DATA_EXTENSIONS =
    setOf(
        "json",
        "jsonl",
        "ndjson",
        "yaml",
        "yml",
        "toml",
        "xml",
        "plist",
        "ini",
        "cfg",
        "conf",
        "env",
        "properties",
        "gradle",
        "sql",
        "proto",
        "graphql",
        "gql",
        "tf",
        "tfvars",
        "lock",
    )

private val SPREADSHEET_EXTENSIONS = setOf("csv", "tsv", "xlsx", "xls", "ods", "parquet")

private val ARCHIVE_EXTENSIONS =
    setOf("zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "dmg", "iso", "whl", "jar")

private val MEDIA_EXTENSIONS =
    setOf("mp3", "wav", "ogg", "flac", "m4a", "aac", "mp4", "mov", "webm", "mkv", "avi")

private fun extensionOf(name: String): String {
    val base = name.trim().substringAfterLast('/').substringAfterLast('\\')
    val dot = base.lastIndexOf('.')
    return if (dot <= 0 || dot == base.lastIndex) ""
    else base.substring(dot + 1).lowercase(Locale.ROOT)
}

private val MIME_KINDS =
    mapOf(
        "application/pdf" to "PDF",
        "application/json" to "JSON",
        "application/zip" to "ZIP",
        "application/gzip" to "GZ",
        "text/markdown" to "MD",
        "text/csv" to "CSV",
        "text/tab-separated-values" to "TSV",
        "text/plain" to "TXT",
        "image/png" to "PNG",
        "image/jpeg" to "JPEG",
        "image/gif" to "GIF",
        "image/webp" to "WEBP",
        "image/svg+xml" to "SVG",
        "application/svg+xml" to "SVG",
        "video/mp4" to "MP4",
        "video/x-m4v" to "MP4",
        "video/quicktime" to "MOV",
        "video/webm" to "WEBM",
    )

val Attachment.fileKind: String
    get() {
        val ext = extensionOf(name)
        if (ext.isNotEmpty() && ext.length <= 8 && ext.all { it.isLetterOrDigit() }) {
            return ext.uppercase(Locale.ROOT)
        }
        val cleanMime = mediaType.substringBefore(';').trim().lowercase(Locale.ROOT)
        return MIME_KINDS[cleanMime] ?: "FILE"
    }

val Attachment.visualCategory: AttachmentFileCategory
    get() = classifyAttachmentFile(name, mediaType)

val Attachment.tabularDelimiter: Char
    get() {
        val ext = extensionOf(name)
        val mime = mediaType.lowercase(Locale.ROOT)
        return if (ext == "tsv" || mime.contains("tab-separated-values")) '\t' else ','
    }

fun classifyAttachmentFile(name: String, mediaType: String): AttachmentFileCategory {
    val lowerName =
        name.trim().substringAfterLast('/').substringAfterLast('\\').lowercase(Locale.ROOT)
    val ext = extensionOf(name)
    val mime = mediaType.lowercase(Locale.ROOT)
    if (ext == "pdf" || mime == "application/pdf") return AttachmentFileCategory.Pdf
    if (ext == "md" || ext == "mdx" || ext == "markdown" || mime == "text/markdown") {
        return AttachmentFileCategory.Markdown
    }
    if (
        ext in SPREADSHEET_EXTENSIONS || mime == "text/csv" || mime == "text/tab-separated-values"
    ) {
        return AttachmentFileCategory.Spreadsheet
    }
    if (
        ext in ARCHIVE_EXTENSIONS ||
            mime.contains("zip") ||
            mime.contains("tar") ||
            mime.contains("compressed")
    ) {
        return AttachmentFileCategory.Archive
    }
    if (ext in MEDIA_EXTENSIONS || mime.startsWith("audio/") || mime.startsWith("video/")) {
        return AttachmentFileCategory.Media
    }
    if (
        ext in DATA_EXTENSIONS ||
            mime.contains("json") ||
            mime.contains("yaml") ||
            mime.contains("xml")
    ) {
        return AttachmentFileCategory.Data
    }
    if (ext in CODE_EXTENSIONS || lowerName in CODE_FILENAMES) {
        return AttachmentFileCategory.Code
    }
    return AttachmentFileCategory.Other
}

fun parseTabularPreview(
    text: String,
    delimiter: Char = ',',
    maxRows: Int = 5,
    maxCols: Int = 4,
): TabularPreview? {
    val lines =
        text
            .lineSequence()
            .map { it.trimEnd('\r') }
            .filter { it.trim().isNotEmpty() }
            .take(maxRows + 1)
            .toList()
    if (lines.isEmpty()) return null
    val parsed = lines.map { parseDelimitedLine(it, delimiter, maxCols) }
    val colCount = parsed.maxOf { it.size }.coerceAtMost(maxCols)
    if (colCount == 0) return null
    fun pad(row: List<String>): List<String> = List(colCount) { idx -> row.getOrElse(idx) { "" } }
    return TabularPreview(headers = pad(parsed.first()), rows = parsed.drop(1).map(::pad))
}

private fun parseDelimitedLine(line: String, delimiter: Char, maxCols: Int): List<String> {
    val cells = ArrayList<String>(maxCols)
    val current = StringBuilder()
    var inQuotes = false
    var i = 0
    while (i < line.length) {
        val ch = line[i]
        if (inQuotes) {
            if (ch == '"') {
                if (i + 1 < line.length && line[i + 1] == '"') {
                    current.append('"')
                    i += 2
                    continue
                }
                inQuotes = false
                i += 1
                continue
            }
            current.append(ch)
            i += 1
            continue
        }
        if (ch == '"' && current.isEmpty()) {
            inQuotes = true
            i += 1
            continue
        }
        if (ch == delimiter) {
            cells.add(current.toString().trim())
            current.setLength(0)
            if (cells.size >= maxCols) return cells
            i += 1
            continue
        }
        current.append(ch)
        i += 1
    }
    if (cells.size < maxCols) {
        cells.add(current.toString().trim())
    }
    return cells
}

fun formatAttachmentSize(bytes: Long): String {
    if (bytes <= 0L) return "0 B"
    if (bytes < 1024L) return "$bytes B"
    val units = arrayOf("KB", "MB", "GB")
    var value = bytes / 1024.0
    var unitIdx = 0
    while (value >= 1024.0 && unitIdx < units.lastIndex) {
        value /= 1024.0
        unitIdx += 1
    }
    return if (value >= 10.0) {
        "${Math.round(value)} ${units[unitIdx]}"
    } else {
        String.format(Locale.US, "%.1f %s", value, units[unitIdx])
    }
}

fun formatVideoDuration(durationMs: Long): String {
    val totalSecs = Math.round(durationMs / 1000.0).coerceAtLeast(0L)
    val hours = totalSecs / 3600L
    val mins = (totalSecs % 3600L) / 60L
    val secs = totalSecs % 60L
    return if (hours > 0L) {
        String.format(Locale.US, "%d:%02d:%02d", hours, mins, secs)
    } else {
        String.format(Locale.US, "%d:%02d", mins, secs)
    }
}

/**
 * Extracts a bounded local preview from newly picked file bytes without waiting for the host:
 * text/code/CSV files yield their opening lines, binaries record their byte count, and PDFs return
 * `null` so the host can supply a rendered first-page thumbnail when supported.
 */
fun extractLocalAttachmentPreview(
    bytes: ByteArray,
    totalSize: Long = bytes.size.toLong(),
): AttachmentFilePreview? {
    val headLen = minOf(bytes.size, PREVIEW_HEAD_BYTES)
    if (
        headLen >= 5 &&
            bytes[0] == 0x25.toByte() &&
            bytes[1] == 0x50.toByte() &&
            bytes[2] == 0x44.toByte() &&
            bytes[3] == 0x46.toByte() &&
            bytes[4] == 0x2D.toByte()
    ) {
        return null
    }
    for (i in 0 until headLen) {
        if (bytes[i] == 0.toByte()) return AttachmentFilePreview.Binary(totalSize)
    }
    val truncatedAtLimit = headLen == PREVIEW_HEAD_BYTES
    val start =
        if (
            headLen >= 3 &&
                bytes[0] == 0xEF.toByte() &&
                bytes[1] == 0xBB.toByte() &&
                bytes[2] == 0xBF.toByte()
        ) {
            3
        } else {
            0
        }
    val validEnd = if (truncatedAtLimit) trimIncompleteUtf8End(bytes, start, headLen) else headLen
    val decoded =
        try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes, start, validEnd - start))
                .toString()
        } catch (_: CharacterCodingException) {
            return AttachmentFilePreview.Binary(totalSize)
        }
    val snippet = normalizeSnippet(decoded) ?: return AttachmentFilePreview.Binary(totalSize)
    return AttachmentFilePreview.Text(snippet, totalSize)
}

private fun trimIncompleteUtf8End(bytes: ByteArray, start: Int, end: Int): Int {
    if (end <= start) return start
    var i = end - 1
    val min = maxOf(start, end - 4)
    while (i >= min && (bytes[i].toInt() and 0xC0) == 0x80) {
        i -= 1
    }
    if (i < min) return end
    val lead = bytes[i].toInt() and 0xFF
    if (lead < 0x80) return end
    val needed =
        when {
            (lead and 0xE0) == 0xC0 -> 2
            (lead and 0xF0) == 0xE0 -> 3
            (lead and 0xF8) == 0xF0 -> 4
            else -> 1
        }
    return if (end - i < needed) i else end
}

private fun normalizeSnippet(raw: String): String? {
    var total = 0
    var controls = 0
    var idx = 0
    while (idx < raw.length) {
        val cp = raw.codePointAt(idx)
        idx += Character.charCount(cp)
        total += 1
        if (
            (cp < 0x20 || cp == 0x7F) &&
                cp != '\n'.code &&
                cp != '\r'.code &&
                cp != '\t'.code &&
                cp != '\u000C'.code
        ) {
            controls += 1
        }
    }
    if (total > 0 && controls * 50 > total) return null
    val out = ArrayList<String>(MAX_LINES)
    var started = false
    var prevBlank = false
    for (line in raw.replace("\r\n", "\n").replace('\r', '\n').split('\n')) {
        val blank = line.isBlank()
        if (!started && blank) continue
        started = true
        if (blank && prevBlank) continue
        prevBlank = blank
        out.add(takeCodePoints(line, MAX_LINE_CHARS))
        if (out.size == MAX_LINES) break
    }
    while (out.isNotEmpty() && out.last().isBlank()) {
        out.removeAt(out.lastIndex)
    }
    return out.joinToString("\n")
}

private fun takeCodePoints(line: String, maxChars: Int): String {
    var count = 0
    var index = 0
    while (index < line.length && count < maxChars) {
        index += Character.charCount(line.codePointAt(index))
        count += 1
    }
    return if (index >= line.length) line else line.substring(0, index)
}
