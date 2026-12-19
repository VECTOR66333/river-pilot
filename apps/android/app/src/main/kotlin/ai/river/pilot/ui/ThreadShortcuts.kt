package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.HostedPR
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.stage
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.Badge
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

internal fun latestThreadPRs(rows: List<HostedPR>): Map<ThreadKey, DashboardPR> =
    rows
        .groupBy { it.threadKey }
        .mapValues { (_, copies) -> copies.maxBy { it.pr.lastCheckedAt.orEmpty() }.pr }

@Composable
internal fun ThreadBadges(pr: DashboardPR?, waiting: Int, time: String? = null) {
    if (time == null && pr == null && waiting <= 0) return
    // Share one trailing column so badges don't take the title's space on narrow screens.
    Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        if (time != null)
            Text(
                time,
                style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                color = RiverPilotPalette.subtle,
                maxLines = 1,
            )
        if (pr == null && waiting <= 0) return@Column
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            if (pr != null) {
                val tint = pr.stage.tint
                Icon(
                    painterResource(R.drawable.ic_pull_request),
                    null,
                    Modifier.size(16.dp).testTag("thread-pr"),
                    tint,
                )
                Spacer(Modifier.size(6.dp).background(tint, CircleShape))
            }
            if (waiting > 0) {
                Badge(
                    Modifier.clearAndSetSemantics {},
                    containerColor = RiverPilotPalette.needsYou,
                    contentColor = RiverPilotPalette.needsYouInk,
                ) {
                    Text(waiting.toString(), maxLines = 1)
                }
            }
        }
    }
}

@Composable
internal fun ChiefGlyph(modifier: Modifier) {
    Icon(painterResource(R.drawable.ic_chief), null, modifier, tint = RiverPilotPalette.ink)
}

@Composable
internal fun ChiefButton(unread: Boolean, onClick: () -> Unit) {
    val label = stringResource(R.string.sidebar_chief)
    val state = stringResource(R.string.sidebar_unread)
    IconButton(
        onClick,
        Modifier.size(RiverPilotMetrics.touchTarget).testTag("chief-card").semantics {
            contentDescription = label
            if (unread) stateDescription = state
        },
    ) {
        Box(
            Modifier.size(34.dp).background(RiverPilotPalette.card, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            ChiefGlyph(Modifier.size(21.dp))
            if (unread)
                Spacer(
                    Modifier.align(Alignment.TopEnd)
                        .size(9.dp)
                        .background(RiverPilotPalette.unread, CircleShape)
                )
        }
    }
}

@Composable
internal fun RequestPill(count: Int, onClick: () -> Unit) {
    val label = stringResource(R.string.inbox_title)
    Surface(
        onClick,
        modifier =
            Modifier.testTag("needs-inbox-open").semantics {
                contentDescription = label
                stateDescription = count.toString()
            },
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(.5.dp, MaterialTheme.colorScheme.outlineVariant),
        shadowElevation = 1.dp,
    ) {
        Row(
            Modifier.heightIn(min = 36.dp).padding(horizontal = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(7.dp),
        ) {
            Spacer(Modifier.size(8.dp).background(RiverPilotPalette.needsYou, CircleShape))
            Text(
                pluralStringResource(R.plurals.sidebar_requests, count, count),
                style = MaterialTheme.typography.labelLarge,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Icon(
                Icons.Filled.KeyboardArrowUp,
                null,
                Modifier.size(16.dp),
                tint = RiverPilotPalette.muted,
            )
        }
    }
}
