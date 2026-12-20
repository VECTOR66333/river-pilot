package ai.river.pilot.kit

/** What a stretch of code is, for syntax highlighting (ported from iOS CodeTokenizer.swift). */
enum class CodeTokenKind {
    Plain,
    Keyword,
    String,
    Number,
    Comment,
    Type,
    Property,
    Inserted,
    Deleted,
}

/** A stretch of code of one kind. Concatenating the runs of a text reproduces the text. */
data class CodeRun(val kind: CodeTokenKind, val text: String)

/**
 * Small single-pass tokenizer for the languages agents write most: keywords, strings, numbers,
 * comments, type names, properties, and unified diffs. Unknown languages remain plain.
 */
object CodeTokenizer {
    /** Text longer than this is not coloured. */
    const val LIMIT = 200_000

    fun runs(code: String, language: String?): List<CodeRun> {
        if (code.isEmpty()) return emptyList()
        val syntax = Syntax.named(language)
        if (syntax == null || code.length > LIMIT) {
            return listOf(CodeRun(CodeTokenKind.Plain, code))
        }
        val spans = if (syntax.isDiff) scanDiff(code) else scan(code, syntax)
        val result = ArrayList<CodeRun>(spans.size)
        for (span in spans) {
            if (span.end > span.start) {
                result.add(CodeRun(span.kind, code.substring(span.start, span.end)))
            }
        }
        return result
    }

    private data class Span(val kind: CodeTokenKind, val start: Int, var end: Int)

    private fun scan(code: String, syntax: Syntax): List<Span> {
        val spans = ArrayList<Span>()
        val n = code.length
        var i = 0

        fun emit(kind: CodeTokenKind, start: Int, end: Int) {
            if (end <= start) return
            val last = spans.lastOrNull()
            if (
                kind == CodeTokenKind.Plain &&
                    last != null &&
                    last.kind == CodeTokenKind.Plain &&
                    last.end == start
            ) {
                last.end = end
            } else {
                spans.add(Span(kind, start, end))
            }
        }

        fun matches(token: String, at: Int): Boolean =
            code.regionMatches(at, token, 0, token.length)

        fun lineEnd(from: Int): Int {
            var j = from
            while (j < n && code[j] != '\n') j++
            return j
        }

        fun nextNonSpace(from: Int): Char? {
            var j = from
            while (j < n && (code[j] == ' ' || code[j] == '\t')) j++
            return if (j < n) code[j] else null
        }

        scanning@ while (i < n) {
            val c = code[i]
            val block = syntax.block
            if (block != null && matches(block.first, i)) {
                var j = i + block.first.length
                while (j < n && !matches(block.second, j)) j++
                val end = minOf(n, j + block.second.length)
                emit(CodeTokenKind.Comment, i, end)
                i = end
                continue
            }
            for (prefix in syntax.line) {
                if (matches(prefix, i)) {
                    // `#` opens a comment only at a line's start or after whitespace: `$#` and
                    // `a#b` are not.
                    if (prefix == "#" && i > 0 && !isSpace(code[i - 1])) break
                    val end = lineEnd(i)
                    emit(CodeTokenKind.Comment, i, end)
                    i = end
                    continue@scanning
                }
            }
            if (c in syntax.quotes) {
                val start = i
                if (syntax.triple && i + 2 < n && code[i + 1] == c && code[i + 2] == c) {
                    var j = i + 3
                    while (
                        j < n &&
                            !(code[j] == c && j + 2 < n && code[j + 1] == c && code[j + 2] == c)
                    ) j++
                    i = minOf(n, j + 3)
                } else {
                    var j = i + 1
                    val multiline = c == '`'
                    while (j < n && code[j] != c) {
                        if (code[j] == '\\') j++ else if (code[j] == '\n' && !multiline) break
                        j++
                    }
                    i = minOf(n, if (j < n && code[j] == c) j + 1 else j)
                }
                val isKey = syntax.key != null && nextNonSpace(i) == syntax.key
                emit(
                    if (isKey && syntax.stringKeys) CodeTokenKind.Property
                    else CodeTokenKind.String,
                    start,
                    i,
                )
                continue
            }
            if (isDigit(c) && (i == 0 || !isWord(code[i - 1]))) {
                var j = i + 1
                while (
                    j < n &&
                        (isWord(code[j]) || (code[j] == '.' && j + 1 < n && isDigit(code[j + 1])))
                ) j++
                emit(CodeTokenKind.Number, i, j)
                i = j
                continue
            }
            if (isWordStart(c) || (syntax.markup && c == '<')) {
                var start = i
                var j = i
                if (syntax.markup && c == '<') {
                    j++
                    if (j < n && code[j] == '/') j++
                    emit(CodeTokenKind.Plain, i, j)
                    start = j
                    if (j >= n || !isWordStart(code[j])) {
                        i = j
                        continue
                    }
                }
                while (j < n && (isWord(code[j]) || (syntax.dashed && code[j] == '-'))) j++
                val word = code.substring(start, j)
                val kind =
                    when {
                        syntax.markup ->
                            if (start > i) CodeTokenKind.Keyword
                            else if (nextNonSpace(j) == '=') CodeTokenKind.Property
                            else CodeTokenKind.Plain
                        (if (syntax.folds) word.lowercase() else word) in syntax.keywords ->
                            CodeTokenKind.Keyword
                        syntax.key != null &&
                            !syntax.stringKeys &&
                            nextNonSpace(j) == syntax.key &&
                            (syntax.key != ':' || (j < n && code[j] == ':')) ->
                            CodeTokenKind.Property
                        syntax.types && code[start] in 'A'..'Z' -> CodeTokenKind.Type
                        else -> CodeTokenKind.Plain
                    }
                emit(kind, start, j)
                i = j
                continue
            }
            emit(CodeTokenKind.Plain, i, i + 1)
            i++
        }
        return spans
    }

