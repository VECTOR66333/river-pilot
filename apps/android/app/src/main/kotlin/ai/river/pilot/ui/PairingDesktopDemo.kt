package ai.river.pilot.ui

import android.os.Build
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * One moment of the toy desktop's loop: the pointer travels to a control, presses it, and the toy
 * window answers, until it shows the code.
 */
internal enum class PairingDemoBeat(
    val pauseMillis: Long,
    val step: Int,
    val pointerX: Float,
    val pointerY: Float,
) {
    Start(pauseMillis = 900L, step = 1, pointerX = 150f, pointerY = 250f),
    ToPhones(pauseMillis = 900L, step = 1, pointerX = 306f, pointerY = 23f),
    Phones(pauseMillis = 1300L, step = 1, pointerX = 306f, pointerY = 23f),
    ToPair(pauseMillis = 900L, step = 2, pointerX = 262f, pointerY = 188f),
    Pair(pauseMillis = 450L, step = 2, pointerX = 262f, pointerY = 188f),
    Code(pauseMillis = 2600L, step = 2, pointerX = 262f, pointerY = 188f);

    val next: PairingDemoBeat
        get() = entries[(ordinal + 1) % entries.size]

    val phonesOpen: Boolean
        get() = ordinal >= Phones.ordinal

    val pressing: Boolean
        get() = this == Phones || this == Pair
}

private object ToyDesktopInk {
    val text = Color(0xFF262626)
    val muted = Color(0xFF595C57)
    val canvas = Color(0xFFFAFAFA)
    val panel = Color(0xFFF5F5F3)
    val selected = Color(0xFFE5E5E1)
    val border = Color(0xFFDCDED9)
    val accent = Color(0xFF303030)
}

private const val TOY_CANVAS_WIDTH_DP = 369f
private const val TOY_CANVAS_HEIGHT_DP = 372f

/**
 * River Pilot's window on the computer, drawn as a toy that runs off the screen's start edge, as
 * large as the room it is given: its top-right corner, where the phone button opens the Phones
 * popover. A pointer clicks what the user has to; or it asks, as the computer does, about this
 * phone. Decorative: the words beside it say the same.
 */
@Composable
internal fun PairingDesktopDemo(
    beat: PairingDemoBeat,
    modifier: Modifier = Modifier,
    asking: String? = null,
) {
    val currentDensity = LocalDensity.current
    // A drawing: its labels keep their place whatever the user's text size.
    CompositionLocalProvider(
        LocalDensity provides Density(currentDensity.density, fontScale = 1f)
    ) {
        BoxWithConstraints(
            modifier.fillMaxSize().testTag("pairing-desktop-demo").clearAndSetSemantics {},
            contentAlignment = Alignment.TopEnd,
        ) {
            // Skip the decorative drawing when the stage has too little room (e.g. short
            // landscape).
            if (maxHeight < 64.dp || maxWidth < 80.dp) return@BoxWithConstraints
            val scale =
                minOf(maxWidth.value / TOY_CANVAS_WIDTH_DP, maxHeight.value / TOY_CANVAS_HEIGHT_DP)
                    .coerceIn(0.15f, 2f)
            // Extend past the start edge while staying strictly bounded on wide displays.
            val windowWidth = (maxWidth.value / scale + 40f).coerceIn(TOY_CANVAS_WIDTH_DP, 1600f).dp
            Box(
                Modifier.requiredSize(width = windowWidth, height = TOY_CANVAS_HEIGHT_DP.dp)
                    .graphicsLayer {
                        scaleX = scale
                        scaleY = scale
                        transformOrigin = TransformOrigin(1f, 0f)
                    }
            ) {
                ToyDesktopWindow(beat = beat, asking = asking, width = windowWidth)
            }
        }
    }
}

