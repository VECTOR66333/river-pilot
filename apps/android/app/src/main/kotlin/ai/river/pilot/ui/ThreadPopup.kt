package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.ThreadAlertChoice
import ai.river.pilot.ThreadAlerts
import ai.river.pilot.kit.ThreadKey
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp

internal enum class ThreadMenuPage {
    Actions,
    Notifications,
}

internal class ThreadNotificationOptions(
    val choice: ThreadAlertChoice,
    val enabled: Boolean,
    val choose: (ThreadAlertChoice) -> Unit,
)

internal fun ThreadAlerts.options(key: ThreadKey) =
    choice(key)?.let {
        ThreadNotificationOptions(it, enabled) { selected -> choose(key, selected) }
    }

/**
 * Resolve the paired computer's preference only while its menu is open, never for every list row.
 */
@Composable
internal fun ThreadPopup(
    page: ThreadMenuPage?,
    notifications: (() -> ThreadNotificationOptions?)?,
    navigate: (ThreadMenuPage?) -> Unit,
    actions: @Composable (ThreadAlertChoice?) -> Unit,
) {
    if (page == null) return
    val options = notifications?.invoke()
    val choosing = page == ThreadMenuPage.Notifications && options != null
    val density = LocalDensity.current
    DropdownMenu(
        expanded = true,
        onDismissRequest = { navigate(null) },
        modifier = Modifier.width(if (choosing) 288.dp else 266.dp),
        offset = DpOffset(0.dp, 6.dp),
        shape = RoundedCornerShape(20.dp),
        containerColor = RiverPilotPalette.card,
        tonalElevation = 0.dp,
        border = BorderStroke(1.dp, RiverPilotPalette.border),
        scrollState = key(choosing) { rememberScrollState() },
    ) {
        CompositionLocalProvider(LocalDensity provides density) {
            if (choosing) {
                ThreadMenuItem(
                    ThreadGlyph.Back,
                    stringResource(R.string.thread_notifications),
                    modifier = Modifier.testTag("thread-alert-back"),
                    heading = true,
                ) {
                    navigate(ThreadMenuPage.Actions)
                }
                ThreadMenuDivider()
                if (!options.enabled)
                    Text(
                        stringResource(R.string.thread_alerts_off),
                        modifier = Modifier.padding(horizontal = 20.dp, vertical = 6.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = RiverPilotPalette.muted,
                    )
                Column(Modifier.selectableGroup()) {
                    for (choice in ThreadAlertChoice.entries) {
                        ThreadMenuItem(
                            when (choice) {
                                ThreadAlertChoice.Default -> ThreadGlyph.Bell
                                ThreadAlertChoice.Always -> ThreadGlyph.Ring
                                ThreadAlertChoice.Mute -> ThreadGlyph.Mute
                            },
                            choice.label(),
                            modifier = Modifier.testTag("thread-alert-$choice"),
                            selected = options.choice == choice,
                            detail =
                                when (choice) {
                                    ThreadAlertChoice.Default ->
                                        stringResource(R.string.thread_alerts_follow)
                                    ThreadAlertChoice.Always ->
                                        stringResource(R.string.thread_alerts_turns)
                                    ThreadAlertChoice.Mute -> null
                                },
                        ) {
                            options.choose(choice)
                            navigate(null)
                        }
                    }
                }
            } else actions(options?.choice)
        }
    }
}

@Composable
private fun ThreadAlertChoice.label() =
    stringResource(
        when (this) {
            ThreadAlertChoice.Default -> R.string.thread_alerts_default
            ThreadAlertChoice.Always -> R.string.thread_alerts_always
            ThreadAlertChoice.Mute -> R.string.thread_alerts_mute
        }
    )

@Composable
internal fun ThreadMenuDivider() {
    HorizontalDivider(
        Modifier.padding(horizontal = 18.dp, vertical = 4.dp),
        color = RiverPilotPalette.border,
    )
}

@Composable
internal fun ThreadNotificationMenuItem(
    choice: ThreadAlertChoice,
    tag: String,
    onClick: () -> Unit,
) {
    ThreadMenuItem(
        ThreadGlyph.Bell,
        stringResource(R.string.thread_notifications),
        modifier = Modifier.testTag(tag),
        current = choice,
        onClick = onClick,
    )
}

@Composable
internal fun ThreadMenuItem(
    glyph: ThreadGlyph,
    label: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    destructive: Boolean = false,
    current: ThreadAlertChoice? = null,
    selected: Boolean? = null,
    detail: String? = null,
    heading: Boolean = false,
    onClick: () -> Unit,
) {
    val color =
        when {
            !enabled -> RiverPilotPalette.subtle
            destructive -> RiverPilotPalette.error
            else -> RiverPilotPalette.ink
        }
    Row(
        modifier
            .fillMaxWidth()
            .padding(horizontal = 8.dp)
            .clip(RoundedCornerShape(12.dp))
            .then(
                if (selected == true) Modifier.background(RiverPilotPalette.colors.control)
                else Modifier
            )
            .then(
                if (selected != null)
                    Modifier.selectable(selected, role = Role.RadioButton, onClick = onClick)
                else
                    Modifier.clickable(
                        enabled = enabled,
                        role = Role.Button,
                        onClickLabel =
                            if (heading) stringResource(R.string.thread_actions_back) else null,
                        onClick = onClick,
                    )
            )
            .heightIn(min = RiverPilotMetrics.touchTarget)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(glyph.image, null, Modifier.size(20.dp), tint = color)
        FlowRow(
            Modifier.weight(1f),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            itemVerticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                label,
                color = color,
                style =
                    if (heading) MaterialTheme.typography.titleMedium
                    else MaterialTheme.typography.bodyMedium,
                fontWeight =
                    if (heading || selected == true) FontWeight.Medium else FontWeight.Normal,
            )
            if (detail != null)
                Text(
                    detail,
                    Modifier.fillMaxWidth(),
                    color = RiverPilotPalette.muted,
                    style = MaterialTheme.typography.bodySmall,
                )
            if (current != null)
                Text(
                    current.label(),
                    color = RiverPilotPalette.muted,
                    style = MaterialTheme.typography.bodySmall,
                )
        }
        if (current != null) {
            Icon(ThreadGlyph.Next.image, null, Modifier.size(16.dp), tint = RiverPilotPalette.muted)
        }
        if (selected == true)
            Icon(ThreadGlyph.Check.image, null, Modifier.size(20.dp), tint = color)
    }
}

