package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.ActionFeedback
import ai.river.pilot.kit.ModelList
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layoutId
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.lerp
import androidx.compose.ui.util.lerp

internal object ConversationColors {
    private val dark: Boolean @Composable get() = MaterialTheme.colorScheme.surface.luminance() < 0.5f
    val page: Color @Composable get() = RiverPilotPalette.colors.canvas
    val panel: Color @Composable get() = RiverPilotPalette.panel
    val bubble: Color @Composable get() = RiverPilotPalette.colors.selected
    val card: Color @Composable get() = RiverPilotPalette.card
    val control: Color @Composable get() = RiverPilotPalette.colors.control
    val controlBorder: Color @Composable get() = RiverPilotPalette.colors.controlBorder
    val answer: Color @Composable get() = if (dark) Color(0xFF1B2433) else Color(0xFFF5F9FF)
    val answerBorder: Color @Composable get() = RiverPilotPalette.unread.copy(alpha = if (dark) 0.35f else 0.30f)
    val code: Color @Composable get() = RiverPilotPalette.colors.code
    val send: Color @Composable get() = RiverPilotPalette.colors.accent
}

internal data class ComposerModelLabel(
    val model: String,
    val effort: String? = null,
    val window: String? = null,
) {
    val full = listOfNotNull(model, effort, window).joinToString(" · ")
}

internal fun composerModelLabel(
    model: String,
    effort: String?,
    contextWindow: Long?,
    fallback: String,
): ComposerModelLabel {
    val trimmed = model.trim()
    val shortModel = trimmed.substringAfterLast('/').trim().ifEmpty { trimmed.ifEmpty { fallback } }
    return ComposerModelLabel(
        shortModel,
        effort?.trim()?.takeIf { it.isNotEmpty() },
        contextWindow?.takeIf { it > 0 }?.let { ModelList.windowLabel(it) },
    )
}

internal interface ChatRecompositionObserver {
    fun onMessageComposed(itemId: String) = Unit
    fun onWorkComposed(entryId: String) = Unit
    fun onTranscriptViewportComposed() = Unit
    fun onComposerComposed() = Unit
    fun onRootFleetComputed() = Unit
    fun onRootTabsShellComposed() = Unit
    fun onRootTabsContentComposed() = Unit
}

internal val LocalChatRecompositionObserver =
    staticCompositionLocalOf<ChatRecompositionObserver?> { null }

@Composable
internal fun TranscriptViewport(modifier: Modifier, listModifier: Modifier, list: LazyListState, showJump: Boolean, jump: () -> Unit, scrubber: @Composable BoxScope.() -> Unit, entries: LazyListScope.() -> Unit) {
    LocalChatRecompositionObserver.current?.let { observer ->
        SideEffect { observer.onTranscriptViewportComposed() }
    }
    Box(modifier) {
        LazyColumn(listModifier.fillMaxSize(), state = list, contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp), content = entries)
        val page = RiverPilotPalette.tabBody
        Spacer(Modifier.fillMaxWidth().height(10.dp).background(Brush.verticalGradient(listOf(page, page.copy(alpha = 0f)))))
        scrubber()
        if (showJump) JumpToLatest(Modifier.align(Alignment.BottomEnd).padding(12.dp), jump)
    }
}

@Composable
private fun JumpToLatest(modifier: Modifier, onClick: () -> Unit) {
    Surface(modifier = modifier, shape = CircleShape, color = ConversationColors.card, shadowElevation = 2.dp,
        border = BorderStroke(0.5.dp, MaterialTheme.colorScheme.outlineVariant)) {
        IconButton(onClick = onClick, modifier = Modifier.testTag("jump-to-latest")) {
            Icon(painterResource(R.drawable.ic_thread_arrow_up), "Jump to latest", Modifier.size(18.dp).rotate(180f), tint = MaterialTheme.colorScheme.onSurface)
        }
    }
}

private enum class ComposerSlot {
    Attachments,
    TextField,
    Attach,
    ModelPill,
    Trailing,
}

