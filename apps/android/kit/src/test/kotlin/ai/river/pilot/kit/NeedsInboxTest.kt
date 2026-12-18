package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class NeedsInboxTest {
    private val snapshot = Fixtures.snapshot()
    private val host = HostState("one", "Laptop", true, 0, snapshot)
    private val question = snapshot.items.single { it.id == "q1" }
    private val approval = snapshot.items.single { it.id == "ap1" }
    private val decision = Need("d", "decision", title = "Pick", threadId = question.threadId)

    private fun inbox(hosts: List<HostState>, needs: Map<String, NeedsList>): NeedsInbox {
        val result = NeedsInbox.of(hosts, needs)
        assertEquals(result.openCount, NeedsInbox.openCount(hosts, needs))
        assertEquals(result.openCount, result.count(NeedFilter.All))
        assertEquals(result.openCount, result.requests.map { it.id }.distinct().size)
        for (filter in NeedFilter.entries) assertEquals(
            result.filtered(filter).size,
            result.count(filter),
        )
        return result
    }

    @Test
    fun priorityOverridesDefaultsAndAgeUsesInstantsWithUnknownTimesLast() {
        val first =
            decision.copy(
                id = "urgent",
                kind = "pr_failed",
                priority = "p0",
                since = "2020-01-01T00:00:00Z",
            )
        val next =
            decision.copy(
                id = "next",
                declaredKind = "action",
                priority = "p1",
                since = "2020-01-01T00:00:00Z",
            )
        val early =
            decision.copy(id = "early", priority = "unknown", since = "2020-01-01T01:30:00+02:00")
        val late = decision.copy(id = "late", since = "2020-01-01T00:00:00Z")
        val last = decision.copy(id = "later", priority = "p3")
        val result =
            inbox(
                listOf(host),
                mapOf(host.id to NeedsList(listOf(last, late, next, early, decision, first))),
            )
        assertEquals(
            listOf("urgent", "ap1", "next", "q1", "early", "late", "d", "later"),
            result.requests.map { it.item?.id ?: it.need?.id },
        )
        assertEquals(listOf(8, 5, 1, 1, 1), NeedFilter.entries.map(result::count))
    }

    @Test
    fun requestAliasesAreScopedToHostAndThreadAndDismissalsRemainRestorable() {
        val q = question.copy(request = question.request!!.copy(id = "request"))
        val a = approval.copy(request = ItemRequest("approval-request", false))
        val other = q.copy(threadId = approval.threadId)
        val first = host.copy(snapshot = snapshot.copy(items = listOf(q, a, other, q)))
        val second = first.copy(id = "two", online = false)
        val hidden = decision.copy(questionId = "request", dismissed = true)
        val metadata =
            decision.copy(
                id = "meta",
                threadId = a.threadId,
                kind = "approval",
                itemId = "approval-request",
                priority = "p3",
            )
        val context =
            decision.copy(
                itemId = "other",
                questionId = "request",
                priority = "p0",
                context = "Two choices",
            )
        val duplicate = decision.copy(id = "request-summary", itemId = q.id, kind = "question")
        val action = decision.copy(id = "action", declaredKind = "action")
        val result =
            inbox(
                listOf(first, second, host.copy(id = "empty", snapshot = null)),
                mapOf(
                    first.id to NeedsList(listOf(hidden, metadata, action, action), total = 100),
                    second.id to
                        NeedsList(
                            listOf(duplicate, context, metadata.copy(itemId = "gone"), action)
                        ),
                    "empty" to NeedsList(listOf(action)),
                    "missing" to NeedsList(listOf(action)),
                ),
            )
        assertEquals(7, result.openCount)
        assertEquals(hidden, result.dismissed.single().need)
        assertEquals(2, result.requests.count { it.item == other })
        assertEquals(context, result.requests.single { it.item == q }.need)
        assertEquals(NeedPriority.P0, result.requests.single { it.item == q }.priority)
        assertEquals(
            NeedPriority.P3,
            result.requests.single { it.item == a && it.threadKey.host == first.id }.priority,
        )
        assertEquals(
            NeedPriority.P0,
            result.requests.single { it.item == a && it.threadKey.host == second.id }.priority,
        )
        assertEquals(2, inbox(listOf(host), emptyMap()).openCount)
    }

    @Test
    fun focusSurvivesReorderingAndSkipsRequestsThatAlsoResolved() {
        val old = listOf("a", "b", "c", "d")
        assertEquals("b", NeedsInbox.advance("b", old, old.reversed()))
        assertEquals("d", NeedsInbox.advance("b", old, listOf("x", "a", "d")))
        assertEquals("a", NeedsInbox.advance("d", old, listOf("a", "x")))
        assertNull(NeedsInbox.advance("d", old, listOf("x")))
        assertNull(NeedsInbox.advance("b", old, emptyList()))
    }
}
