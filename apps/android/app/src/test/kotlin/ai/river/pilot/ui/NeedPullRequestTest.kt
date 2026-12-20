package ai.river.pilot.ui

import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.Need
import ai.river.pilot.kit.NeedCard
import ai.river.pilot.kit.NeedPR
import ai.river.pilot.kit.PullRequestCheck
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NeedPullRequestTest {
    private val url = "https://github.com/example/mobile/pull/19"
    private val summary = NeedPR(url = url, number = 19, readyToMerge = true)
    private val need =
        Need(
            id = "decision",
            kind = "pr_approval",
            title = "Review",
            url = url,
            threadId = "owner",
            pr = summary,
        )
    private val card = NeedCard("computer", "Laptop", need)
    private val pr =
        DashboardPR(
            id = "pr",
            url = url,
            number = 19,
            threadId = "owner",
            threadTitle = "Shipping",
            title = "Update",
            state = "open",
            checks = "passed",
            autoMerge = false,
        )
    private val row = HostedPR("computer", pr)

    @Test
    fun identityUsesCanonicalUrlNumberAndOwnerRatherThanReporter() {
        assertTrue(card.matches(row.copy(hostId = "other", pr = pr.copy(threadHost = "computer"))))
        assertFalse(card.matches(row.copy(hostId = "other")))
        assertFalse(card.matches(row.copy(pr = pr.copy(threadId = "other"))))
        assertFalse(card.matches(row.copy(pr = pr.copy(number = 18))))
        assertFalse(card.matches(row.copy(pr = pr.copy(url = url.replace("mobile", "server")))))
        assertFalse(card.copy(need = need.copy(url = url + "0")).matches(row))
        assertFalse(card.copy(need = need.copy(pr = summary.copy(number = 18))).matches(row))
    }

    @Test
    fun shortcutRequiresHostReadinessAndNoContradictingDashboardObservation() {
        assertTrue(card.readyToMerge(row))
        for (update in
            listOf(
                need.copy(dismissed = true),
                need.copy(kind = "pr_pending"),
                need.copy(pr = null),
                need.copy(pr = summary.copy(readyToMerge = false)),
                need.copy(pr = summary.copy(isDraft = true)),
            )) {
            assertFalse(card.copy(need = update).readyToMerge(row))
        }
        val pending = PullRequestCheck("CI", "pending", required = true)
        for (update in
            listOf(
                pr.copy(number = null),
                pr.copy(title = " "),
                pr.copy(autoMerge = true),
                pr.copy(mergeQueue = "queued"),
                pr.copy(isDraft = true),
                pr.copy(state = "closed"),
                pr.copy(checks = null),
                pr.copy(checkUnavailable = true),
                pr.copy(mergeable = "CONFLICTING"),
                pr.copy(checks = "pending"),
                pr.copy(reviewDecision = "CHANGES_REQUESTED"),
                pr.copy(checkDetails = listOf(pending)),
                pr.copy(checkDetails = listOf(pending.copy(state = "failed", required = false))),
            )) {
            assertFalse(card.readyToMerge(row.copy(pr = update)))
        }
        val checks =
            listOf(
                pending.copy(state = "passed"),
                PullRequestCheck("optional", "failed", required = false),
            )
        assertTrue(card.readyToMerge(row.copy(pr = pr.copy(checkDetails = checks))))
    }
}
