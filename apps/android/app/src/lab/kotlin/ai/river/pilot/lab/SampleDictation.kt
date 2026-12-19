package ai.river.pilot.lab

import ai.river.pilot.R
import ai.river.pilot.ui.DictationControls
import ai.river.pilot.ui.Recording
import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** The microphone, its permission and the recognition result are local to one conversation. */
internal class SampleDictation(
    id: String,
    private val now: Long,
    private val accept: (String) -> Unit,
) : DictationControls {
    override val ready = true
    override val unavailable = false
    override var doneTapAt: Long? = null
    private var permitted = id != "dictation-denied"
    override var problem by
        mutableStateOf(
            when (id) {
                "dictation-denied" -> R.string.dictation_permission
                "dictation-failed" -> R.string.dictation_failed
                else -> null
            }
        )
    override var session by
        mutableStateOf<Recording?>(
            when (id) {
                "dictation-listening" -> SampleRecording()
                "dictation-review" -> SampleRecording(review = true)
                else -> null
            }
        )
        private set

    override fun canPress(context: Context) = permitted

    override fun openSettings(context: Context) {
        permitted = true
        problem = null
    }

    override fun begin(pressed: Boolean) {
        problem = if (permitted) null else R.string.dictation_permission
        if (permitted) session = SampleRecording(pressed = pressed)
    }

    private inner class SampleRecording(
        override var pressed: Boolean = false,
        review: Boolean = false,
    ) : Recording {
        override val startedAt = now - 4000L
        override val finishing = false
        override val partial = "Check the final run"
        override val finalText = if (review) "$partial before sharing the report." else null
        override val level = 0.6f

        override fun release(held: Boolean) {
            pressed = false
            if (held) finish()
        }

        override fun finish() {
            accept(finalText ?: partial)
            cancel()
        }

        override fun cancel(message: Int?) {
            session = null
            problem = message
        }
    }
}
