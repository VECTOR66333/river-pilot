package ai.river.pilot.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.offset
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties

/** Keep the decision reachable when a long message, form or list needs to scroll. */
@Composable
internal fun CompactDialog(
    onDismissRequest: () -> Unit,
    title: String? = null,
    detail: String? = null,
    text: (@Composable () -> Unit)? = null,
    actions: @Composable () -> Unit,
) {
    // Dialog creates a separate window with the system density. Keep the app's reading size.
    val density = LocalDensity.current
    Dialog(onDismissRequest, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        CompositionLocalProvider(LocalDensity provides density) {
            Surface(
                modifier =
                    // Dialog uses its measured bounds for outside taps. Exclude the side gutters.
                    Modifier.layout { measurable, constraints ->
                            val margin = RiverPilotMetrics.pageMargin.roundToPx()
                            val card =
                                measurable.measure(constraints.offset(horizontal = -2 * margin))
                            layout(card.width, card.height) { card.place(0, 0) }
                        }
                        .widthIn(max = 336.dp)
                        .fillMaxWidth(),
                shape = RoundedCornerShape(20.dp),
                color = RiverPilotPalette.card,
                contentColor = RiverPilotPalette.ink,
                border = BorderStroke(1.dp, RiverPilotPalette.border),
            ) {
                BoxWithConstraints {
                    val actionLimit = maxHeight / 2
                    Column {
                        Column(
                            Modifier.weight(1f, fill = false)
                                .verticalScroll(rememberScrollState())
                                .padding(start = 20.dp, end = 20.dp, top = 18.dp)
                        ) {
                            if (title != null) {
                                Text(
                                    title,
                                    Modifier.semantics { heading() },
                                    style = MaterialTheme.typography.titleMedium,
                                )
                            }
                            CompositionLocalProvider(
                                LocalContentColor provides RiverPilotPalette.muted
                            ) {
                                if (detail != null) {
                                    Text(
                                        detail,
                                        Modifier.padding(top = 2.dp),
                                        style = MaterialTheme.typography.bodySmall,
                                    )
                                }
                                if (text != null) {
                                    if (title != null || detail != null)
                                        Spacer(Modifier.height(9.dp))
                                    ProvideTextStyle(MaterialTheme.typography.bodyMedium, text)
                                }
                            }
                        }
                        // Wrap at button boundaries. On short screens leave room for the question,
                        // too.
                        FlowRow(
                            modifier =
                                Modifier.fillMaxWidth()
                                    .heightIn(max = actionLimit)
                                    .verticalScroll(rememberScrollState())
                                    .padding(horizontal = 14.dp, vertical = 8.dp),
                            horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.End),
                        ) {
                            actions()
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun CompactDialogField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    clearLabel: String,
    enabled: Boolean,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val focus = remember { FocusRequester() }
    RiverPilotTextField(
        value,
        onValueChange,
        placeholder,
        modifier.fillMaxWidth().focusRequester(focus),
        enabled = enabled,
        fieldStyle = FieldStyle.Dialog,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { onDone() }),
        trailingIcon =
            if (value.isEmpty()) null
            else
                ({
                    Box(
                        Modifier.size(RiverPilotMetrics.touchTarget).clip(CircleShape).clickable(
                            enabled = enabled,
                            role = Role.Button,
                        ) {
                            onValueChange("")
                            focus.requestFocus()
                        },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            Icons.Filled.Close,
                            clearLabel,
                            Modifier.size(16.dp)
                                .border(1.dp, RiverPilotPalette.muted, CircleShape)
                                .padding(2.dp),
                            tint = RiverPilotPalette.muted,
                        )
                    }
                }),
    )
    LaunchedEffect(focus) { if (enabled) focus.requestFocus() }
}

@Composable
internal fun DialogAction(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    primary: Boolean = false,
    destructive: Boolean = false,
) {
    val palette = RiverPilotPalette.colors
    val accent = if (destructive) palette.error else palette.accent
    TextButton(
        onClick = onClick,
        modifier =
            modifier
                .heightIn(min = RiverPilotMetrics.touchTarget)
                .widthIn(min = if (primary) 78.dp else RiverPilotMetrics.touchTarget),
        enabled = enabled,
        shape = CircleShape,
        colors =
            ButtonDefaults.textButtonColors(
                containerColor = if (primary) accent else Color.Transparent,
                contentColor =
                    if (primary) palette.canvas else if (destructive) accent else palette.muted,
                disabledContainerColor = if (primary) palette.inset else Color.Transparent,
                disabledContentColor = palette.subtle,
            ),
        contentPadding = PaddingValues(horizontal = if (primary) 20.dp else 14.dp, vertical = 9.dp),
    ) {
        Text(label, style = MaterialTheme.typography.labelLarge, textAlign = TextAlign.Center)
    }
}