@Composable
internal fun ConversationComposer(
    text: String, onChange: (String) -> Unit, writtenAnswer: Boolean, editable: Boolean,
    canSend: Boolean, onSend: () -> Unit, stop: ActionFeedback?, canStop: Boolean, onStop: () -> Unit,
    /** Opens the file picker; null on a computer that takes no attachments, and while a question is being answered. */
    onAttach: (() -> Unit)? = null, canAttach: Boolean = false,
    /** Inline model selector label; null when model selection is unavailable or while answering a question. */
    modelLabel: ComposerModelLabel? = null, canChooseModel: Boolean = false, onChooseModel: (() -> Unit)? = null,
    /** Keeps the composer expanded while an associated modal (such as the model sheet) is open. */
    keepExpanded: Boolean = false,
    dictation: DictationControls? = null,
    sendOptionsOpen: Boolean = false,
    onQueueAfterTurn: (() -> Unit)? = null,
    composerFocus: FocusRequester = remember { FocusRequester() },
    hasAttachments: Boolean = false,
    attachments: @Composable () -> Unit = {},
) {
    LocalChatRecompositionObserver.current?.let { observer ->
        SideEffect { observer.onComposerComposed() }
    }
    val session = dictation?.session
    var showedMic by remember { mutableStateOf(false) }
    dictation?.problem?.let { problem ->
        DictationProblem(problem, dictation)
    }
    val colors = MaterialTheme.colorScheme
    val control = ConversationColors.control
    val controlBorder = ConversationColors.controlBorder
    val placeholder = when {
        writtenAnswer -> "Or answer in your own words…"
        onQueueAfterTurn != null -> stringResource(R.string.conversation_hold_to_queue)
        else -> "Message…"
    }
    val showModelPill = !writtenAnswer && modelLabel != null && onChooseModel != null
    var focused by remember { mutableStateOf(false) }
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val ime = WindowInsets.ime
    val imeVisible by remember(ime, density) { derivedStateOf { ime.getBottom(density) > 0 } }
    var hadIme by remember { mutableStateOf(false) }
    LaunchedEffect(imeVisible, keepExpanded, text.isEmpty()) {
        if (imeVisible) {
            hadIme = true
        } else if (hadIme) {
            hadIme = false
            if (!keepExpanded && text.isEmpty()) {
                focusManager.clearFocus()
            }
        }
    }
    BoxWithConstraints(Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp)) {
        val innerMaxHeight = (maxHeight - 8.dp).coerceAtLeast(0.dp)
        val canFitTwoRows = innerMaxHeight >= RiverPilotMetrics.touchTarget * 2
        val expanded = canFitTwoRows && (session != null || hasAttachments || showModelPill && (focused || text.isNotEmpty() || keepExpanded))
        val progress by animateFloatAsState(
            targetValue = if (expanded) 1f else 0f,
            animationSpec = spring(dampingRatio = Spring.DampingRatioNoBouncy, stiffness = 550f),
            label = "composerExpand",
        )
        val p = if (canFitTwoRows) progress.coerceIn(0f, 1f) else 0f
        val maxHeightPx = with(density) { (maxHeight / 2).roundToPx() }
        Surface(
            shape = RoundedCornerShape(lerp(28.dp, 24.dp, p)),
            color = ConversationColors.card,
            contentColor = colors.onSurface,
            border = BorderStroke(0.5.dp, if (focused) RiverPilotPalette.subtle else controlBorder),
            shadowElevation = 2.dp,
        ) {
            Layout(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 6.dp, vertical = 4.dp),
                content = {
                    Column(Modifier.layoutId(ComposerSlot.Attachments)) { attachments() }
                    Box(Modifier.layoutId(ComposerSlot.TextField)) {
                        if (session != null) DictationPreview(session, compact = !canFitTwoRows)
                        else ComposerTextField(
                            text = text,
                            onChange = {
                                dictation?.problem = null
                                onChange(it)
                            },
                            editable = editable,
                            placeholder = placeholder,
                            shortHint = !writtenAnswer && onQueueAfterTurn != null,
                            padding = PaddingValues(
                                start = lerp(if (onAttach != null) 4.dp else 12.dp, 10.dp, p),
                                end = lerp(4.dp, 10.dp, p),
                                top = lerp(8.dp, 10.dp, p),
                                bottom = lerp(8.dp, 6.dp, p),
                            ),
                            onFocusChange = { focused = it },
                            modifier = Modifier.fillMaxWidth().focusRequester(composerFocus),
                        )
                    }
                    if (session == null && onAttach != null) {
                        Box(Modifier.layoutId(ComposerSlot.Attach)) {
                            ComposerAttachButton(onAttach, canAttach)
                        }
                    }
                    if (session != null && canFitTwoRows) {
                        Box(Modifier.layoutId(ComposerSlot.ModelPill).clipToBounds()) { DictationMeter(session) }
                    } else if (showModelPill && canFitTwoRows && (expanded || p > 0.01f)) {
                        val pillAlpha = ((p - 0.1f) / 0.9f).coerceIn(0f, 1f)
                        val direction = LocalLayoutDirection.current
                        Box(Modifier.layoutId(ComposerSlot.ModelPill).clipToBounds()) {
                            ComposerModelPill(
                                label = checkNotNull(modelLabel),
                                enabled = expanded && canChooseModel,
                                onClick = checkNotNull(onChooseModel),
                                control = control,
                                modifier = Modifier.graphicsLayer {
                                    val slide = minOf(size.width, 40.dp.toPx())
                                    translationX = (if (direction == LayoutDirection.Rtl) slide else -slide) * (1f - p)
                                    alpha = pillAlpha
                                },
                            )
                        }
                    }
                    Box(Modifier.layoutId(ComposerSlot.Trailing)) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            if (stop != null) {
                                ComposerStopButton(stop, canStop, onStop, control, controlBorder)
                            }
                            if (dictation != null && (session != null || editable && dictation.ready)) {
                                SideEffect { showedMic = true }
                                DictationButton(dictation)
                            } else if (showedMic || dictation?.unavailable == false) {
                                // Reserve the slot during preflight and never put Stop under a second tap.
                                Spacer(Modifier.size(RiverPilotMetrics.touchTarget))
                            }
                            ComposerSendButton(writtenAnswer, canSend && session == null, onSend, onQueueAfterTurn, sendOptionsOpen)
                        }
                    }
                },
            ) { measurables, constraints ->
                val width = constraints.maxWidth
                val minTouch = RiverPilotMetrics.touchTarget.roundToPx()
                val gap = 2.dp.roundToPx()
                // Keep at least one interactive row available above a short keyboard viewport.
                val fileBudget = if (constraints.hasBoundedHeight) (constraints.maxHeight - minTouch).coerceAtLeast(0) else Constraints.Infinity
                val files = measurables.first { it.layoutId == ComposerSlot.Attachments }
                    .measure(Constraints(maxWidth = width, maxHeight = fileBudget))
                val incomingMaxH = if (constraints.hasBoundedHeight) constraints.maxHeight - files.height else Constraints.Infinity
                val preferredMaxH = maxOf(lerp(minTouch, minTouch * 2, p), maxHeightPx)
                val maxCardHeight = minOf(preferredMaxH, incomingMaxH).coerceAtLeast(0)
                val loose = Constraints(maxWidth = width, maxHeight = maxCardHeight)
                val trailing = measurables.first { it.layoutId == ComposerSlot.Trailing }.measure(loose)
                val attach = measurables.firstOrNull { it.layoutId == ComposerSlot.Attach }?.measure(loose)
                val attachW = attach?.width ?: 0
                val attachH = attach?.height ?: 0
                val pillLeft = attachW + gap
                val pillMaxW = (width - pillLeft - trailing.width - gap).coerceAtLeast(0)
                val modelPill =
                    measurables
                        .firstOrNull { it.layoutId == ComposerSlot.ModelPill }
                        ?.measure(Constraints(maxWidth = pillMaxW, maxHeight = maxCardHeight))

                val bottomRowCollapsedH = maxOf(attachH, trailing.height).coerceAtMost(incomingMaxH)
                val bottomRowExpandedH = maxOf(bottomRowCollapsedH, modelPill?.height ?: 0).coerceAtMost(incomingMaxH)
                val fitsTwoRows = incomingMaxH >= bottomRowExpandedH + minTouch
                val effectiveP = if (fitsTwoRows) p else 0f
                val bottomRowH = lerp(bottomRowCollapsedH, bottomRowExpandedH, effectiveP)
                val expandedBudgetH =
                    if (fitsTwoRows) minOf(maxOf(maxCardHeight, bottomRowExpandedH + minTouch), incomingMaxH)
                    else maxCardHeight

                val collapsedTextW = (width - attachW - trailing.width).coerceAtLeast(0)
                val textW = lerp(collapsedTextW, width, effectiveP).coerceAtLeast(0)
                val textMaxH =
                    lerp(maxCardHeight, (expandedBudgetH - bottomRowExpandedH).coerceAtLeast(0), effectiveP)
                        .coerceIn(0, incomingMaxH)
                val textField =
                    measurables
                        .first { it.layoutId == ComposerSlot.TextField }
                        .measure(Constraints(minWidth = textW, maxWidth = textW, minHeight = 0, maxHeight = textMaxH))

                val collapsedTotalH = maxOf(textField.height, bottomRowCollapsedH).coerceAtMost(maxCardHeight)
                val expandedTotalH = (textField.height + bottomRowExpandedH).coerceAtMost(expandedBudgetH)
                val totalH =
                    lerp(collapsedTotalH, expandedTotalH, effectiveP)
                        .coerceIn((constraints.minHeight - files.height).coerceAtLeast(0), incomingMaxH)

                layout(width, files.height + totalH) {
                    files.placeRelative(0, 0)
                    val textX = lerp(attachW, 0, effectiveP)
                    val textY0 = (totalH - textField.height).coerceAtLeast(0)
                    val textY = lerp(textY0, 0, effectiveP)
                    textField.placeRelative(textX, files.height + textY)

                    if (modelPill != null && effectiveP > 0.01f) {
                        val pillY = (totalH - bottomRowH + (bottomRowH - modelPill.height) / 2).coerceIn(0, (totalH - modelPill.height).coerceAtLeast(0))
                        modelPill.placeRelative(pillLeft, files.height + pillY, zIndex = 0f)
                    }
                    if (attach != null) {
                        val attachY = (totalH - bottomRowH + (bottomRowH - attachH) / 2).coerceIn(0, (totalH - attachH).coerceAtLeast(0))
                        attach.placeRelative(0, files.height + attachY, zIndex = 1f)
                    }
                    val trailingY = (totalH - bottomRowH + (bottomRowH - trailing.height) / 2).coerceIn(0, (totalH - trailing.height).coerceAtLeast(0))
                    trailing.placeRelative(width - trailing.width, files.height + trailingY, zIndex = 1f)
                }
            }
        }
    }
}

