package ai.river.pilot.ui

import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalBottomSheetProperties
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableIntState
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LocalLifecycleOwner

// Nested sheets live in separate windows. Keep the root pairing prompt above all of them.
internal val LocalSheetCount = staticCompositionLocalOf<MutableIntState?> { null }

/** The caller owns scrolling and any nested navigation. Never put a lazy list in a scroll view. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PilotSheet(
    onDismiss: () -> Unit,
    expandable: Boolean = false,
    locked: Boolean = false,
    dismissOnBack: Boolean = true,
    fillViewport: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    LocalSheetCount.current?.let { count ->
        DisposableEffect(count) {
            count.intValue++
            onDispose { count.intValue-- }
        }
    }
    val owner = LocalLifecycleOwner.current
    val density = LocalDensity.current
    val height = LocalWindowInfo.current.containerSize.height
    val medium =
        expandable && height >= with(density) { (640.dp * fontScale.coerceAtLeast(1f)).roundToPx() }
    val states =
        if (medium) setOf(SheetValue.Hidden, SheetValue.PartiallyExpanded, SheetValue.Expanded)
        else setOf(SheetValue.Hidden, SheetValue.Expanded)
    val state = rememberBottomSheetState(SheetValue.Hidden, states)
    ModalBottomSheet(
        onDismissRequest = { if (!locked) onDismiss() },
        sheetState = state,
        sheetGesturesEnabled = !locked,
        properties =
            ModalBottomSheetProperties(
                shouldDismissOnBackPress = !locked && dismissOnBack,
                shouldDismissOnClickOutside = !locked,
            ),
        shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
        containerColor = RiverPilotPalette.page,
        contentColor = RiverPilotPalette.ink,
    ) {
        val keyboard = WindowInsets.ime.getBottom(density) > 0
        LaunchedEffect(keyboard, state.currentValue) {
            if (keyboard && state.currentValue == SheetValue.PartiallyExpanded) state.expand()
        }
        CompositionLocalProvider(
            LocalDensity provides density,
            LocalLifecycleOwner provides owner,
        ) {
            if (medium && fillViewport) {
                // Material translates the whole sheet. Keep its anchors stable, but measure
                // reverse lists and pinned actions against the portion above the bottom edge.
                Column(
                    Modifier.layout { measurable, constraints ->
                        val full = constraints.maxHeight
                        val offset =
                            if (state.hasExpandedState) state.requireOffset().toInt() else 0
                        val visible = (full - offset).coerceIn(0, full)
                        val body =
                            measurable.measure(constraints.copy(minHeight = 0, maxHeight = visible))
                        layout(body.width, full) { body.place(0, 0) }
                    },
                    content = content,
                )
            } else content()
        }
    }
}

@Composable
internal fun SheetHeader(
    title: String,
    onNavigate: () -> Unit,
    modifier: Modifier = Modifier,
    label: String = "Close",
    enabled: Boolean = true,
    navigationModifier: Modifier = Modifier,
    titleModifier: Modifier = Modifier,
    trailing: (@Composable () -> Unit)? = null,
) {
    BoxWithConstraints(modifier.fillMaxWidth().padding(horizontal = 4.dp)) {
        val side =
            (84.dp * LocalDensity.current.fontScale).coerceIn(
                76.dp,
                (maxWidth / 3).coerceAtLeast(76.dp),
            )
        val stacked = maxWidth - side * 2 < 112.dp * LocalDensity.current.fontScale
        val titleText: @Composable (Modifier) -> Unit = { layout ->
            Text(
                title,
                layout.then(titleModifier).semantics { heading() },
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Column {
            Row(
                Modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.topBarHeight),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(
                    onClick = onNavigate,
                    enabled = enabled,
                    contentPadding = PaddingValues(horizontal = 4.dp),
                    modifier =
                        navigationModifier.width(side).heightIn(min = RiverPilotMetrics.touchTarget),
                ) {
                    Text(label, textAlign = TextAlign.Center)
                }
                if (stacked) Spacer(Modifier.weight(1f)) else titleText(Modifier.weight(1f))
                if (trailing == null) Spacer(Modifier.width(side))
                else
                    androidx.compose.foundation.layout.Box(
                        Modifier.width(side),
                        contentAlignment = Alignment.Center,
                    ) {
                        trailing()
                    }
            }
            if (stacked) titleText(Modifier.fillMaxWidth().padding(horizontal = 8.dp))
        }
    }
}

@Composable
internal fun SheetAction(
    label: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget),
    ) {
        Text(label, textAlign = TextAlign.Center)
    }
}

internal fun groupShape(first: Boolean, last: Boolean): Shape {
    val top = if (first) 16.dp else 0.dp
    val bottom = if (last) 16.dp else 0.dp
    return RoundedCornerShape(top, top, bottom, bottom)
}

@Composable
internal fun SheetGroup(
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(
        modifier.fillMaxWidth(),
        shape = RoundedCornerShape(16.dp),
        color = RiverPilotPalette.card,
        contentColor = RiverPilotPalette.ink,
    ) {
        Column(content = content)
    }
}
