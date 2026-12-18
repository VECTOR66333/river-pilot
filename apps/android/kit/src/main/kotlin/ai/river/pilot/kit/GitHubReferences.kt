package ai.river.pilot.kit

/**
 * Links GitHub pull request references in reply prose: the rules of the desktop's
 * `src/prLinks.ts`, over the Markdown `source` of one message.
 *
 * `owner/repo#N` links to that repository, and `name #N` to the one known repository called
 * `name`: the workspace's, or one the message links to or names as `owner/repo#N`. A bare `#N`
 * links to the workspace repository only when its paragraph names no other repository, because
 * then the number could belong to either; an unlinked number is better than a link to the wrong
 * pull request.
 */
class GitHubReferences private constructor(
    private val workspace: Repository?,
    urlRepos: List<Repository>,
    refRepos: List<Repository>,
    qualifiedRepos: List<Repository>,
) {
    constructor(
        source: String,
        workspace: Repository?,
    ) : this(workspace, scan(source))

    internal constructor(
        workspace: Repository?,
        scan: RepoScan,
    ) : this(workspace, scan.urlRepos, scan.refRepos, scan.qualifiedRepos)

    data class Repository(
        val url: String,
        /** `owner/repo`, lower case. */
        val path: String,
        /** `repo`, lower case. */
        val name: String,
    )

    internal data class RepoScan(
        val urlRepos: List<Repository>,
        val refRepos: List<Repository>,
        val qualifiedRepos: List<Repository>,
    ) {
        val isEmpty: Boolean
            get() = urlRepos.isEmpty() && refRepos.isEmpty() && qualifiedRepos.isEmpty()

        fun merge(other: RepoScan): RepoScan {
            if (other.isEmpty) return this
            if (isEmpty) return other
            val mergedUrls = mergeDistinctByPath(urlRepos, other.urlRepos)
            val mergedRefs = mergeDistinctByPath(refRepos, other.refRepos)
            val mergedQualified = mergeDistinctByPath(qualifiedRepos, other.qualifiedRepos)
            if (mergedUrls === urlRepos && mergedRefs === refRepos && mergedQualified === qualifiedRepos) {
                return this
            }
            return RepoScan(mergedUrls, mergedRefs, mergedQualified)
        }

        companion object {
            val EMPTY = RepoScan(emptyList(), emptyList(), emptyList())

            private fun mergeDistinctByPath(
                first: List<Repository>,
                second: List<Repository>,
            ): List<Repository> {
                if (second.isEmpty()) return first
                if (first.isEmpty()) return second
                var result: MutableList<Repository>? = null
                for (repo in second) {
                    if (first.none { it.path == repo.path } && (result == null || result.none { it.path == repo.path })) {
                        val out = result ?: ArrayList<Repository>(first.size + second.size).apply { addAll(first) }.also { result = it }
                        out += repo
                    }
                }
                return result ?: first
            }
        }
    }

    private class OtherName(
        val name: String,
    ) {
        @Volatile
        private var compiled: Regex? = null

        fun matches(paragraph: String): Boolean {
            val regex =
                compiled
                    ?: Regex("(?<![\\p{L}\\p{N}_/.-])${Regex.escape(name)}(?![\\p{L}\\p{N}_/-])", RegexOption.IGNORE_CASE)
                        .also { compiled = it }
            return regex.containsMatchIn(paragraph)
        }
    }

    /** The repositories the message could mean by each short name. */
    private val known: Map<String, List<Repository>>

    /** Every repository path a short name could mean, including plain `owner/repo` mentions. */
    private val named: Map<String, Set<String>>

    /** Short names in [known] that can refer to a repository other than [workspace]. */
    private val otherNames: List<OtherName>

    init {
        val found = ArrayList<Repository>(1 + urlRepos.size + refRepos.size)
        if (workspace != null) found += workspace
        found += urlRepos
        found += refRepos
        known =
            if (found.isEmpty()) {
                emptyMap()
            } else {
                found.distinctBy { it.path }.groupBy { it.name }
            }
        // A plain `owner/repo` may be a file path, so it never becomes a link target, but a
        // repository it could name makes that short name ambiguous.
        named =
            if (known.isEmpty() && qualifiedRepos.isEmpty()) {
                emptyMap()
            } else {
                val map = LinkedHashMap<String, MutableSet<String>>()
                for (repos in known.values) {
                    for (repo in repos) {
                        map.getOrPut(repo.name) { LinkedHashSet() }.add(repo.path)
                    }
                }
                for (repo in qualifiedRepos) {
                    map.getOrPut(repo.name) { LinkedHashSet() }.add(repo.path)
                }
                map
            }
        otherNames =
            if (workspace == null || known.isEmpty()) {
                emptyList()
            } else {
                known.entries.mapNotNull { (name, repositories) ->
                    if (repositories.any { it.path != workspace.path }) OtherName(name) else null
                }
            }
    }

    internal fun sameTableAs(other: GitHubReferences): Boolean =
        workspace == other.workspace && known == other.known && named == other.named

    /** Whether `paragraph`, a paragraph's or table cell's source, names a repository other than the workspace's. */
    fun ambiguous(paragraph: String): Boolean {
        val workspace = workspace ?: return true
        if ('/' in paragraph) {
            if (
                paragraph.contains("github.com/", ignoreCase = true) &&
                githubUrls.findAll(paragraph).any { repository(it.groupValues[1], it.groupValues[2])?.path != workspace.path }
            ) {
                return true
            }
            if (
                '#' in paragraph &&
                references.findAll(paragraph).any {
                    it.groupValues[1].isNotEmpty() && repository(it.groupValues[1], it.groupValues[2])?.path != workspace.path
                }
            ) {
                return true
            }
            if (
                qualified.findAll(paragraph).any {
                    it.groupValues[1].isNotEmpty() && repository(it.groupValues[1], it.groupValues[2])?.path != workspace.path
                }
            ) {
                return true
            }
        }
        for (other in otherNames) {
            if (other.matches(paragraph)) return true
        }
        return false
    }

    /** `text`, one run of literal prose, with its references linked except at the `escaped` hashes. */
    fun link(
        text: String,
        escaped: Set<Int>,
        ambiguous: Boolean,
    ): List<Inline> = link(text, escaped) { ambiguous }

    internal fun link(
        text: String,
        escaped: Set<Int>,
        isAmbiguous: () -> Boolean,
    ): List<Inline> {
        if ('#' !in text) return listOf(Inline.Plain(text))
        var parts: MutableList<Inline>? = null
        var offset = 0
        for (match in references.findAll(text)) {
            val (owner, name, space, number) = match.destructured
            if (escaped.isNotEmpty() && match.range.last - number.length in escaped) continue
            var start = match.range.first
            var target = if (owner.isNotEmpty()) repository(owner, name) else null
            if (owner.isEmpty() && name.isNotEmpty()) {
                val key = name.lowercase()
                val paths = named[key]
                if (paths?.size == 1) target = known[key]?.firstOrNull()
                // A repository name that is not a unique target leaves its number unlinked.
                if (target == null && (paths != null || space.isEmpty())) continue
                if (target == null) start = match.range.last + 1 - number.length - 1
            }
            if (target == null && owner.isEmpty() && workspace != null && !isAmbiguous()) target = workspace
            if (target == null) continue
            val out = parts ?: ArrayList<Inline>(4).also { parts = it }
            if (start > offset) out += Inline.Plain(text.substring(offset, start))
            out += Inline.Linked("${target.url}/pull/$number", listOf(Inline.Plain(text.substring(start, match.range.last + 1))))
            offset = match.range.last + 1
        }
        val out = parts ?: return listOf(Inline.Plain(text))
        if (offset < text.length) out += Inline.Plain(text.substring(offset))
        return out
    }

    companion object {
        private const val OWNER = "[a-z\\d](?:[a-z\\d-]*[a-z\\d])?"
        private const val REPO = "[a-z\\d._-]+"

        // In prose a trailing period ends the sentence, as in GFM autolinks; elsewhere it is part of the name.
        private const val PROSE_REPO = "[a-z\\d._-]*[a-z\\d_-]"
        private val repositoryUrl = Regex("https://github\\.com/($OWNER)/($REPO)/?", RegexOption.IGNORE_CASE)
        private val githubUrls = Regex("https://github\\.com/($OWNER)/($PROSE_REPO)", RegexOption.IGNORE_CASE)
        private val qualified = Regex("(?<![\\p{L}\\p{N}_/.-])($OWNER)/($PROSE_REPO)(?![\\p{L}\\p{N}_/])", RegexOption.IGNORE_CASE)
        private val references =
            Regex(
                "(?<![\\p{L}\\p{N}_/#\\\\])(?:(?:($OWNER)/)?($PROSE_REPO)( ?))?#([1-9]\\d{0,14})(?![\\p{L}\\p{N}_/-])",
                RegexOption.IGNORE_CASE,
            )

        /** The repository a workspace's GitHub URL names, or null for anything else. */
        fun repository(url: String?): Repository? =
            url?.let(repositoryUrl::matchEntire)?.let { repository(it.groupValues[1], it.groupValues[2]) }

        internal fun scan(source: String): RepoScan {
            if ('/' !in source) return RepoScan.EMPTY
            val urlRepos =
                if (source.contains("github.com/", ignoreCase = true)) {
                    githubUrls.findAll(source)
                        .mapNotNull { repository(it.groupValues[1], it.groupValues[2]) }
                        .distinctBy { it.path }
                        .toList()
                } else {
                    emptyList()
                }
            val refRepos =
                if ('#' in source) {
                    references.findAll(source)
                        .mapNotNull { match ->
                            match.groupValues[1].takeIf { it.isNotEmpty() }?.let { repository(it, match.groupValues[2]) }
                        }.distinctBy { it.path }
                        .toList()
                } else {
                    emptyList()
                }
            val qualifiedRepos =
                qualified.findAll(source)
                    .mapNotNull { repository(it.groupValues[1], it.groupValues[2]) }
                    .distinctBy { it.path }
                    .toList()
            if (urlRepos.isEmpty() && refRepos.isEmpty() && qualifiedRepos.isEmpty()) return RepoScan.EMPTY
            return RepoScan(urlRepos, refRepos, qualifiedRepos)
        }

        private fun repository(
            owner: String,
            name: String,
        ): Repository? =
            if (name == "." || name == "..") {
                null
            } else {
                Repository("https://github.com/$owner/$name", "$owner/$name".lowercase(), name.lowercase())
            }
    }
}