@Composable
private fun ComposerTextField(
    text: String,
    onChange: (String) -> Unit,
    editable: Boolean,
    placeholder: String,
    shortHint: Boolean,
    padding: PaddingValues,
    onFocusChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    // Keep the IME selection while typing. A quote or other external edit leaves the caret
    // after the inserted text, not at the old selection before it.
    var editing by remember { mutableStateOf(TextFieldValue()) }
    val value = if (editing.text == text) editing else TextFieldValue(text, TextRange(text.length))
    SideEffect { editing = value }
    BasicTextField(
        value = value,
        onValueChange = {
            editing = it
            if (it.text != text) onChange(it.text)
        },
        enabled = editable,
        maxLines = 6,
        modifier =
            modifier
                .heightIn(min = RiverPilotMetrics.touchTarget)
                .onFocusChanged { onFocusChange(it.isFocused) }
                .testTag("composer")
                .semantics { contentDescription = placeholder },
        cursorBrush = SolidColor(colors.onSurface),
        textStyle = MaterialTheme.typography.bodyLarge.copy(color = colors.onSurface),
        decorationBox = { field ->
            Box(Modifier.padding(padding), contentAlignment = Alignment.CenterStart) {
                if (text.isEmpty()) {
                    if (shortHint) {
                        SteerHint(placeholder)
                    } else {
                        Text(placeholder, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
                    }
                }
                field()
            }
        },
    )
}

/** Fit the hint to the actual space left by Attach, Stop, dictation and Send. */
@Composable
private fun SteerHint(full: String) {
    Layout(
        content = {
            for (hint in listOf(full, stringResource(R.string.conversation_steer_hint))) {
                Text(
                    hint,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    style = MaterialTheme.typography.bodyLarge,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    ) { hints, constraints ->
        val fits = hints.first().maxIntrinsicWidth(constraints.maxHeight) <= constraints.maxWidth
        val hint = (if (fits) hints.first() else hints.last()).measure(constraints)
        layout(hint.width, hint.height) { hint.placeRelative(0, 0) }
    }
}

@Composable
private fun ComposerAttachButton(
    onAttach: () -> Unit,
    canAttach: Boolean,
) {
    val colors = MaterialTheme.colorScheme
    val attachTint = if (canAttach) colors.onSurface else colors.onSurface.copy(alpha = 0.38f)
    Box(
        modifier =
            Modifier
                .size(RiverPilotMetrics.touchTarget)
                .clip(CircleShape)
                .clickable(enabled = canAttach, role = Role.Button, onClick = onAttach)
                .testTag("attach"),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            Icons.Filled.Add,
            stringResource(R.string.conversation_attach_files),
            Modifier.size(38.dp).background(ConversationColors.control, CircleShape).padding(6.dp),
            tint = attachTint,
        )
    }
}

@Composable
private fun ComposerModelPill(
    label: ComposerModelLabel,
    enabled: Boolean,
    onClick: () -> Unit,
    control: Color,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    val pillFill = if (enabled) control else control.copy(alpha = 0.55f)
    val pillContent = if (enabled) colors.onSurface else colors.onSurfaceVariant
    Box(
        modifier =
            modifier
                .heightIn(min = RiverPilotMetrics.touchTarget)
                .widthIn(min = RiverPilotMetrics.touchTarget)
                .clip(CircleShape)
                .clickable(
                    enabled = enabled,
                    role = Role.Button,
                    onClickLabel = stringResource(R.string.conversation_choose_model),
                    onClick = onClick,
                )
                .testTag("composer-model"),
        contentAlignment = Alignment.CenterStart,
    ) {
        Surface(shape = CircleShape, color = pillFill) {
            ModelPillText(label, pillContent)
        }
    }
}

/** Reserve whole effort and window labels, dropping the window and chevron before effort. */
@Composable
private fun ModelPillText(label: ComposerModelLabel, color: Color) {
    Layout(
        modifier =
            Modifier.heightIn(min = 38.dp)
                .padding(horizontal = 8.dp, vertical = 6.dp)
                .clearAndSetSemantics { text = AnnotatedString(label.full) },
        content = {
            Icon(
                painterResource(R.drawable.ic_composer_model),
                null,
                Modifier.size(16.dp),
                tint = color,
            )
            for ((index, part) in
                listOfNotNull(label.model, label.effort, label.window).withIndex()) {
                Text(
                    part,
                    style = MaterialTheme.typography.labelLarge,
                    color = if (index == 0) color else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Icon(Icons.Filled.KeyboardArrowDown, null, Modifier.size(16.dp), tint = color)
        },
    ) { children, constraints ->
        val gap = 4.dp.roundToPx()
        val loose = constraints.copy(minWidth = 0, minHeight = 0)
        var remaining = constraints.maxWidth
        val suffix =
            children
                .subList(2, children.lastIndex)
                .map { it.measure(loose) }
                .takeWhile { part ->
                    val fits = part.width + gap + 24.dp.roundToPx() <= remaining
                    if (fits) remaining -= part.width + gap
                    fits
                }
        val model = children[1].measure(loose.copy(maxWidth = remaining))
        // Decoration never displaces a character of the model or its settings.
        remaining -= model.width
        val chevron = children.last().measure(loose).takeIf { it.width + gap <= remaining }
        if (chevron != null) remaining -= chevron.width + gap
        val icon = children.first().measure(loose).takeIf { it.width + gap <= remaining }
        val parts = listOfNotNull(icon, model) + suffix + listOfNotNull(chevron)
        val height = maxOf(constraints.minHeight, parts.maxOf { it.height })
        val width = parts.sumOf { it.width } + gap * (parts.size - 1)
        layout(maxOf(constraints.minWidth, width), height) {
            var x = 0
            for (part in parts) {
                part.placeRelative(x, (height - part.height) / 2)
                x += part.width + gap
            }
        }
    }
}

@Composable
private fun ComposerStopButton(
    stop: ActionFeedback,
    canStop: Boolean,
    onStop: () -> Unit,
    control: Color,
    controlBorder: Color,
) {
    val colors = MaterialTheme.colorScheme
    val enabled = canStop && stop.canSubmit
    val stopTint = if (enabled) RiverPilotPalette.error else colors.onSurface.copy(alpha = 0.38f)
    val stopFill = if (enabled) control else control.copy(alpha = 0.55f)
    Box(
        modifier =
            Modifier
                .size(RiverPilotMetrics.touchTarget)
                .clip(CircleShape)
                .clickable(enabled = enabled, role = Role.Button, onClick = onStop)
                .testTag("stop")
                .semantics { contentDescription = stop.title("Stop", pending = "Stopping…") },
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            modifier = Modifier.size(34.dp),
            shape = CircleShape,
            color = stopFill,
            border = BorderStroke(1.dp, if (enabled) stopTint else controlBorder),
        ) {
            Box(contentAlignment = Alignment.Center) {
                if (stop.canSubmit) {
                    Box(Modifier.size(11.dp).background(stopTint, RoundedCornerShape(2.dp)))
                } else {
                    CircularProgressIndicator(Modifier.size(18.dp), color = stopTint, strokeWidth = 2.dp)
                }
            }
        }
    }
}

@Composable
private fun ComposerSendButton(
    writtenAnswer: Boolean,
    canSend: Boolean,
    onSend: () -> Unit,
    onQueueAfterTurn: (() -> Unit)?,
    initiallyOpen: Boolean,
) {
    val colors = MaterialTheme.colorScheme
    Box {
        val offersQueue = canSend && onQueueAfterTurn != null
        var menu by remember { mutableStateOf(initiallyOpen) }
        LaunchedEffect(offersQueue) { if (!offersQueue) menu = false }
        val sendLabel = if (writtenAnswer) "Send written answer" else "Send"
        val sendModifier =
            Modifier.size(RiverPilotMetrics.touchTarget)
                .clip(CircleShape)
                .combinedClickable(
                    enabled = canSend,
                    role = Role.Button,
                    onLongClickLabel = if (offersQueue) stringResource(R.string.conversation_send_options) else null,
                    onLongClick = if (offersQueue) ({ menu = true }) else null,
                    onClickLabel = sendLabel,
                    onClick = onSend,
                )
                .testTag("send")
        Box(sendModifier, contentAlignment = Alignment.Center) {
            Box(
                Modifier.size(40.dp).background(ConversationColors.send.copy(alpha = if (canSend) 1f else 0.48f), CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    painterResource(R.drawable.ic_thread_arrow_up),
                    sendLabel,
                    Modifier.size(20.dp),
                    tint = colors.onPrimary,
                )
            }
        }
        if (onQueueAfterTurn != null && canSend) {
            PilotMenu(menu, { menu = false }) {
                PilotMenuItem(
                    ThreadGlyph.Clock, stringResource(R.string.conversation_send_after_turn),
                    onClick = { menu = false; onQueueAfterTurn() },
                    modifier = Modifier.testTag("send-after-turn"),
                )
                PilotMenuItem(
                    ThreadGlyph.Up, stringResource(R.string.conversation_steer_now),
                    onClick = { menu = false; onSend() },
                    modifier = Modifier.testTag("send-steer-now"),
                )
            }
        }
    }
}
