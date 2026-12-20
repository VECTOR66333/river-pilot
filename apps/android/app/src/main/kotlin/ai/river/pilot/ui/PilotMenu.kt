package ai.river.pilot.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.FastOutLinearInEasing
import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties

/** Place the menu below its trigger, or above it when that leaves more room. */
internal data class MenuPosition(
    val gap: Int,
    val margin: Int,
    val insets: IntRect,
    val onOrigin: (TransformOrigin) -> Unit = {},
) : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset {
        val right = windowSize.width - insets.right - popupContentSize.width
        val bottom = windowSize.height - insets.bottom - popupContentSize.height
        val start = anchorBounds.left - margin
        val end = anchorBounds.right + margin - popupContentSize.width
        val x =
            if (layoutDirection == LayoutDirection.Ltr) {
                if (start <= right) start else end
            } else if (end >= insets.left) end else start
        val below = anchorBounds.bottom + gap - margin
        val above = anchorBounds.top - gap + margin - popupContentSize.height
        val y =
            when {
                below <= bottom -> below
                above >= insets.top -> above
                below - bottom <= insets.top - above -> bottom
                else -> insets.top
            }
        val offset =
            IntOffset(
                x.coerceIn(insets.left, maxOf(insets.left, right)),
                y.coerceIn(insets.top, maxOf(insets.top, bottom)),
            )
        // Project the button center onto the final card, excluding the shadow padding.
        // A tall menu may overlap the anchor instead of fitting above or below it.
        val center = anchorBounds.center - offset
        fun fraction(point: Int, size: Int) =
            ((point - margin).toFloat() / (size - 2 * margin).coerceAtLeast(1)).coerceIn(0f, 1f)
        onOrigin(
            TransformOrigin(
                fraction(center.x, popupContentSize.width),
                fraction(center.y, popupContentSize.height),
            )
        )
        return offset
    }
}

private class MenuPage(val width: Dp, val key: Any?, val content: @Composable () -> Unit)

@Composable
internal fun PilotMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    width: Dp = 266.dp,
    page: Any? = null,
    content: @Composable () -> Unit,
) {
    // Keep the last page (including its width) during exit, even if the caller
    // already cleared its submenu state. Actions still run on the tap, not after exit.
    var lastPage by remember { mutableStateOf<MenuPage?>(null) }
    val shown = if (expanded) MenuPage(width, page, content) else lastPage ?: return
    if (expanded) SideEffect { lastPage = shown }
    val reveal = remember { Animatable(0f) }
    LaunchedEffect(expanded) {
        if (expanded) {
            reveal.animateTo(1f, tween(durationMillis = 230, easing = LinearOutSlowInEasing))
        } else {
            reveal.animateTo(0f, tween(durationMillis = 180, easing = FastOutLinearInEasing))
            lastPage = null
        }
    }
    val density = LocalDensity.current
    val direction = LocalLayoutDirection.current
    val window = LocalWindowInfo.current.containerSize
    val safe = WindowInsets.safeDrawing
    // The popup window clips its children, so leave room inside it for the shadow.
    val margin = 12.dp
    val insets =
        IntRect(
            safe.getLeft(density, direction),
            safe.getTop(density),
            safe.getRight(density, direction),
            safe.getBottom(density),
        )
    val maxWidth =
        with(density) { (window.width - insets.left - insets.right).coerceAtLeast(0).toDp() }
    val maxHeight =
        with(density) { (window.height - insets.top - insets.bottom).coerceAtLeast(0).toDp() }
    val origin = remember { mutableStateOf(TransformOrigin.Center) }
    val position =
        remember(density, insets) {
            with(density) {
                MenuPosition(6.dp.roundToPx(), margin.roundToPx(), insets) { origin.value = it }
            }
        }
    Popup(
        popupPositionProvider = position,
        onDismissRequest = { if (expanded) onDismissRequest() },
        properties = PopupProperties(focusable = expanded),
    ) {
        CompositionLocalProvider(LocalDensity provides density) {
            Box(
                Modifier.widthIn(max = maxWidth)
                    .heightIn(max = maxHeight)
                    .pointerInput(expanded, onDismissRequest) {
                        if (expanded) detectTapGestures { onDismissRequest() }
                    }
                    .then(if (expanded) Modifier else Modifier.clearAndSetSemantics {})
                    .padding(margin)
            ) {
                // A submenu resets its scroll position, not the window's entrance animation.
                key(shown.key) {
                    PilotMenuSurface(
                        modifier.width(shown.width).graphicsLayer {
                            transformOrigin = origin.value
                            scaleX = 0.16f + 0.84f * reveal.value
                            scaleY = scaleX
                            alpha = (reveal.value * 1.8f).coerceAtMost(1f)
                        },
                        shown.content,
                    )
                }
                if (!expanded)
                    Box(Modifier.matchParentSize().pointerInput(Unit) { detectTapGestures {} })
            }
        }
    }
}

@Composable
internal fun PilotMenuSurface(modifier: Modifier, content: @Composable () -> Unit) {
    Surface(
        modifier = modifier,
        shape = RoundedCornerShape(20.dp),
        color = RiverPilotPalette.card,
        contentColor = RiverPilotPalette.ink,
        border = BorderStroke(0.5.dp, RiverPilotPalette.border),
        shadowElevation = 6.dp,
    ) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = 6.dp)) {
            content()
        }
    }
}
