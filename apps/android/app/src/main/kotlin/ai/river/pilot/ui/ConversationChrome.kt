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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.lerp
import androidx.compose.ui.util.lerp

internal object ConversationColors {
    private val dark: Boolean @Composable get() = MaterialTheme.colorScheme.surface.luminance() < 0.5f
    val page: Color @Composable get() = RiverPilotPalette.colors.canvas
    val bubble: Color @Composable get() = RiverPilotPalette.colors.selected
    val card: Color @Composable get() = LocalPilotColors.current?.card ?: if (dark) Color(0xFF222222) else Color.White
    val control: Color @Composable get() = LocalPilotColors.current?.inset ?: if (dark) Color(0xFF303030) else Color(0xFFF5F5F3)
    val controlBorder: Color @Composable get() = LocalPilotColors.current?.border ?: if (dark) Color(0xFF444444) else Color(0xFFDCDED9)
    val answer: Color @Composable get() = if (dark) Color(0xFF1B2433) else Color(0xFFF5F9FF)
    val answerBorder: Color @Composable get() = RiverPilotPalette.unread.copy(alpha = if (dark) 0.35f else 0.30f)
    val code: Color @Composable get() = LocalPilotColors.current?.inset ?: if (dark) Color(0xFF2B2B2B) else Color(0xFFF0F0EE)
    val send: Color @Composable get() = RiverPilotPalette.colors.accent
}

/**
 * Concise single-line label for the composer's inline model pill.
 * Strips any leading provider path (e.g. `openai/gpt-6-astra` -> `gpt-6-astra`),
 * falls back to [fallback] when blank, and appends explicit effort and context window.
 */
internal fun composerModelLabel(
    model: String,
    effort: String?,
    contextWindow: Long?,
    fallback: String,
): String {
    val trimmed = model.trim()
    val shortModel = trimmed.substringAfterLast('/').trim().ifEmpty { trimmed.ifEmpty { fallback } }
    return buildList {
        add(shortModel)
        effort?.trim()?.takeIf { it.isNotEmpty() }?.let(::add)
        contextWindow?.takeIf { it > 0 }?.let { add(ModelList.windowLabel(it)) }
    }.joinToString(" · ")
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
        val page = ConversationColors.page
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
    modelLabel: String? = null, canChooseModel: Boolean = false, onChooseModel: (() -> Unit)? = null,
    /** Keeps the composer expanded while an associated modal (such as the model sheet) is open. */
    keepExpanded: Boolean = false,
    dictation: Dictation? = null,
    onQueueAfterTurn: (() -> Unit)? = null,
    composerFocus: FocusRequester = remember { FocusRequester() },
) {
    LocalChatRecompositionObserver.current?.let { observer ->
        SideEffect { observer.onComposerComposed() }
    }
    val session = dictation?.session
    var showedMic by remember { mutableStateOf(false) }
    dictation?.problem?.let { problem ->
        DictationProblem(problem)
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
    BoxWithConstraints(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp)) {
        val innerMaxHeight = (maxHeight - 8.dp).coerceAtLeast(0.dp)
        val canFitTwoRows = innerMaxHeight >= RiverPilotMetrics.touchTarget * 2
        val expanded = canFitTwoRows && (session != null || showModelPill && (focused || text.isNotEmpty() || keepExpanded))
        val progress by animateFloatAsState(
            targetValue = if (expanded) 1f else 0f,
            animationSpec = spring(dampingRatio = Spring.DampingRatioNoBouncy, stiffness = 550f),
            label = "composerExpand",
        )
        val p = if (canFitTwoRows) progress.coerceIn(0f, 1f) else 0f
        val maxHeightPx = with(density) { (maxHeight / 2).roundToPx() }
        Surface(
            shape = RoundedCornerShape(lerp(20.dp, 16.dp, p)),
            color = ConversationColors.card,
            contentColor = colors.onSurface,
            border = BorderStroke(1.dp, controlBorder),
            shadowElevation = 1.dp,
        ) {
            Layout(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 6.dp, vertical = 4.dp),
                content = {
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
                                controlBorder = controlBorder,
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
                            if (dictation != null && (session != null || editable && dictation.prepared != null)) {
                                SideEffect { showedMic = true }
                                DictationButton(dictation)
                            } else if (showedMic || dictation?.unavailable == false) {
                                // Reserve the slot during preflight and never put Stop under a second tap.
                                Spacer(Modifier.size(RiverPilotMetrics.touchTarget))
                            }
                            ComposerSendButton(writtenAnswer, canSend && session == null, onSend, onQueueAfterTurn)
                        }
                    }
                },
            ) { measurables, constraints ->
                val width = constraints.maxWidth
                val minTouch = RiverPilotMetrics.touchTarget.roundToPx()
                val gap = 4.dp.roundToPx()
                val incomingMaxH = if (constraints.hasBoundedHeight) constraints.maxHeight else Int.MAX_VALUE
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
                        .coerceIn(constraints.minHeight.coerceAtMost(incomingMaxH), incomingMaxH)

                layout(width, totalH) {
                    val textX = lerp(attachW, 0, effectiveP)
                    val textY0 = (totalH - textField.height).coerceAtLeast(0)
                    val textY = lerp(textY0, 0, effectiveP)
                    textField.placeRelative(textX, textY)

                    if (modelPill != null && effectiveP > 0.01f) {
                        val pillY = (totalH - bottomRowH + (bottomRowH - modelPill.height) / 2).coerceIn(0, (totalH - modelPill.height).coerceAtLeast(0))
                        modelPill.placeRelative(pillLeft, pillY, zIndex = 0f)
                    }
                    if (attach != null) {
                        val attachY = (totalH - bottomRowH + (bottomRowH - attachH) / 2).coerceIn(0, (totalH - attachH).coerceAtLeast(0))
                        attach.placeRelative(0, attachY, zIndex = 1f)
                    }
                    val trailingY = (totalH - bottomRowH + (bottomRowH - trailing.height) / 2).coerceIn(0, (totalH - trailing.height).coerceAtLeast(0))
                    trailing.placeRelative(width - trailing.width, trailingY, zIndex = 1f)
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
                    Text(placeholder, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
                }
                field()
            }
        },
    )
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
            Modifier.size(24.dp),
            tint = attachTint,
        )
    }
}