@Composable
private fun ToyDesktopWindow(beat: PairingDemoBeat, asking: String?, width: Dp) {
    val covered = asking != null || beat == PairingDemoBeat.Code
    val blurRadius by
        animateDpAsState(if (covered) 4.dp else 0.dp, tween(250), label = "Toy window blur")
    val windowShape = RoundedCornerShape(14.dp)

    Box(
        Modifier.size(width = width, height = TOY_CANVAS_HEIGHT_DP.dp)
            .shadow(
                elevation = 20.dp,
                shape = windowShape,
                clip = false,
                ambientColor = Color.Black.copy(alpha = 0.45f),
                spotColor = Color.Black.copy(alpha = 0.45f),
            )
            .clip(windowShape)
            .background(ToyDesktopInk.canvas),
        contentAlignment = Alignment.TopEnd,
    ) {
        val blurModifier =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && blurRadius > 0.dp) {
                Modifier.blur(blurRadius)
            } else {
                Modifier
            }
        Box(
            Modifier.fillMaxSize().then(blurModifier).background(ToyDesktopInk.canvas),
            contentAlignment = Alignment.TopEnd,
        ) {
            ToyThreadPlaceholder()
            ToyTitleBar(phonesOpen = beat.phonesOpen, modifier = Modifier.fillMaxWidth())
            // Everything the pointer meets, at its place on the 369x372 canvas.
            Box(
                Modifier.size(width = TOY_CANVAS_WIDTH_DP.dp, height = TOY_CANVAS_HEIGHT_DP.dp),
                contentAlignment = Alignment.TopStart,
            ) {
                AnimatedVisibility(
                    visible = beat.phonesOpen && asking == null,
                    enter =
                        fadeIn(tween(220)) +
                            scaleIn(
                                tween(220),
                                initialScale = 0.94f,
                                transformOrigin = TransformOrigin(1f, 0f),
                            ),
                    exit =
                        fadeOut(tween(180)) +
                            scaleOut(
                                tween(180),
                                targetScale = 0.94f,
                                transformOrigin = TransformOrigin(1f, 0f),
                            ),
                    modifier = Modifier.offset(x = 72.dp, y = 46.dp),
                ) {
                    ToyPhonesPopover(pressingPair = beat == PairingDemoBeat.Pair)
                }
                if (asking == null && beat != PairingDemoBeat.Code) {
                    ToyPointer(beat = beat)
                }
            }
        }

        if (covered) {
            val scrimAlpha = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) 0.32f else 0.44f
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = scrimAlpha)))
            Box(
                Modifier.size(width = TOY_CANVAS_WIDTH_DP.dp, height = TOY_CANVAS_HEIGHT_DP.dp),
                contentAlignment = Alignment.Center,
            ) {
                if (asking != null) {
                    ToyApprovalPrompt(digits = asking)
                } else {
                    ToyCodeDialog()
                }
            }
        }
    }
}

