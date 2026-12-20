package ai.river.pilot.ui

import ai.river.pilot.AppTab
import ai.river.pilot.R
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

private val bottomGap = 8.dp
private val pillInset = 5.dp
private val tabWidth = 52.dp
private val tabHeight = 44.dp
private val dockHeight = tabHeight + pillInset * 2
internal val floatingDockClearance = bottomGap + dockHeight + 8.dp

@Composable
internal fun FloatingDock(tab: AppTab, waitingCount: Int, onTab: (AppTab) -> Unit, onNewMessage: () -> Unit, modifier: Modifier = Modifier, unreadBriefs: Int = 0) {
    val colors = MaterialTheme.colorScheme
    val outline = BorderStroke(0.5.dp, colors.outlineVariant)
    Row(
        modifier.padding(horizontal = 12.dp).padding(bottom = bottomGap),
        horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        Surface(
            modifier = Modifier.testTag("floating-navigation"),
            shape = CircleShape, color = colors.surface, border = outline, shadowElevation = 1.dp,
        ) {
            Row(Modifier.selectableGroup().padding(pillInset), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                for (entry in AppTab.entries) {
                    val selected = entry == tab
                    val waiting = entry == AppTab.Threads && waitingCount > 0
                    val unread = entry == AppTab.Docs && unreadBriefs > 0
                    val badgeLabel = when {
                        waiting -> pluralStringResource(R.plurals.threads_waiting, waitingCount, waitingCount)
                        unread -> pluralStringResource(R.plurals.docs_unread_briefs, unreadBriefs, unreadBriefs)
                        else -> null
                    }
                    Box(
                        Modifier.size(tabWidth, tabHeight).clip(CircleShape)
                            .background(if (selected) colors.secondaryContainer else Color.Transparent)
                            .selectable(selected, role = Role.Tab, onClick = { onTab(entry) })
                            .testTag("tab-${entry.name}").semantics { if (badgeLabel != null) stateDescription = badgeLabel },
                        contentAlignment = Alignment.Center,
                    ) {
                        val tint = if (selected) colors.onSecondaryContainer else colors.onSurfaceVariant
                        val iconSize = Modifier.size(21.dp)
                        when (entry) {
                            AppTab.Threads -> Icon(
                                painterResource(if (selected) R.drawable.ic_threads_filled else R.drawable.ic_threads),
                                stringResource(entry.titleResource), iconSize, tint = tint,
                            )
                            AppTab.Docs -> Icon(
                                painterResource(if (selected) R.drawable.ic_docs_filled else R.drawable.ic_docs),
                                stringResource(entry.titleResource), iconSize, tint = tint,
                            )
                            AppTab.PullRequests -> Icon(painterResource(R.drawable.ic_pull_request), stringResource(entry.titleResource), iconSize, tint = tint)
                            AppTab.Search -> Icon(Icons.Filled.Search, stringResource(entry.titleResource), iconSize, tint = tint)
                        }
                        if (unread) {
                            Spacer(
                                Modifier.align(Alignment.TopEnd)
                                    .offset(x = (-13).dp, y = 7.dp)
                                    .size(8.dp)
                                    .background(RiverPilotPalette.unread, CircleShape)
                                    .testTag("docs-unread"),
                            )
                        }
                        if (waiting) {
                            Box(
                                Modifier.align(Alignment.TopEnd)
                                    .offset(x = (-8).dp, y = 3.dp)
                                    .clearAndSetSemantics {}
                                    .defaultMinSize(minWidth = 18.dp, minHeight = 18.dp)
                                    .background(RiverPilotPalette.needsYou, CircleShape)
                                    .padding(horizontal = 5.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    waitingCount.toString(),
                                    style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"),
                                    fontWeight = FontWeight.Bold,
                                    color = RiverPilotPalette.needsYouInk,
                                    maxLines = 1,
                                )
                            }
                        }
                    }
                }
            }
        }
        Surface(onClick = onNewMessage, modifier = Modifier.size(dockHeight).testTag("new-message"), shape = CircleShape,
            color = colors.surface, contentColor = colors.onSurface, border = outline, shadowElevation = 1.dp) {
            Box(contentAlignment = Alignment.Center) { Icon(Icons.Filled.Add, stringResource(R.string.dock_new_message), Modifier.size(22.dp)) }
        }
    }
}