/** Outline glyphs share a 24-unit grid. Only navigation arrows mirror in RTL. */
internal enum class ThreadGlyph(private val path: String, private val mirror: Boolean = false) {
    Peek("M2 12Q12 -3 22 12Q12 27 2 12Z M15 12a3 3 0 1 1 -6 0a3 3 0 1 1 6 0"),
    Read("M22 12a10 10 0 1 1 -20 0a10 10 0 1 1 20 0 M7.5 12l3 3 6-6"),
    Unread("M21 12a9 9 0 1 1 -9-9 M21 5a2 2 0 1 1 -4 0a2 2 0 1 1 4 0"),
    Bell("M10 20q2 3 4 0M6 10a6 6 0 0 1 12 0q0 4 2 6v1H4v-1q2-2 2-6M12 2v2"),
    Ring("M10 20q2 3 4 0M6 10a6 6 0 0 1 12 0q0 4 2 6v1H4v-1q2-2 2-6M3 8Q3 4 6 2M21 8Q21 4 18 2"),
    Mute("M2 2l20 20 M6 6q-1 2-1 6l-2 5h14M10 4q8-2 8 7l1 2M10 20q2 3 4 0"),
    Rename("M4 16L16 4q2-2 4 0t0 4L8 20l-5 1zM14 6l4 4"),
    Backlog("M4 13V5h16v8M2 13h6l2 3h4l2-3h6v7H2zM12 2v9M9 8l3 3 3-3"),
    Active("M2 13h6l2 3h4l2-3h6v7H2zM12 11V2M8 6l4-4 4 4"),
    Retire("M3 3h18v5H3zM5 8v12h14V8M10 12h4"),
    Stop("M5 5h14v14H5z"),
    Next("M9 5l7 7-7 7", true),
    Back("M15 5l-7 7 7 7", true),
    Check("M4 12l5 5L20 6");

    val image by lazy {
        ImageVector.Builder(name, 24.dp, 24.dp, 24f, 24f, autoMirror = mirror)
            .addPath(
                addPathNodes(path),
                stroke = SolidColor(Color.Black),
                strokeLineWidth = 1.8f,
                strokeLineCap = StrokeCap.Round,
                strokeLineJoin = StrokeJoin.Round,
            )
            .build()
    }
}
