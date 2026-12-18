package ai.river.pilot.kit

import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * Exhaustive token-by-token AST equivalence tests proving [StreamingMarkdownParser.parse] produces
 * an AST strictly equal to [MarkdownParser.blocks] on every streaming step and edit trajectory.
 */
class StreamingMarkdownEquivalenceTest {
    private val workspace = "https://github.com/acme/webapp"

    private fun assertCharByCharEquivalent(
        text: String,
        repository: String? = workspace,
        label: String = "case",
    ) {
        val stream = StreamingMarkdownParser(repository)
        for (end in 0..text.length) {
            val prefix = text.substring(0, end)
            val expected = MarkdownParser.blocks(prefix, repository)
            val actual = stream.parse(prefix)
            assertEquals(
                expected,
                actual,
                "Mismatch at $label step=$end/${text.length} prefix=${prefix.replace("\n", "\\n")}",
            )
        }
    }

    private fun assertTrajectoryEquivalent(
        steps: List<String>,
        repository: String? = workspace,
        label: String = "trajectory",
    ) {
        val stream = StreamingMarkdownParser(repository)
        for ((index, text) in steps.withIndex()) {
            val expected = MarkdownParser.blocks(text, repository)
            val actual = stream.parse(text)
            assertEquals(
                expected,
                actual,
                "Mismatch at $label step=$index text=${text.replace("\n", "\\n")}",
            )
        }
    }

    @Test
    fun adversarialConstructsMatchCharacterByCharacter() {
        val cases =
            listOf(
                "headings_and_setext" to
                    "# ATX #101\n\nSetext #102\n---\n\nAnother heading\n===\n\nBody #103.",
                "fenced_backticks_and_nested_fence" to
                    "Intro #1.\n\n````markdown\n```kotlin\nval x = \"#2\"\n```\n````\n\nAfter #3.",
                "fenced_tildes_and_info" to
                    "Lead.\n\n~~~rust extra\nfn main() { // x[0]: i32\n}\n~~~\n\nTail #9.",
                "indented_code_blocks" to "First.\n\n    line 1\n\n    line 2\n\nAfter #12.",
                "gfm_table_without_and_with_blank_line" to
                    "Intro.\n\n| A | B |\n| - | - |\n| 1 | #2 |\nx | #3\n\nAfter #4.",
                "ordered_list_merge_across_blank_line" to
                    "1. first\n\n2. second\n\n3) third\n\nAfter #5.",
                "ordered_list_with_bare_number_paragraph" to "1. first\n\n2\n\nAfter #6.",
                "bullet_list_with_nested_and_rule" to
                    "- one\n\n  continuation\n\n  - nested #1\n\n---\n\n* star\n\nAfter #2.",
                "task_lists_and_escaped_in_progress" to
                    "- [x] Done #1\n- [/] Active #2\n- [ ] Todo #3\n- \\[/] Escaped\n- [\\/] Escaped2\n- &#91;/] Entity\n\nAfter.",
                "blockquotes_lazy_and_separate" to
                    "> quote line 1\nlazy line 2 #7\n>\n> para 2\n\n> second quote #8\n\nAfter #9.",
                "html_blocks_all_kinds" to
                    "<pre>\nline 1\n\nline 2\n</pre>\n\n<!-- comment -->\nnext\n\n<div>\n#55\n</div>\n\nAfter #56.",
                "reference_links_defined_late" to
                    "See [first][ref] and [second][two].\n\nMiddle #10.\n\n[ref]: https://example.com/1\n[two]: https://example.com/2",
                "reference_links_defined_early" to
                    "[ref]: https://example.com/early\n\nParagraph 1.\n\nUse [it][ref] and #11.",
                "list_merge_via_disappearing_ref_def" to
                    "- item 1\n\n[foo]: https://example.com\n\n- item 2\n\nEnd.",
                "code_block_with_ref_def_marker" to
                    "Before.\n\n```python\nd: dict[str, int] = {}\nx[0]: int = 1\n```\n\nMiddle #20.\n\nAfter #21.",
                "github_ambiguity_flip_via_late_url" to
                    "Fixed tools #12 and #13.\n\nMiddle paragraph.\n\nSee https://github.com/acme/tools/pull/1",
                "github_ambiguity_flip_via_late_qualified" to
                    "See https://github.com/acme/infra.\n\nFixed infra #43.\n\nLater other-org/infra appeared.",
                "github_ambiguity_flip_on_bare_number" to
                    "See infra and #108.\n\nMiddle.\n\nOpened https://github.com/acme/infra/pull/99.",
                "github_casing_override_late_url" to
                    "Mentioned acme/tools#5.\n\nFixed tools #6.\n\nCanonical https://github.com/Acme/Tools.",
                "github_partial_url_typing" to
                    "Fixed tools #1.\n\nCheck https://github.com/acme/tools/pull/2.",
                "escaped_hashes_and_entities" to
                    "\\#109 \\\\#110 \\\\\\#111 &#35;112 &num;113 `#114` #115.\n\nNext #116.",
                "crlf_and_cr_line_endings" to
                    "Para 1 #1.\r\n\r\n- [/] Task #2\r\n\r\nPara 2 #3.\r\rPara 3 #4.",
                "unicode_emoji_and_cjk" to
                    "見て #999 🚀👨‍👩‍👧‍👦\n\n日本語テスト café\n\nمرحبا #1000\n\n```text\n🎉\n```\n\nDone #1001.",
                "unicode_case_folding_ambiguity" to
                    "https://github.com/acme/strasse\n\nStraße and #123.\n\nNext #124.",
                "sha_and_malformed_numbers" to
                    "Commit deadbeef1234567890abcdef and #0 #0123 #123abc word#123 ##123 #9007199254740992.\n\nValid #42.",
            )
        for ((name, text) in cases) {
            assertCharByCharEquivalent(text, workspace, label = "$name(workspace)")
            assertCharByCharEquivalent(text, null, label = "$name(null)")
        }
    }

