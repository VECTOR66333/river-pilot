package ai.river.pilot.kit

data class SearchDocument(
    val hostId: String,
    val card: DocCard,
    val ownerId: String = hostId,
    val snippet: String? = null,
)

internal fun Map<String, HostDocsState>.searchDocuments(
    segment: DocSegment,
    owners: Map<ThreadKey, String>,
): List<SearchDocument> =
    listedDocs(keys.toList(), segment, filterValues { it.loaded }.keys).map { doc ->
        val card = doc.card
        val title =
            card.threadId?.let { owners[ThreadKey(doc.owner, it)] }?.ifBlank { null } ?: card.thread
        SearchDocument(doc.ref.host, card.copy(thread = title), doc.owner)
    }

internal class IndexedDocument(
    private val doc: SearchDocument,
    private val normalize: (String) -> String,
) {
    private val title = normalize(doc.card.title)
    private val owner = normalize(doc.card.thread.orEmpty())
    private val summary = doc.card.summary.orEmpty()
    private val normalized = normalize(summary)

    fun match(needle: String): SearchDocument? {
        val hit = normalized.indexOf(needle)
        if (hit < 0) return doc.takeIf { needle in title || needle in owner }
        // Start close to the hit even if it falls beyond the first two lines of a long summary.
        var start = (hit - 12).coerceAtLeast(0)
        if (start > 0 && normalized.length != summary.length) {
            // Removing accents and expanding ligatures can move the hit in the original text.
            var low = 0
            var high = summary.length
            while (low < high) {
                val mid = (low + high) / 2
                if (normalize(summary.take(mid)).length < start) low = mid + 1 else high = mid
            }
            start = low
        }
        if (start > 0 && summary.getOrNull(start)?.isLowSurrogate() == true) start--
        var end = minOf(summary.length, start + 180)
        if (summary.getOrNull(end)?.isLowSurrogate() == true) end--
        val text = summary.substring(start, end).replace('\n', ' ').trim()
        return doc.copy(snippet = if (start == 0) text else "…$text")
    }
}
