package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals

class CodeTokenizerTest {
    @Test
    fun highlightsPythonCommentsKeywordsStringsAndNumbers() {
        val code = "# resume.py\nloader.seek(42)\nreturn \"ok\" # was missing"
        val runs = CodeTokenizer.runs(code, "python")
        assertEquals(code, runs.joinToString("") { it.text })
        assertEquals(
            listOf("# resume.py", "# was missing"),
            runs.filter { it.kind == CodeTokenKind.Comment }.map { it.text },
        )
        assertEquals(listOf("42"), runs.filter { it.kind == CodeTokenKind.Number }.map { it.text })
        assertEquals(
            listOf("return"),
            runs.filter { it.kind == CodeTokenKind.Keyword }.map { it.text },
        )
        assertEquals(
            listOf("\"ok\""),
            runs.filter { it.kind == CodeTokenKind.String }.map { it.text },
        )
    }

    @Test
    fun unknownLanguageStaysPlainAndPreservesText() {
        val code = "hello world"
        val runs = CodeTokenizer.runs(code, "unknownlang")
        assertEquals(listOf(CodeRun(CodeTokenKind.Plain, code)), runs)
    }
}