    @Test
    fun nonAppendEditsShrinksAndRepeatsRemainExact() {
        val steps =
            listOf(
                "",
                "   \n\n  ",
                "First #1.\n\nSecond #2.",
                "First #1.\n\nSecond #2.", // exact repeat
                "First #1.\n\nSecond #2.\n\nThird #3.",
                "First #1.\n\nSecond #2.", // shrink back
                "First #1.\n\nEdited #99.\n\nThird #3.", // mid-document edit
                "1. item 1\n\nhello\nworld",
                "1. item 1\n\n2. item 2", // tail replaced into ordered-list continuation
                "",
                "Fresh start #7.\n\nNew tail #8.",
                "See tools #1.\n\nhttps://github.com/acme/tools",
                "See tools #1.\n\nhttps://github.com/acme/tool", // shrink breaking repo name
            )
        assertTrajectoryEquivalent(steps, workspace, label = "non_append_edits")
    }

    @Test
    fun completedLeadingBlocksAreReusedByExactReference() {
        val stream = StreamingMarkdownParser(workspace)
        val delta1 =
            "## Summary\n\nFirst paragraph #1.\n\n```kotlin\nval x = 1\n```\n\nWorking on tail"
        val blocks1 = stream.parse(delta1)
        assertEquals(4, blocks1.size)

        val delta2 = "$delta1 with more words"
        val blocks2 = stream.parse(delta2)
        assertEquals(4, blocks2.size)
        // Heading, Paragraph, and FencedCodeBlock must all be the exact same instances.
        assertSame(blocks1[0], blocks2[0])
        assertSame(blocks1[1], blocks2[1])
        assertSame(blocks1[2], blocks2[2])

        val delta3 = "$delta2.\n\nBrand new fifth block"
        val blocks3 = stream.parse(delta3)
        assertEquals(5, blocks3.size)
        assertSame(blocks2[0], blocks3[0])
        assertSame(blocks2[1], blocks3[1])
        assertSame(blocks2[2], blocks3[2])

        val delta4 = "$delta3 still streaming"
        val blocks4 = stream.parse(delta4)
        assertEquals(5, blocks4.size)
        // Now the fourth block has also been committed and is reused by identity.
        assertSame(blocks3[0], blocks4[0])
        assertSame(blocks3[1], blocks4[1])
        assertSame(blocks3[2], blocks4[2])
        assertSame(blocks3[3], blocks4[3])
    }

    @Test
    fun allCompletedBlockTypesAreReusedByReferenceAcrossStreamingDeltas() {
        val stream = StreamingMarkdownParser(workspace)
        val prefix =
            listOf(
                    "# ATX Heading",
                    "Setext Heading\n---",
                    "Paragraph with #42 and **bold**.",
                    "```kotlin\nval x = 1\n```",
                    "    indented()",
                    "> Quoted line",
                    "- [x] Done\n- [/] Active",
                    "1. One\n2. Two",
                    "| Col A | Col B |\n| --- | --- |\n| one | #43 |",
                    "---",
                    "<div>raw</div>",
                )
                .joinToString("\n\n")
        // After a completed first line of the trailing paragraph, every preceding block type must
        // commit.
        val delta1 = "$prefix\n\nTail line 1\nTail line 2"
        val blocks1 = stream.parse(delta1)
        assertEquals(12, blocks1.size)

        val delta2 = "$delta1 with more tokens"
        val blocks2 = stream.parse(delta2)
        assertEquals(12, blocks2.size)
        assertEquals(MarkdownParser.blocks(delta2, workspace), blocks2)
        for (i in 0 until 11) {
            assertSame(
                blocks1[i],
                blocks2[i],
                "Expected completed block $i (${blocks1[i]::class.simpleName}) to be reused by reference",
            )
        }
    }

