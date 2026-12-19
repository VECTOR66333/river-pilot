package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.PlanSummary
import ai.river.pilot.kit.PullRequestBadge
import ai.river.pilot.kit.badges
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.automirrored.filled.List
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp

internal fun activePlan(thread: String, plans: List<PlanSummary>): PlanSummary? =
    plans
        .asSequence()
        .filter {
            it.threadId == thread &&
                it.id.isNotBlank() &&
                it.state != "completed" &&
                it.state != "done" &&
                it.tasks?.let { tasks -> tasks.total > 0 && tasks.done in 0..tasks.total } == true
        }
        .maxByOrNull { it.at.orEmpty() }

@Composable
internal fun ThreadChips(
    plan: PlanSummary?,
    pr: DashboardPR?,
    openPlan: (String) -> Unit,
    openPr: (() -> Unit)?,
) {
    if (plan == null && pr == null) return
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        val tasks = plan?.tasks
        if (tasks != null) {
            val description =
                pluralStringResource(
                    R.plurals.chat_plan_progress,
                    tasks.total,
                    plan.title,
                    tasks.done,
                    tasks.total,
                )
            Box(
                Modifier.widthIn(max = 128.dp)
                    .clip(CircleShape)
                    .clickable(
                        role = Role.Button,
                        onClickLabel = stringResource(R.string.chat_open_plan),
                    ) {
                        openPlan(plan.id)
                    }
                    .heightIn(min = RiverPilotMetrics.touchTarget)
                    .semantics { contentDescription = description }
                    .testTag("thread-plan-chip"),
                contentAlignment = Alignment.Center,
            ) {
                Row(
                    Modifier.heightIn(min = 34.dp)
                        .border(1.dp, RiverPilotPalette.border, CircleShape)
                        .padding(horizontal = 10.dp, vertical = 2.dp)
                        .clearAndSetSemantics {},
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(
                        Icons.AutoMirrored.Filled.List,
                        null,
                        Modifier.size(16.dp),
                        tint = RiverPilotPalette.muted,
                    )
                    Text(
                        "${tasks.done}/${tasks.total}",
                        style = MaterialTheme.typography.labelLarge,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
        if (pr != null) ThreadPullRequestStrip(pr, openPr)
    }
}

@Composable
internal fun ThreadPullRequestStrip(pr: DashboardPR, open: (() -> Unit)?) {
    val number = pr.number?.let { stringResource(R.string.conversation_pr_number, it) }
    val pullRequest = stringResource(R.string.conversation_pr_title)
    val badges = pr.badges
    val description =
        (listOfNotNull(
                listOfNotNull(pullRequest, number).joinToString(" "),
                pr.title.takeIf { it.isNotBlank() },
            ) + badges.map { it.label })
            .joinToString(", ")
    val action =
        if (open == null) Modifier
        else
            Modifier.clickable(
                role = Role.Button,
                onClickLabel = stringResource(R.string.conversation_open_pr),
                onClick = open,
            )
    Box(
        Modifier.clip(CircleShape)
            .then(action)
            .heightIn(min = RiverPilotMetrics.touchTarget)
            .semantics { contentDescription = description }
            .testTag("thread-pr"),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            Modifier.heightIn(min = 34.dp)
                .border(1.dp, RiverPilotPalette.border, CircleShape)
                .padding(horizontal = 12.dp, vertical = 2.dp)
                .clearAndSetSemantics {},
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                painterResource(R.drawable.ic_pull_request),
                null,
                Modifier.size(16.dp),
                tint =
                    if (badges.any { it.tone == PullRequestBadge.Tone.Bad }) RiverPilotPalette.error
                    else RiverPilotPalette.muted,
            )
            Text(
                number ?: pullRequest,
                style = MaterialTheme.typography.labelLarge,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                color = RiverPilotPalette.primaryText,
            )
            FittingBadges(badges, Modifier.weight(1f, fill = false))
            if (open != null)
                Icon(
                    Icons.AutoMirrored.Filled.KeyboardArrowRight,
                    null,
                    Modifier.size(16.dp),
                    tint = RiverPilotPalette.subtle,
                )
        }
    }
}

/** Show whole pills in status order. The strip's accessible label includes every status. */
@Composable
private fun FittingBadges(badges: List<PullRequestBadge>, modifier: Modifier) {
    if (badges.isEmpty()) return
    val dot =
        when {
            badges.any { it.tone == PullRequestBadge.Tone.Bad } -> RiverPilotPalette.error
            PullRequestBadge.Pending in badges -> RiverPilotPalette.unread
            PullRequestBadge.Passing in badges -> RiverPilotPalette.success
            else -> RiverPilotPalette.muted
        }
    Layout(
        modifier = modifier,
        content = {
            Box(Modifier.size(8.dp).background(dot, CircleShape).testTag("thread-pr-dot"))
            for (badge in badges) BadgePill(badge)
        },
    ) { children, constraints ->
        val spacing = 6.dp.roundToPx()
        val pills =
            children.drop(1).map { it.measure(Constraints(maxHeight = constraints.maxHeight)) }
        var used = 0
        val shown = buildList {
            for (pill in pills) {
                val width = pill.width + if (isEmpty()) 0 else spacing
                if (used + width > constraints.maxWidth) break
                add(pill)
                used += width
            }
            // A short Draft badge can fit even when the checks beside it cannot.
            if (
                isEmpty() ||
                    (size == 1 && badges.first() == PullRequestBadge.Draft && pills.size > 1)
            ) {
                val mark = children.first().measure(constraints)
                if (isNotEmpty() && used + spacing + mark.width > constraints.maxWidth) {
                    clear()
                    used = 0
                }
                used += mark.width + if (isEmpty()) 0 else spacing
                add(mark)
            }
        }
        val height = shown.maxOf { it.height }
        layout(used, height) {
            var x = 0
            for (pill in shown) {
                pill.placeRelative(x, (height - pill.height) / 2)
                x += pill.width + spacing
            }
        }
    }
}