@Composable
private fun ComposerModelPill(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit,
    control: Color,
    controlBorder: Color,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    val pillFill = if (enabled) control else control.copy(alpha = 0.55f)
    val pillContent = if (enabled) colors.onSurface else colors.onSurface.copy(alpha = 0.38f)
    val pillChevron = if (enabled) colors.onSurfaceVariant else colors.onSurface.copy(alpha = 0.38f)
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
        Surface(
            shape = CircleShape,
            color = pillFill,
            border = BorderStroke(0.5.dp, controlBorder),
        ) {
            Row(
                Modifier
                    .heightIn(min = 34.dp)
                    .padding(start = 12.dp, end = 10.dp, top = 6.dp, bottom = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Icon(
                    painterResource(R.drawable.ic_composer_model),
                    contentDescription = null,
                    modifier = Modifier.size(16.dp),
                    tint = pillContent,
                )
                Text(
                    text = label,
                    modifier = Modifier.weight(1f, fill = false),
                    style = MaterialTheme.typography.labelLarge,
                    color = pillContent,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
                Icon(
                    Icons.Filled.KeyboardArrowDown,
                    contentDescription = null,
                    modifier = Modifier.size(16.dp),
                    tint = pillChevron,
                )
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
    val stopTint = if (enabled) colors.onSurface else colors.onSurface.copy(alpha = 0.38f)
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
            border = BorderStroke(1.dp, controlBorder),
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
) {
    val colors = MaterialTheme.colorScheme
    Box {
        val offersQueue = canSend && onQueueAfterTurn != null
        var menu by remember(offersQueue) { mutableStateOf(false) }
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
                Modifier.size(36.dp).background(ConversationColors.send.copy(alpha = if (canSend) 1f else 0.48f), CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    painterResource(R.drawable.ic_thread_arrow_up),
                    sendLabel,
                    Modifier.size(18.dp),
                    tint = colors.onPrimary,
                )
            }
        }
        if (onQueueAfterTurn != null && canSend) {
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.conversation_send_after_turn)) },
                    onClick = { menu = false; onQueueAfterTurn() },
                    modifier = Modifier.testTag("send-after-turn"),
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.conversation_steer_now)) },
                    onClick = { menu = false; onSend() },
                    modifier = Modifier.testTag("send-steer-now"),
                )
            }
        }
    }
}
