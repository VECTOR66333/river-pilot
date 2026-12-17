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
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.wrapContentSize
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
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin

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
    val canvas = Color(0xFFFAFAF9)
    val panel = Color(0xFFF5F5F3)
    val selected = Color(0xFFE5E5E1)
    val border = Color(0xFFDCDED9)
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
    asking: Boolean = false,
) {
    val currentDensity = LocalDensity.current
    // A drawing of the desktop's top-right corner: keep fixed LTR coordinates and 1x font scale
    // regardless of the user's locale direction or text size.
    CompositionLocalProvider(
        LocalDensity provides Density(currentDensity.density, fontScale = 1f),
        LocalLayoutDirection provides LayoutDirection.Ltr,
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
            // Extend past the start edge while keeping the trailing edge pinned at TopEnd.
            val windowWidth = (maxWidth.value / scale + 40f).coerceIn(TOY_CANVAS_WIDTH_DP, 1600f).dp
            Box(
                Modifier.wrapContentSize(align = Alignment.TopEnd, unbounded = true)
                    .size(width = windowWidth, height = TOY_CANVAS_HEIGHT_DP.dp)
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
private fun ToyDesktopWindow(beat: PairingDemoBeat, asking: Boolean, width: Dp) {
    val covered = asking || beat == PairingDemoBeat.Code
    val targetBlur =
        when {
            asking -> 2.5.dp
            covered -> 6.dp
            else -> 0.dp
        }
    val blurRadius by animateDpAsState(targetBlur, tween(250), label = "Toy window blur")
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
                    visible = beat.phonesOpen && !asking,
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
                if (!asking && beat != PairingDemoBeat.Code) {
                    ToyPointer(beat = beat)
                }
            }
        }

        AnimatedVisibility(
            visible = covered,
            enter = fadeIn(tween(240)),
            exit = fadeOut(tween(180)),
            modifier = Modifier.fillMaxSize(),
        ) {
            // Dimmed as by a dialog for the code; only faded behind the toy question.
            val scrim =
                if (asking) {
                    ToyDesktopInk.canvas.copy(alpha = 0.6f)
                } else {
                    Color.Black.copy(
                        alpha = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) 0.32f else 0.44f
                    )
                }
            Box(Modifier.fillMaxSize().background(scrim))
        }
        AnimatedVisibility(
            visible = covered,
            enter = fadeIn(tween(260)) + scaleIn(tween(260), initialScale = 0.92f),
            exit = fadeOut(tween(180)) + scaleOut(tween(180), targetScale = 0.92f),
            modifier =
                Modifier.size(width = TOY_CANVAS_WIDTH_DP.dp, height = TOY_CANVAS_HEIGHT_DP.dp),
        ) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                if (asking) {
                    ToyQuestion()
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
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // Ellipsis
            Canvas(Modifier.size(width = 18.dp, height = 16.dp)) {
                val r = 1.4.dp.toPx()
                val cy = size.height / 2f
                drawCircle(ToyDesktopInk.muted, r, Offset(3.dp.toPx(), cy))
                drawCircle(ToyDesktopInk.muted, r, Offset(9.dp.toPx(), cy))
                drawCircle(ToyDesktopInk.muted, r, Offset(15.dp.toPx(), cy))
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
                ToyTitleBarPhoneOutline(
                    color = ToyDesktopInk.text,
                    modifier = Modifier.size(width = 11.dp, height = 18.dp),
                )
            }
            // Sidebar right icon matching SF Symbol `sidebar.right`
            Canvas(Modifier.size(width = 19.dp, height = 14.dp)) {
                val stroke = 1.35.dp.toPx()
                val inset = stroke / 2f
                drawRoundRect(
                    color = ToyDesktopInk.muted,
                    topLeft = Offset(inset, inset),
                    size = Size(size.width - stroke, size.height - stroke),
                    cornerRadius = CornerRadius(2.5.dp.toPx()),
                    style = Stroke(stroke),
                )
                val splitX = size.width * 0.64f
                drawLine(
                    color = ToyDesktopInk.muted,
                    start = Offset(splitX, inset),
                    end = Offset(splitX, size.height - inset),
                    strokeWidth = stroke,
                )
                val lineStart = splitX + 2.dp.toPx()
                val lineEnd = size.width - 2.3.dp.toPx()
                val barStroke = 1.1.dp.toPx()
                for (fraction in listOf(0.32f, 0.50f, 0.68f)) {
                    val y = size.height * fraction
                    drawLine(
                        color = ToyDesktopInk.muted,
                        start = Offset(lineStart, y),
                        end = Offset(lineEnd, y),
                        strokeWidth = barStroke,
                        cap = StrokeCap.Round,
                    )
                }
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
private fun ToyTitleBarPhoneOutline(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val stroke = 1.6.dp.toPx()
        val inset = stroke / 2f
        val corner = (3.dp.toPx() - inset).coerceAtLeast(0f)
        drawRoundRect(
            color = color,
            topLeft = Offset(inset, inset),
            size = Size(size.width - stroke, size.height - stroke),
            cornerRadius = CornerRadius(corner, corner),
            style = Stroke(stroke),
        )
        val barWidth = 4.dp.toPx()
        val barHeight = 1.5.dp.toPx()
        drawRoundRect(
            color = color,
            topLeft = Offset((size.width - barWidth) / 2f, size.height - 2.5.dp.toPx() - barHeight),
            size = Size(barWidth, barHeight),
            cornerRadius = CornerRadius(barHeight / 2f),
        )
    }
}

/** Crisp phone silhouette matching SF Symbol `iphone`, used in [ToyCode] and [ToyQuestion]. */
@Composable
private fun ToyPhoneSymbol(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val w = size.width
        val h = size.height
        val stroke = (h * 0.082f).coerceAtLeast(1.1.dp.toPx())
        val inset = stroke / 2f
        val outerRadius = w * 0.22f
        val centerRadius = (outerRadius - inset).coerceAtLeast(0f)
        // Subtle tinted screen interior matching SF Symbol `iphone`'s translucent fill.
        drawRoundRect(
            color = color.copy(alpha = 0.14f),
            topLeft = Offset(inset, inset),
            size = Size(w - stroke, h - stroke),
            cornerRadius = CornerRadius(centerRadius, centerRadius),
        )
        drawRoundRect(
            color = color,
            topLeft = Offset(inset, inset),
            size = Size(w - stroke, h - stroke),
            cornerRadius = CornerRadius(centerRadius, centerRadius),
            style = Stroke(stroke),
        )
        // Top speaker / island pill
        val speakerW = w * 0.26f
        val speakerH = (stroke * 0.72f).coerceAtLeast(1.dp.toPx())
        drawRoundRect(
            color = color,
            topLeft = Offset((w - speakerW) / 2f, stroke + h * 0.075f),
            size = Size(speakerW, speakerH),
            cornerRadius = CornerRadius(speakerH / 2f),
        )
        // Bottom home indicator
        val homeW = w * 0.36f
        val homeH = (stroke * 0.72f).coerceAtLeast(1.dp.toPx())
        drawRoundRect(
            color = color,
            topLeft = Offset((w - homeW) / 2f, h - stroke - h * 0.08f - homeH),
            size = Size(homeW, homeH),
            cornerRadius = CornerRadius(homeH / 2f),
        )
    }
}

/** 8-tooth settings gear matching SF Symbol `gearshape` inside the Phones popover. */
@Composable
private fun ToyGearIcon(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val cx = size.width / 2f
        val cy = size.height / 2f
        val maxR = size.minDimension / 2f
        val stroke = 1.25.dp.toPx()
        val outerR = maxR - stroke / 2f
        val innerR = outerR * 0.75f
        val teeth = 8
        val step = (2.0 * PI) / teeth
        val halfTooth = step * 0.16
        val halfValley = step * 0.28
        val path = Path()
        for (i in 0 until teeth) {
            val base = i * step
            val p1 = base - halfValley
            val p2 = base - halfTooth
            val p3 = base + halfTooth
            val p4 = base + halfValley
            val x1 = cx + (innerR * cos(p1)).toFloat()
            val y1 = cy + (innerR * sin(p1)).toFloat()
            if (i == 0) path.moveTo(x1, y1) else path.lineTo(x1, y1)
            path.lineTo(cx + (outerR * cos(p2)).toFloat(), cy + (outerR * sin(p2)).toFloat())
            path.lineTo(cx + (outerR * cos(p3)).toFloat(), cy + (outerR * sin(p3)).toFloat())
            path.lineTo(cx + (innerR * cos(p4)).toFloat(), cy + (innerR * sin(p4)).toFloat())
        }
        path.close()
        drawPath(path, color = color, style = Stroke(width = stroke, join = StrokeJoin.Round))
        drawCircle(color = color, radius = outerR * 0.34f, style = Stroke(width = stroke))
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
            ToyGearIcon(color = ToyDesktopInk.muted, modifier = Modifier.size(14.dp))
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
            lineHeight = 20.sp,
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

/**
 * The computer's question about this phone as a toy, in the toy code's blocks and ink: no words, no
 * digits and no real button, so nobody reads the digits from it or taps it. The question itself is
 * on the computer.
 */
@Composable
private fun ToyQuestion() {
    val ink = LaunchTheme.ground[2]
    val shape = RoundedCornerShape(26.dp)
    Box(
        Modifier.testTag("pairing-toy-question")
            .background(Color.White, shape)
            .drawWithContent {
                drawContent()
                val stroke = 3.5.dp.toPx()
                val inset = stroke / 2f
                val corner = (26.dp.toPx() - inset).coerceAtLeast(0f)
                drawRoundRect(
                    color = ink,
                    topLeft = Offset(inset, inset),
                    size = Size(size.width - stroke, size.height - stroke),
                    cornerRadius = CornerRadius(corner, corner),
                    style =
                        Stroke(
                            width = stroke,
                            cap = StrokeCap.Round,
                            pathEffect =
                                PathEffect.dashPathEffect(
                                    floatArrayOf(9.dp.toPx(), 8.dp.toPx()),
                                    0f,
                                ),
                        ),
                )
            }
            .padding(horizontal = 30.dp, vertical = 26.dp)
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            ToyPhoneSymbol(color = ink, modifier = Modifier.size(width = 21.dp, height = 34.dp))
            // Where the computer shows the digits, three and three.
            Row(horizontalArrangement = Arrangement.spacedBy(18.dp)) {
                for (group in 0 until 2) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        for (block in 0 until 3) {
                            Spacer(
                                Modifier.size(width = 20.dp, height = 28.dp)
                                    .background(
                                        ink.copy(
                                            alpha = if ((group + block) % 2 == 0) 0.55f else 0.22f
                                        ),
                                        RoundedCornerShape(6.dp),
                                    )
                            )
                        }
                    }
                }
            }
            Row(
                Modifier.size(width = 172.dp, height = 36.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Box(
                    Modifier.weight(1f)
                        .fillMaxHeight()
                        .border(3.dp, ink.copy(alpha = 0.35f), CircleShape),
                    contentAlignment = Alignment.Center,
                ) {
                    ToyXMark(color = ink.copy(alpha = 0.45f), modifier = Modifier.size(12.dp))
                }
                Box(
                    Modifier.weight(1f).fillMaxHeight().background(ink, CircleShape),
                    contentAlignment = Alignment.Center,
                ) {
                    ToyCheckMark(color = Color.White, modifier = Modifier.size(14.dp))
                }
            }
        }
    }
}