@Composable
private fun ToyTitleBar(phonesOpen: Boolean, modifier: Modifier = Modifier) {
    Box(modifier.height(44.dp).background(ToyDesktopInk.panel)) {
        Text(
            "River Pilot",
            modifier = Modifier.align(Alignment.Center).offset(x = (-20).dp),
            fontSize = 13.5.sp,
            fontWeight = FontWeight.SemiBold,
            color = ToyDesktopInk.text,
        )
        Row(
            Modifier.align(Alignment.CenterEnd).padding(end = 16.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // Ellipsis
            Canvas(Modifier.size(16.dp)) {
                val r = 1.5.dp.toPx()
                val cy = size.height / 2f
                drawCircle(ToyDesktopInk.muted, r, Offset(3.dp.toPx(), cy))
                drawCircle(ToyDesktopInk.muted, r, Offset(8.dp.toPx(), cy))
                drawCircle(ToyDesktopInk.muted, r, Offset(13.dp.toPx(), cy))
            }
            // The desktop's own phone icon, an outline, highlighted when open.
            Box(
                Modifier.background(
                        if (phonesOpen) ToyDesktopInk.selected else Color.Transparent,
                        RoundedCornerShape(7.dp),
                    )
                    .padding(horizontal = 8.dp, vertical = 5.dp),
                contentAlignment = Alignment.Center,
            ) {
                ToyPhoneOutline(
                    color = ToyDesktopInk.text,
                    modifier = Modifier.size(width = 11.dp, height = 18.dp),
                )
            }
            // Sidebar right icon
            Canvas(Modifier.size(16.dp)) {
                val stroke = 1.5.dp.toPx()
                drawRoundRect(
                    color = ToyDesktopInk.muted,
                    topLeft = Offset(stroke / 2f, 2.dp.toPx()),
                    size = Size(size.width - stroke, size.height - 4.dp.toPx()),
                    cornerRadius = CornerRadius(2.5.dp.toPx()),
                    style = Stroke(stroke),
                )
                val splitX = size.width * 0.65f
                drawLine(
                    color = ToyDesktopInk.muted,
                    start = Offset(splitX, 2.dp.toPx()),
                    end = Offset(splitX, size.height - 2.dp.toPx()),
                    strokeWidth = stroke,
                )
            }
        }
        Spacer(
            Modifier.align(Alignment.BottomCenter)
                .fillMaxWidth()
                .height(1.dp)
                .background(ToyDesktopInk.border)
        )
    }
}

@Composable
private fun ToyPhoneOutline(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val stroke = 1.6.dp.toPx()
        drawRoundRect(
            color = color,
            topLeft = Offset(stroke / 2f, stroke / 2f),
            size = Size(size.width - stroke, size.height - stroke),
            cornerRadius = CornerRadius(3.dp.toPx()),
            style = Stroke(stroke),
        )
        val barWidth = size.width * 0.36f
        val barHeight = 1.5.dp.toPx()
        drawRoundRect(
            color = color,
            topLeft = Offset((size.width - barWidth) / 2f, size.height - 4.dp.toPx()),
            size = Size(barWidth, barHeight),
            cornerRadius = CornerRadius(barHeight / 2f),
        )
    }
}

@Composable
private fun ToyThreadPlaceholder() {
    Column(
        Modifier.size(width = TOY_CANVAS_WIDTH_DP.dp, height = TOY_CANVAS_HEIGHT_DP.dp)
            .padding(start = 22.dp, top = 72.dp, end = 22.dp, bottom = 18.dp),
        verticalArrangement = Arrangement.spacedBy(22.dp),
    ) {
        ToyLines(listOf(210.dp, 286.dp, 170.dp))
        ToyLines(listOf(262.dp, 224.dp))
        ToyLines(listOf(290.dp, 196.dp, 250.dp))
        Spacer(Modifier.weight(1f))
        Box(
            Modifier.fillMaxWidth()
                .height(58.dp)
                .background(Color.White, RoundedCornerShape(12.dp))
                .border(1.dp, ToyDesktopInk.border, RoundedCornerShape(12.dp))
        )
    }
}

