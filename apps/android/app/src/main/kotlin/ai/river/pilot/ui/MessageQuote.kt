package ai.river.pilot.ui

import ai.river.pilot.R
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import android.content.ClipData
import android.content.ClipboardManager
import android.icu.text.BreakIterator
import androidx.compose.foundation.text.contextmenu.builder.item
import androidx.compose.foundation.text.contextmenu.modifier.appendTextContextMenuComponents
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics

/** Clip at a grapheme boundary, including for combined emoji and decomposed letters. */
internal fun String.preview(limit: Int): String {
    if (length <= limit) return this
    val boundaries = BreakIterator.getCharacterInstance()
    boundaries.setText(this)
    val end = boundaries.next(limit)
    return if (end == BreakIterator.DONE || end == length) this
    else substring(0, end).trimEnd() + "…"
}

internal fun appendQuote(draft: String, text: String, header: String): String {
    val passage = text.trim().preview(1200)
    if (passage.isEmpty()) return draft
    return buildString {
        if (draft.isNotBlank()) {
            append(draft)
            if (!draft.endsWith('\n')) append('\n')
            if (!draft.endsWith("\n\n")) append('\n')
        }
        if (header.isNotEmpty()) appendLine(header)
        passage.lineSequence().forEach { appendLine(if (it.isEmpty()) ">" else "> $it") }
        append('\n')
    }
}

/**
 * Extend Android's selection menu instead of intercepting long presses on links or selectable text.
 */
@Composable
internal fun Modifier.messageActions(
    message: Item,
    fromTitle: String?,
    onQuote: ((String, String) -> Unit)?,
): Modifier {
    if (onQuote == null || message.isQuestionReply) return this
    val text = message.message?.page?.text ?: message.shownText
    if (text.isBlank()) return this
    val source =
        when {
            message.kind == ItemKind.Assistant -> stringResource(R.string.quote_assistant)
            message.from != null || message.kind == ItemKind.Peer ->
                fromTitle ?: stringResource(R.string.quote_peer)
            else -> stringResource(R.string.quote_user)
        }
    val header = stringResource(R.string.quote_header, source)
    val label = stringResource(R.string.quote_in_chat)
    val context = LocalContext.current
    val copyLabel = stringResource(R.string.copy_message)
    val copy = {
        runCatching {
                context
                    .getSystemService(ClipboardManager::class.java)
                    .setPrimaryClip(ClipData.newPlainText(source, text))
            }
            .isSuccess
    }
    val quote = { onQuote(text, header) }
    return testTag("message-${message.id}")
        .appendTextContextMenuComponents {
            // Android's Copy takes the selection. Keep copying the whole Markdown source too.
            item(key = "copy-message", label = copyLabel) {
                copy()
                close()
            }
            item(key = "quote-message", label = label) {
                quote()
                close()
            }
        }
        .semantics {
            customActions =
                listOf(
                    CustomAccessibilityAction(copyLabel, copy),
                    CustomAccessibilityAction(label) {
                        quote()
                        true
                    },
                )
        }
}