@Composable
private fun ToyXMark(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val stroke = 2.6.dp.toPx()
        val pad = stroke / 2f
        drawLine(
            color = color,
            start = Offset(pad, pad),
            end = Offset(size.width - pad, size.height - pad),
            strokeWidth = stroke,
            cap = StrokeCap.Round,
        )
        drawLine(
            color = color,
            start = Offset(size.width - pad, pad),
            end = Offset(pad, size.height - pad),
            strokeWidth = stroke,
            cap = StrokeCap.Round,
        )
    }
}

@Composable
private fun ToyCheckMark(color: Color, modifier: Modifier = Modifier) {
    Canvas(modifier) {
        val stroke = 2.6.dp.toPx()
        val path =
            Path().apply {
                moveTo(size.width * 0.14f, size.height * 0.54f)
                lineTo(size.width * 0.40f, size.height * 0.80f)
                lineTo(size.width * 0.86f, size.height * 0.22f)
            }
        drawPath(
            path,
            color = color,
            style = Stroke(width = stroke, cap = StrokeCap.Round, join = StrokeJoin.Round),
        )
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
            // Subtle drop shadow behind the arrow
            val shadowPath =
                Path().apply {
                    val dy = 2.dp.toPx()
                    moveTo(points[0].first * size.width, points[0].second * size.height + dy)
                    for (i in 1 until points.size) {
                        lineTo(points[i].first * size.width, points[i].second * size.height + dy)
                    }
                    close()
                }
            drawPath(
                shadowPath,
                color = Color.Black.copy(alpha = 0.22f),
                style =
                    Stroke(width = 4.2.dp.toPx(), join = StrokeJoin.Round, cap = StrokeCap.Round),
            )
            // White outer halo drawn beneath the solid black arrow so it doesn't shrink the fill.
            drawPath(
                path,
                color = Color.White,
                style =
                    Stroke(width = 3.2.dp.toPx(), join = StrokeJoin.Round, cap = StrokeCap.Round),
            )
            drawPath(path, color = Color.Black)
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
    BoxWithConstraints(modifier, contentAlignment = Alignment.Center) {
        val cellDp = maxWidth / 9f
        Canvas(Modifier.fillMaxSize()) {
            val cell = size.width / 9f
            for ((cx, cy) in corners) {
                val stroke = cell * 0.62f
                val inset = stroke / 2f
                val cornerSize = cell * 3f
                // Match SwiftUI's strokeBorder(lineWidth: cell * 0.62) on cornerRadius cell * 0.85:
                // centerline corner radius = outer (0.85) - half stroke (0.31) = 0.54.
                val centerlineCorner = cell * 0.54f
                drawRoundRect(
                    color = ink,
                    topLeft = Offset(cx * cell + inset, cy * cell + inset),
                    size = Size(cornerSize - stroke, cornerSize - stroke),
                    cornerRadius = CornerRadius(centerlineCorner, centerlineCorner),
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
        ToyPhoneSymbol(
            color = ink,
            modifier = Modifier.size(width = cellDp * 0.96f, height = cellDp * 1.6f),
        )
    }
}
