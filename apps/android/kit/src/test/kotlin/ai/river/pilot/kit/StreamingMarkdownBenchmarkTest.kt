package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class StreamingMarkdownBenchmarkTest {
    companion object {
        private const val REPOSITORY = "https://github.com/acme/webapp"
        private const val DELTA_COUNT = 300

        /** Builds a deterministic ~16 KiB Markdown reply with realistic River Pilot content. */
        fun sample16KiBReply(): String {
            val section =
                """
                ## Investigation Summary

                Reviewed the relay pipeline in `ThreadStore.kt` alongside https://github.com/acme/infra/pull/42 and acme/tools#18.
                The primary issue tracked in #1234 and **#1235** reproduces whenever a long assistant reply streams at 30 deltas/s
                while background hosts emit status updates. Notice how `infra` mentions in a paragraph make bare numbers like #1236
                ambiguous, whereas a clean paragraph still links #1237 to the workspace repository.

                ### Key Findings

                - [x] Confirmed `GitHubReferences.ambiguous` compiles a regex per known repository on every paragraph and table cell.
                - [/] Implementing prefix-reusing streaming Markdown parsing with exact AST equivalence.
                - [ ] Verify token-by-token equivalence across 1,000+ cases and measure 300-delta wall time.

                ```kotlin
                fun parseDelta(text: String, repository: String?): List<MarkdownBlock> {
                    val blocks = MarkdownParser.blocks(text, repository)
                    return blocks.filterNot { it == MarkdownBlock.Rule }
                }
                ```

                | Stage | Trigger | Cost | Status |
                | --- | --- | --- | --- |
                | CommonMark parse | Every delta | O(M) per step | Pending #1238 |
                | Source spans | Every inline | Allocates spans | Pending #1239 |
                | GitHub regexes | Every cell | Compiles Pattern | Pending #1240 |
                | Compose diff | Every block | Deep equals | Pending #1241 |

                > Keeping completed leading blocks stable by reference (`===`) lets Compose skip unchanged `MarkdownBlockView`
                > subtrees in O(1) without rebuilding `AnnotatedString`s or re-laying out earlier paragraphs.

                1. Preserve bit-for-bit AST identity with `MarkdownParser.blocks`.
                2. Fall back to full parsing immediately on reference definitions or repository-table changes.
                3. Keep all fast paths strictly zero-render-change.

                ---
                """
                    .trimIndent()
            val builder = StringBuilder(17_000)
            var index = 1
            while (builder.length < 16_384) {
                if (builder.isNotEmpty()) builder.append("\n\n")
                builder.append("<!-- section ").append(index).append(" -->\n\n")
                builder.append(section.replace("#123", "#${120 + index}"))
                index++
            }
            return builder.toString()
        }

        fun streamingDeltas(fullText: String, count: Int = DELTA_COUNT): List<String> =
            (1..count).map { step ->
                val end = ((fullText.length.toLong() * step) / count).toInt().coerceAtLeast(1)
                fullText.substring(0, end)
            }
    }

    @Test
    fun benchmark300DeltasOn16KiBReply() {
        val reply = sample16KiBReply()
        val deltas = streamingDeltas(reply, DELTA_COUNT)
        assertTrue(reply.length >= 16_384, "Expected >= 16 KiB reply, got ${reply.length} chars")

        // Verify exact AST equality at every single delta before timing.
        val verifyParser = StreamingMarkdownParser(REPOSITORY)
        var reusedBlockCount = 0
        var previousBlocks: List<MarkdownBlock> = emptyList()
        for (delta in deltas) {
            val expected = MarkdownParser.blocks(delta, REPOSITORY)
            val actual = verifyParser.parse(delta)
            assertEquals(expected, actual)
            val sharedPrefix = minOf(previousBlocks.size, actual.size)
            for (i in 0 until sharedPrefix) {
                if (previousBlocks[i] === actual[i]) reusedBlockCount++
            }
            previousBlocks = actual
        }
        assertTrue(
            reusedBlockCount > 10_000,
            "Expected heavy prefix block reference reuse, got $reusedBlockCount",
        )

        // Warmup both paths.
        repeat(2) {
            val stream = StreamingMarkdownParser(REPOSITORY)
            for (delta in deltas) {
                MarkdownParser.blocks(delta, REPOSITORY)
                stream.parse(delta)
            }
        }

        val fullRuns =
            List(5) {
                val start = System.nanoTime()
                var totalBlocks = 0
                for (delta in deltas) {
                    totalBlocks += MarkdownParser.blocks(delta, REPOSITORY).size
                }
                val elapsedMs = (System.nanoTime() - start) / 1_000_000.0
                assertTrue(totalBlocks > 0)
                elapsedMs
            }

        val incrementalRuns =
            List(5) {
                val start = System.nanoTime()
                val stream = StreamingMarkdownParser(REPOSITORY)
                var totalBlocks = 0
                for (delta in deltas) {
                    totalBlocks += stream.parse(delta).size
                }
                val elapsedMs = (System.nanoTime() - start) / 1_000_000.0
                assertTrue(totalBlocks > 0)
                elapsedMs
            }

        val fullMedian = fullRuns.sorted()[fullRuns.size / 2]
        val incMedian = incrementalRuns.sorted()[incrementalRuns.size / 2]
        val speedup = fullMedian / incMedian.coerceAtLeast(0.001)
        println(
            "BENCHMARK_AFTER chars=${reply.length} deltas=$DELTA_COUNT " +
                "full_fastpath_median_ms=${"%.2f".format(fullMedian)} " +
                "incremental_median_ms=${"%.2f".format(incMedian)} " +
                "incremental_vs_full_speedup=${"%.1f".format(speedup)}x " +
                "reused_blocks=$reusedBlockCount " +
                "inc_runs_ms=${incrementalRuns.map { "%.2f".format(it) }}"
        )
        assertTrue(
            incMedian < fullMedian,
            "Expected incremental streaming (${"%.2f".format(incMedian)} ms) to beat full parse (${"%.2f".format(fullMedian)} ms)",
        )
    }

    @Test
    fun benchmarkMarkerDenseFencedCodeBlockRemainsLinear() {
        val codeLines = List(8_000) { "x[y]: 1" }.joinToString("\n")
        val initial = "```python\n$codeLines\n```\n\nnext"
        val expected = MarkdownParser.blocks(initial, REPOSITORY)

        // Warmup.
        repeat(2) {
            StreamingMarkdownParser(REPOSITORY).parse(initial)
            MarkdownParser.blocks(initial, REPOSITORY)
        }

        val fullRuns =
            List(5) {
                val start = System.nanoTime()
                assertEquals(expected, MarkdownParser.blocks(initial, REPOSITORY))
                (System.nanoTime() - start) / 1_000_000.0
            }
        val streamFirstParseRuns =
            List(5) {
                val start = System.nanoTime()
                val stream = StreamingMarkdownParser(REPOSITORY)
                val first = stream.parse(initial)
                assertEquals(expected, first)
                val second = stream.parse("$initial tail")
                assertTrue(
                    first[0] === second[0],
                    "Expected 8,000-line code block to commit and reuse by reference",
                )
                (System.nanoTime() - start) / 1_000_000.0
            }

        val fullMedian = fullRuns.sorted()[fullRuns.size / 2]
        val streamMedian = streamFirstParseRuns.sorted()[streamFirstParseRuns.size / 2]
        println(
            "BENCHMARK_MARKER_DENSE_CODE lines=8000 " +
                "full_median_ms=${"%.2f".format(fullMedian)} " +
                "stream_first_plus_delta_median_ms=${"%.2f".format(streamMedian)}"
        )
        assertTrue(
            streamMedian < fullMedian * 5.0 + 25.0,
            "Expected linear marker-dense code scan, got stream=${"%.2f".format(streamMedian)} ms vs full=${"%.2f".format(fullMedian)} ms",
        )
    }
}