@Composable
private fun ToyPhonesPopover(pressingPair: Boolean) {
    val shape = RoundedCornerShape(14.dp)
    val buttonShape = RoundedCornerShape(10.dp)
    Column(
        Modifier.width(280.dp)
            .shadow(
                12.dp,
                shape,
                clip = false,
                ambientColor = Color.Black.copy(alpha = 0.18f),
                spotColor = Color.Black.copy(alpha = 0.18f),
            )
            .background(Color.White, shape)
            .border(1.dp, ToyDesktopInk.border, shape)
            .padding(16.dp)
    ) {
        Row(Modifier.fillMaxWidth().height(24.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(
                "Phones",
                fontSize = 17.sp,
                fontWeight = FontWeight.SemiBold,
                color = ToyDesktopInk.text,
            )
            Spacer(Modifier.weight(1f))
            // Minimal gear mark
            Canvas(Modifier.size(14.dp)) {
                val stroke = 1.4.dp.toPx()
                drawCircle(ToyDesktopInk.muted, size.minDimension * 0.36f, style = Stroke(stroke))
                drawCircle(ToyDesktopInk.muted, size.minDimension * 0.14f)
            }
        }
        Spacer(Modifier.height(18.dp))
        ToyLines(listOf(212.dp, 232.dp, 150.dp))
        Spacer(Modifier.height(18.dp))
        Box(
            Modifier.fillMaxWidth()
                .height(40.dp)
                .background(if (pressingPair) ToyDesktopInk.selected else Color.White, buttonShape)
                .border(1.dp, Color(0xFFCCCCCC), buttonShape),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                "Pair a phone",
                fontSize = 15.5.sp,
                fontWeight = FontWeight.SemiBold,
                color = ToyDesktopInk.text,
            )
        }
    }
}

@Composable
private fun ToyLines(widths: List<Dp>) {
    Column(verticalArrangement = Arrangement.spacedBy(11.dp)) {
        for (width in widths) {
            Spacer(
                Modifier.size(width = width, height = 8.dp)
                    .background(ToyDesktopInk.selected, CircleShape)
            )
        }
    }
}