    @Test
    fun fuzz1000RandomStreamingTrajectoriesMatchFullParseOnEveryStep() {
        val rng = Random(20261218L)
        val repositories =
            listOf(
                null,
                "https://github.com/acme/webapp",
                "https://github.com/acme/service-",
                "https://github.com/acme/service.",
                "https://example.com/not/github",
            )
        val fragments =
            listOf(
                "Plain prose with **bold**, *italic*, ~~strike~~, and `code #99`.",
                "Check #12 and **#34** plus \\#56 and &#35;78.",
                "Cross repo acme/tools#7 and other-org/webapp #8 and infra #9.",
                "Link https://github.com/acme/infra/pull/42 and https://github.com/Acme/Tools.",
                "Ambiguous path other-org/webapp or apps/river-pilot with river-pilot #15 and #16.",
                "## Heading #101",
                "Setext Title #102\n---",
                "Setext H1\n===",
                "```kotlin\nval a = \"#103\"\nval b = x[0]: Int\n```",
                "````markdown\n```\nfenced inside\n```\n````",
                "~~~\ntilde fence\n\nstill inside\n~~~",
                "    indented code #104\n    second line",
                "| Col 1 | Col 2 |\n| --- | --- |\n| #201 | infra #202 |\n| acme/tools#203 | plain |",
                "- [x] Checked #301\n- [/] In progress #302\n- [ ] Pending #303\n- \\[/] Escaped",
                "1. First item\n2. Second item #304",
                "2",
                "3. Continues ordered list",
                "> Quoted #401\n> second line\n>\n> new quoted para",
                "<div>\nhtml #501\n</div>",
                "<!-- comment -->",
                "---",
                "See [ref link][r1] and ![pic](out/chart.png).",
                "[r1]: https://example.org/ref",
                "Unicode 見て #601 🚀 café naïve مرحبا #602.",
            )
        val separators = listOf("\n\n", "\n", "\r\n\r\n", "\n   \n", "\n\n\n")

        var totalSteps = 0
        val caseCount = 1_100
        for (caseIndex in 0 until caseCount) {
            val repo = repositories[rng.nextInt(repositories.size)]
            val blockCount = rng.nextInt(2, 9)
            val doc = buildString {
                for (i in 0 until blockCount) {
                    if (i > 0) append(separators[rng.nextInt(separators.size)])
                    append(fragments[rng.nextInt(fragments.size)])
                }
            }
            val stream = StreamingMarkdownParser(repo)
            var cursor = 0
            while (cursor < doc.length) {
                // Bias toward small deltas around newlines and syntax boundaries, plus occasional
                // jumps.
                val step =
                    when (rng.nextInt(10)) {
                        0,
                        1,
                        2 -> rng.nextInt(1, 4)
                        3,
                        4,
                        5,
                        6 -> rng.nextInt(4, 18)
                        else -> rng.nextInt(18, 55)
                    }
                cursor = (cursor + step).coerceAtMost(doc.length)
                val prefix = doc.substring(0, cursor)
                val expected = MarkdownParser.blocks(prefix, repo)
                val actual = stream.parse(prefix)
                assertEquals(
                    expected,
                    actual,
                    "Fuzz mismatch case=$caseIndex repo=$repo cursor=$cursor/${doc.length}",
                )
                totalSteps++

                // Occasionally inject a non-append edit or shrink and verify recovery.
                if (rng.nextInt(25) == 0 && cursor > 4) {
                    val cut = rng.nextInt(0, cursor)
                    val mutated = doc.substring(0, cut) + " #777"
                    assertEquals(
                        MarkdownParser.blocks(mutated, repo),
                        stream.parse(mutated),
                        "Fuzz mutation mismatch case=$caseIndex",
                    )
                    totalSteps++
                    // Resume streaming from current prefix.
                    assertEquals(
                        expected,
                        stream.parse(prefix),
                        "Fuzz resume mismatch case=$caseIndex",
                    )
                    totalSteps++
                }
            }
        }
        assertTrue(
            totalSteps > 15_000,
            "Expected > 15,000 verified streaming steps, got $totalSteps",
        )
    }
}