    private fun scanDiff(code: String): List<Span> {
        val spans = ArrayList<Span>()
        val n = code.length
        var i = 0
        while (i < n) {
            var j = i
            while (j < n && code[j] != '\n') j++
            val end = minOf(n, j + 1)
            val kind =
                when (code[i]) {
                    '+' -> CodeTokenKind.Inserted
                    '-' -> CodeTokenKind.Deleted
                    '@' -> CodeTokenKind.Keyword
                    else -> CodeTokenKind.Plain
                }
            spans.add(Span(kind, i, end))
            i = end
        }
        return spans
    }

    private fun isDigit(c: Char): Boolean = c in '0'..'9'

    private fun isSpace(c: Char): Boolean = c == ' ' || c == '\t' || c == '\n' || c == '\r'

    private fun isWordStart(c: Char): Boolean =
        c in 'A'..'Z' || c in 'a'..'z' || c == '_' || c.code >= 0x80

    private fun isWord(c: Char): Boolean = isWordStart(c) || isDigit(c)

    private class Syntax(
        val keywords: Set<String> = emptySet(),
        val line: List<String> = emptyList(),
        val block: Pair<String, String>? = null,
        val quotes: Set<Char> = setOf('"'),
        val triple: Boolean = false,
        val types: Boolean = true,
        val folds: Boolean = false,
        val key: Char? = null,
        val stringKeys: Boolean = false,
        val dashed: Boolean = false,
        val markup: Boolean = false,
        val isDiff: Boolean = false,
    ) {
        companion object {
            private fun words(text: String): Set<String> = text.split(' ').toSet()

            private val slashes = listOf("//")
            private val star = "/*" to "*/"
            private val hash = listOf("#")

            private fun cLike(
                keywords: String,
                quotes: Set<Char> = setOf('"', '\''),
                triple: Boolean = false,
            ) =
                Syntax(
                    keywords = words(keywords),
                    line = slashes,
                    block = star,
                    quotes = quotes,
                    triple = triple,
                )

            private val swift =
                cLike(
                    "actor any as associatedtype async await break case catch class continue default defer deinit do else enum extension fallthrough false fileprivate final for func guard if import in indirect init inout internal is isolated lazy let mutating nil nonisolated open operator override private protocol public repeat rethrows return self Self some static struct subscript super switch throw throws true try typealias var weak where while",
                    quotes = setOf('"'),
                    triple = true,
                )
            private val rust =
                cLike(
                    "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while",
                    quotes = setOf('"'),
                )
            private val script =
                cLike(
                    "abstract any as async await boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in instanceof interface keyof let namespace new null number of private protected public readonly return set static string super switch this throw true try type typeof undefined var void while yield",
                    quotes = setOf('"', '\'', '`'),
                )
            private val go =
                cLike(
                    "break case chan const continue default defer else fallthrough false for func go goto if import interface map nil package range return select struct switch true type var",
                    quotes = setOf('"', '\'', '`'),
                )
            private val c =
                cLike(
                    "abstract auto bool boolean break byte case catch char class const constexpr continue data default delete do double else enum explicit extends extern false final finally float for fun friend goto if implements import in inline int interface internal is long namespace new null nullptr object operator override package private protected public return sealed short signed sizeof static struct super switch template this throw throws true try typedef typename union unsigned using val var virtual void volatile when while",
                    triple = false,
                )
            private val python =
                Syntax(
                    keywords =
                        words(
                            "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield self"
                        ),
                    line = hash,
                    quotes = setOf('"', '\''),
                    triple = true,
                )
            private val ruby =
                Syntax(
                    keywords =
                        words(
                            "alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo require rescue retry return self super then true undef unless until when while yield"
                        ),
                    line = hash,
                    quotes = setOf('"', '\''),
                )
            private val shell =
                Syntax(
                    keywords =
                        words(
                            "if then else elif fi for while until do done case esac in function return exit export local readonly set unset source echo cd"
                        ),
                    line = hash,
                    quotes = setOf('"', '\'', '`'),
                    types = false,
                )
            private val yaml =
                Syntax(
                    keywords = words("true false null yes no on off"),
                    line = hash,
                    quotes = setOf('"', '\''),
                    types = false,
                    key = ':',
                    dashed = true,
                )
            private val toml =
                Syntax(
                    keywords = words("true false"),
                    line = hash,
                    quotes = setOf('"', '\''),
                    triple = true,
                    types = false,
                    key = '=',
                    dashed = true,
                )
            private val json =
                Syntax(
                    keywords = words("true false null"),
                    line = slashes,
                    quotes = setOf('"'),
                    types = false,
                    key = ':',
                    stringKeys = true,
                )
            private val sql =
                Syntax(
                    keywords =
                        words(
                            "add all alter and as asc begin between by case commit constraint create database default delete desc distinct drop else end exists foreign from group having if in index inner insert into is join key left like limit not null on or order outer primary references right rollback select set table then union unique update values view when where with"
                        ),
                    line = listOf("--"),
                    block = star,
                    quotes = setOf('\'', '"'),
                    types = false,
                    folds = true,
                )
            private val css =
                Syntax(
                    keywords = words("important media import supports keyframes from to"),
                    block = star,
                    quotes = setOf('"', '\''),
                    types = false,
                    key = ':',
                    dashed = true,
                )
            private val markup =
                Syntax(
                    block = "<!--" to "-->",
                    quotes = setOf('"', '\''),
                    types = false,
                    dashed = true,
                    markup = true,
                )
            private val diff = Syntax(isDiff = true)

            fun named(name: String?): Syntax? {
                val first =
                    name?.lowercase()?.split(' ', ',', '{')?.firstOrNull()?.takeIf {
                        it.isNotEmpty()
                    } ?: return null
                return when (first) {
                    "swift" -> swift
                    "rust",
                    "rs" -> rust
                    "js",
                    "jsx",
                    "ts",
                    "tsx",
                    "mjs",
                    "cjs",
                    "javascript",
                    "typescript" -> script
                    "go",
                    "golang" -> go
                    "c",
                    "h",
                    "cc",
                    "cpp",
                    "cxx",
                    "hpp",
                    "c++",
                    "objc",
                    "m",
                    "mm",
                    "java",
                    "kotlin",
                    "kt",
                    "kts",
                    "cs",
                    "csharp",
                    "scala",
                    "dart",
                    "php",
                    "zig",
                    "proto" -> c
                    "py",
                    "python" -> python
                    "rb",
                    "ruby" -> ruby
                    "sh",
                    "bash",
                    "zsh",
                    "shell",
                    "fish",
                    "console",
                    "dockerfile",
                    "makefile" -> shell
                    "yaml",
                    "yml" -> yaml
                    "toml",
                    "ini",
                    "cfg",
                    "conf",
                    "properties",
                    "env" -> toml
                    "json",
                    "jsonl",
                    "json5",
                    "jsonc" -> json
                    "sql" -> sql
                    "css",
                    "scss",
                    "less" -> css
                    "html",
                    "htm",
                    "xml",
                    "svg",
                    "plist",
                    "vue",
                    "svelte" -> markup
                    "diff",
                    "patch" -> diff
                    else -> null
                }
            }
        }
    }
}