@Composable
private fun ToyCodeDialog() {
    Column(
        Modifier.background(Color.White, RoundedCornerShape(18.dp))
            .padding(horizontal = 28.dp, vertical = 22.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Text(
            "Pair a phone",
            fontSize = 17.sp,
            fontWeight = FontWeight.SemiBold,
            color = ToyDesktopInk.text,
        )
        ToyCode(Modifier.padding(vertical = 4.dp).size(104.dp))
        Spacer(
            Modifier.size(width = 104.dp, height = 7.dp)
                .background(ToyDesktopInk.selected, CircleShape)
        )
    }
}

@Composable
private fun ToyApprovalPrompt(digits: String) {
    Column(
        Modifier.width(272.dp).background(Color.White, RoundedCornerShape(18.dp)).padding(22.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(
            "Allow this phone?",
            fontSize = 18.sp,
            fontWeight = FontWeight.SemiBold,
            color = ToyDesktopInk.text,
        )
        Text(
            digits,
            fontSize = 36.sp,
            fontWeight = FontWeight.SemiBold,
            fontFamily = FontFamily.Monospace,
            color = ToyDesktopInk.text,
            maxLines = 1,
        )
        Text(
            "This phone wants to connect.",
            fontSize = 13.5.sp,
            color = ToyDesktopInk.muted,
            textAlign = TextAlign.Center,
        )
        Row(
            Modifier.fillMaxWidth().padding(top = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Box(
                Modifier.weight(1f)
                    .heightIn(min = 36.dp)
                    .border(1.dp, Color(0xFFCCCCCC), RoundedCornerShape(9.dp)),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    "Deny",
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = ToyDesktopInk.text,
                )
            }
            Box(
                Modifier.weight(1f)
                    .background(
                        LaunchTheme.ground[2].copy(alpha = 0.28f),
                        RoundedCornerShape(13.dp),
                    )
                    .padding(4.dp)
                    .heightIn(min = 36.dp)
                    .background(ToyDesktopInk.accent, RoundedCornerShape(9.dp)),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    "Allow",
                    fontSize = 14.5.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = Color.White,
                )
            }
        }
    }
}

/** The desktop arrow pointer, its tip at the top-left corner, with a ring where it presses. */
@Composable
private fun ToyPointer(beat: PairingDemoBeat) {
    val duration = if (beat.pressing) 200 else 550
    val x by animateDpAsState(beat.pointerX.dp, tween(duration), label = "Pointer X")
    val y by animateDpAsState(beat.pointerY.dp, tween(duration), label = "Pointer Y")
    val ringScale by
        animateFloatAsState(if (beat.pressing) 1f else 0.4f, tween(200), label = "Ring scale")
    val ringAlpha by
        animateFloatAsState(if (beat.pressing) 1f else 0f, tween(200), label = "Ring alpha")
    val pointerScale by
        animateFloatAsState(if (beat.pressing) 0.86f else 1f, tween(180), label = "Pointer scale")

    Box(Modifier.offset { IntOffset(x.roundToPx(), y.roundToPx()) }) {
        Canvas(
            Modifier.offset(x = (-21).dp, y = (-21).dp).size(42.dp).graphicsLayer {
                scaleX = ringScale
                scaleY = ringScale
                alpha = ringAlpha
            }
        ) {
            val accent = LaunchTheme.ground[2]
            drawCircle(accent.copy(alpha = 0.14f))
            drawCircle(accent, style = Stroke(width = 2.5.dp.toPx()))
        }
        Canvas(
            Modifier.size(width = 19.dp, height = 28.dp).graphicsLayer {
                scaleX = pointerScale
                scaleY = pointerScale
                transformOrigin = TransformOrigin(0f, 0f)
            }
        ) {
            val points =
                listOf(
                    0f to 0f,
                    0f to 0.84f,
                    0.27f to 0.64f,
                    0.45f to 1f,
                    0.64f to 0.92f,
                    0.47f to 0.58f,
                    0.85f to 0.58f,
                )
            val path =
                Path().apply {
                    moveTo(points[0].first * size.width, points[0].second * size.height)
                    for (i in 1 until points.size) {
                        lineTo(points[i].first * size.width, points[i].second * size.height)
                    }
                    close()
                }
            drawPath(path, color = Color.Black)
            drawPath(
                path,
                color = Color.White,
                style =
                    Stroke(width = 1.8.dp.toPx(), join = StrokeJoin.Round, cap = StrokeCap.Round),
            )
        }
    }
}

/**
 * A QR code as a toy: three big corners and a few chunky blocks around a phone, so nobody points a
 * camera at it.
 */
@Composable
private fun ToyCode(modifier: Modifier = Modifier) {
    val blocks =
        listOf(
            4 to 0,
            4 to 2,
            0 to 4,
            2 to 4,
            8 to 4,
            6 to 4,
            4 to 6,
            4 to 8,
            6 to 6,
            8 to 6,
            6 to 8,
            8 to 8,
        )
    val corners = listOf(0 to 0, 6 to 0, 0 to 6)
    val ink = LaunchTheme.ground[2]
    Box(modifier, contentAlignment = Alignment.Center) {
        Canvas(Modifier.fillMaxSize()) {
            val cell = size.width / 9f
            for ((cx, cy) in corners) {
                val stroke = cell * 0.62f
                val inset = stroke / 2f
                val cornerSize = cell * 3f
                drawRoundRect(
                    color = ink,
                    topLeft = Offset(cx * cell + inset, cy * cell + inset),
                    size = Size(cornerSize - stroke, cornerSize - stroke),
                    cornerRadius = CornerRadius(cell * 0.6f),
                    style = Stroke(width = stroke),
                )
                drawRoundRect(
                    color = ink,
                    topLeft = Offset((cx + 1) * cell, (cy + 1) * cell),
                    size = Size(cell, cell),
                    cornerRadius = CornerRadius(cell * 0.3f),
                )
            }
            blocks.forEachIndexed { index, (bx, by) ->
                drawRoundRect(
                    color = ink.copy(alpha = if (index % 3 == 0) 0.55f else 0.22f),
                    topLeft = Offset((bx + 0.05f) * cell, (by + 0.05f) * cell),
                    size = Size(cell * 0.9f, cell * 0.9f),
                    cornerRadius = CornerRadius(cell * 0.32f),
                )
            }
        }
        ToyPhoneOutline(color = ink, modifier = Modifier.size(width = 12.dp, height = 19.dp))
    }
}
