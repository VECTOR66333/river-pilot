package ai.river.pilot.ui

import ai.river.pilot.ThreadAlertChoice
import android.os.Build
import android.view.WindowManager
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.isSpecified
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import kotlin.math.roundToInt

internal data class HoldOverlayAnchor(val position: Offset, val width: Int)

internal data class HoldOverlayLayout(val previewOffsetPx: Float, val menuTopPx: Float)

internal fun calculateHoldOverlayLayout(
    previewTopPx: Float,
    previewHeightPx: Float,
    menuHeightPx: Float,
    viewportHeightPx: Float,
    safeTopPx: Float,
    safeBottomPx: Float,
    edgePaddingPx: Float,
    previewMenuGapPx: Float,
    previewLiftPx: Float,
): HoldOverlayLayout {
    val minTop = safeTopPx + edgePaddingPx
    val space = previewHeightPx + previewMenuGapPx
    val maxTop = viewportHeightPx - safeBottomPx - edgePaddingPx - menuHeightPx - space
    val top = (previewTopPx - previewLiftPx).coerceIn(minTop, maxTop.coerceAtLeast(minTop))
    return HoldOverlayLayout(top - previewTopPx, top + space)
}

internal fun Modifier.captureHoldAnchor(onAnchor: (HoldOverlayAnchor) -> Unit): Modifier =
    onGloballyPositioned { coordinates ->
        val position = coordinates.positionOnScreen()
        if (position.isSpecified && coordinates.size.width > 0) {
            onAnchor(HoldOverlayAnchor(position, coordinates.size.width))
        }
    }

/**
 * The dialog measures both surfaces together. A resize or a page change can move the menu, but
 * never gates its visibility on a second measurement or animation.
 */
@Composable
internal fun ThreadHoldOverlay(
    overlayKey: Any,
    page: ThreadMenuPage?,
    anchor: HoldOverlayAnchor?,
    notifications: (() -> ThreadNotificationOptions?)? = null,
    navigate: (ThreadMenuPage?) -> Unit,
    previewFill: Color = RiverPilotPalette.card,
    previewBorder: Color = RiverPilotPalette.border,
    preview: @Composable () -> Unit,
    actions: @Composable (choice: ThreadAlertChoice?, runAndDismiss: (() -> Unit) -> Unit) -> Unit,
) {
    if (page == null) return
    val options = notifications?.invoke()
    val choosing = page == ThreadMenuPage.Notifications && options != null
    var closing by remember(overlayKey) { mutableStateOf(false) }
    val progress = remember(overlayKey) { Animatable(0f) }
    LaunchedEffect(overlayKey, closing) {
        if (closing) {
            progress.animateTo(0f, tween(160))
            navigate(null)
        } else progress.animateTo(1f, tween(240))
    }
    val runAndDismiss: (() -> Unit) -> Unit = { action ->
        if (!closing) {
            closing = true
            navigate(null)
            action()
        }
    }
    val density = LocalDensity.current
    Dialog(
        onDismissRequest = { closing = true },
        properties =
            DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        BlurBehindDialogWindow(progress.value)
        CompositionLocalProvider(LocalDensity provides density) {
            Box(Modifier.fillMaxSize().testTag("thread-hold-overlay")) {
                Box(
                    Modifier.fillMaxSize()
                        .testTag("thread-hold-scrim")
                        .background(Color.Black.copy(alpha = 0.22f * progress.value))
                        .clickable(interactionSource = null, indication = null) { closing = true }
                )
                Layout(
                    modifier = Modifier.fillMaxSize().safeDrawingPadding().padding(14.dp),
                    content = {
                        if (anchor != null) {
                            Surface(
                                modifier =
                                    Modifier.width(
                                            with(LocalDensity.current) { anchor.width.toDp() }
                                        )
                                        .graphicsLayer {
                                            scaleX = 1f + 0.015f * progress.value
                                            scaleY = scaleX
                                        }
                                        .testTag("thread-hold-preview"),
                                shape = RoundedCornerShape(14.dp),
                                color = previewFill,
                                contentColor = RiverPilotPalette.primaryText,
                                border = BorderStroke(0.5.dp, previewBorder),
                                shadowElevation = 12.dp * progress.value,
                            ) {
                                Box(Modifier.clearAndSetSemantics {}) { preview() }
                            }
                        }
                        key(choosing) {
                            PilotMenuSurface(
                                modifier =
                                    Modifier.width(if (choosing) 288.dp else 266.dp)
                                        .graphicsLayer {
                                            scaleX = 0.96f + 0.04f * progress.value
                                            scaleY = scaleX
                                            transformOrigin = TransformOrigin(0.5f, 0f)
                                            alpha = if (closing) progress.value else 1f
                                        }
                                        .testTag("thread-hold-menu")
                            ) {
                                ThreadMenuBody(
                                    choosing = choosing,
                                    options = options,
                                    navigate = navigate,
                                    onDismissAction = runAndDismiss,
                                    actions = { choice -> actions(choice, runAndDismiss) },
                                )
                            }
                        }
                    },
                ) { children, constraints ->
                    val width = constraints.maxWidth
                    val height = constraints.maxHeight
                    val gap = if (anchor == null) 0 else 10.dp.roundToPx()
                    // Keep at least one action reachable even for very tall previews in landscape.
                    val previewLimit = (height - gap - 64.dp.roundToPx()).coerceAtLeast(0)
                    val row =
                        if (anchor == null) null
                        else
                            children
                                .first()
                                .measure(Constraints(maxWidth = width, maxHeight = previewLimit))
                    val space = (row?.height ?: 0) + gap
                    val menu =
                        children
                            .last()
                            .measure(
                                Constraints(
                                    maxWidth = width,
                                    maxHeight = (height - space).coerceAtLeast(0),
                                )
                            )
                    layout(width, height) {
                        val origin = coordinates?.positionOnScreen() ?: Offset.Zero
                        val source = anchor?.position?.minus(origin)
                        if (row == null || source == null || !source.isSpecified) {
                            menu.place((width - menu.width) / 2, (height - menu.height) / 2)
                        } else {
                            val x = source.x.roundToInt().coerceIn(0, width - row.width)
                            val start = source.y.coerceIn(0f, (height - row.height).toFloat())
                            // The parent already excludes system insets and edge padding.
                            val target =
                                calculateHoldOverlayLayout(
                                    start,
                                    row.height.toFloat(),
                                    menu.height.toFloat(),
                                    height.toFloat(),
                                    0f,
                                    0f,
                                    0f,
                                    gap.toFloat(),
                                    4.dp.toPx(),
                                )
                            row.place(
                                x,
                                (start + target.previewOffsetPx * progress.value).roundToInt(),
                            )
                            menu.place(
                                x.coerceAtMost(width - menu.width),
                                target.menuTopPx.roundToInt(),
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun BlurBehindDialogWindow(progress: Float) {
    val window = (LocalView.current.parent as? DialogWindowProvider)?.window ?: return
    DisposableEffect(window) {
        window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            window.addFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
        }
        onDispose {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                window.clearFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
            }
        }
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        SideEffect {
            val radius = (28 * progress).roundToInt()
            if (window.attributes.blurBehindRadius != radius) {
                window.attributes = window.attributes.apply { blurBehindRadius = radius }
            }
        }
    }
}
