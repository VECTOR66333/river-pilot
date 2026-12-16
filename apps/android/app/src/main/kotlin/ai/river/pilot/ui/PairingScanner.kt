package ai.river.pilot.ui

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Rect
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BarcodeFormat
import com.journeyapps.barcodescanner.BarcodeCallback
import com.journeyapps.barcodescanner.BarcodeResult
import com.journeyapps.barcodescanner.BarcodeView
import com.journeyapps.barcodescanner.DefaultDecoderFactory
import com.journeyapps.barcodescanner.Size as ZxingSize

/**
 * What the camera reads, sorted: a pairing link once, however long the code stays in view, and any
 * other code as not ours.
 */
internal class PairingScans {
    sealed interface Reading {
        data class Link(val value: String) : Reading

        data object NotPairing : Reading

        /** The code just read, still in view. */
        data object Seen : Reading
    }

    private var last: String? = null

    /** Whether the code last read was a pairing link, which is not taken again by itself. */
    val holdsLink: Boolean
        get() = last?.let(::isLink) == true

    fun read(text: String): Reading {
        if (text == last) return Reading.Seen
        last = text
        return if (isLink(text)) Reading.Link(text) else Reading.NotPairing
    }

    /** Takes the same code again: the user cancelled, or asked to try again. */
    fun reset() {
        last = null
    }

    companion object {
        private fun isLink(text: String): Boolean = text.lowercase().startsWith("river-pilot:")
    }
}

/** Whether this phone can scan. */
internal enum class PairingCameraState {
    /** The user has not answered Android's camera permission prompt yet. */
    Asking,
    Ready,

    /** The user, or a restriction, keeps the camera from River Pilot. */
    Refused,

    /** No camera hardware here. */
    Missing,
}

/** Test-only override for camera availability and preview rendering under Robolectric. */
internal class PairingCameraTestOverride(
    val state: PairingCameraState,
    val onRunningChanged: (Boolean) -> Unit = {},
    val onFramingRectChanged: (Rect?) -> Unit = {},
    val scannerContent: (@Composable (running: Boolean, onCode: (String) -> Unit) -> Unit)? = null,
)

/**
 * [BarcodeView] whose decode crop tracks the Compose finder box rather than centering in the full
 * viewport behind the footer.
 */
internal class AlignedBarcodeView(context: Context) : BarcodeView(context) {
    private var continuousCallback: BarcodeCallback? = null

    var targetFramingRect: Rect? = null
        set(value) {
            if (field == value) return
            field = value?.let(::Rect)
            requestLayout()
            val activeCallback = continuousCallback
            if (isPreviewActive && activeCallback != null) {
                decodeContinuous(activeCallback)
            }
        }

    fun startContinuous(callback: BarcodeCallback) {
        continuousCallback = callback
        decodeContinuous(callback)
    }

    override fun stopDecoding() {
        continuousCallback = null
        super.stopDecoding()
    }

    public override fun calculateFramingRect(container: Rect, surface: Rect): Rect {
        val target = targetFramingRect
        if (target != null && !target.isEmpty) {
            val aligned = Rect(target)
            if (aligned.intersect(container) && aligned.intersect(surface)) {
                return aligned
            }
        }
        return super.calculateFramingRect(container, surface)
    }

    /**
     * Maps [targetFramingRect] into camera preview coordinates on demand so shifting the Compose
     * finder (e.g. when the footer grows) updates [BarcodeView]'s decoder crop immediately rather
     * than reusing the rect cached during `previewSized()`.
     */
    override fun getPreviewFramingRect(): Rect? {
        val preview = previewSize
        val target = targetFramingRect
        if (preview != null && target != null && !target.isEmpty && width > 0 && height > 0) {
            val mapped =
                mapFinderToPreviewRect(
                    target = target,
                    viewWidth = width,
                    viewHeight = height,
                    preview = preview,
                    surface = previewScalingStrategy.scalePreview(preview, ZxingSize(width, height)),
                )
            if (mapped != null) return mapped
        }
        return super.getPreviewFramingRect()
    }

    internal companion object {
        fun mapFinderToPreviewRect(
            target: Rect,
            viewWidth: Int,
            viewHeight: Int,
            preview: ZxingSize,
            surface: Rect,
        ): Rect? {
            if (viewWidth <= 0 || viewHeight <= 0 || preview.width <= 0 || preview.height <= 0) {
                return null
            }
            val surfaceW = surface.width()
            val surfaceH = surface.height()
            if (surfaceW <= 0 || surfaceH <= 0) return null
            val container = Rect(0, 0, viewWidth, viewHeight)
            val aligned = Rect(target)
            if (!aligned.intersect(container) || !aligned.intersect(surface)) return null
            val left =
                ((aligned.left - surface.left) * preview.width / surfaceW).coerceIn(
                    0,
                    preview.width,
                )
            val right =
                ((aligned.right - surface.left) * preview.width / surfaceW).coerceIn(
                    0,
                    preview.width,
                )
            val top =
                ((aligned.top - surface.top) * preview.height / surfaceH).coerceIn(
                    0,
                    preview.height,
                )
            val bottom =
                ((aligned.bottom - surface.top) * preview.height / surfaceH).coerceIn(
                    0,
                    preview.height,
                )
            return if (right > left && bottom > top) Rect(left, top, right, bottom) else null
        }
    }
}

internal val LocalPairingCameraTestOverride =
    staticCompositionLocalOf<PairingCameraTestOverride?> { null }

/** Resolves camera availability and requests `CAMERA` permission when needed. */
@Composable
internal fun rememberPairingCameraState(): PairingCameraState {
    val override = LocalPairingCameraTestOverride.current
    if (override != null) return override.state

    val context = LocalContext.current
    val hasHardware =
        remember(context) {
            context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)
        }
    var state by
        remember(hasHardware) {
            mutableStateOf(
                when {
                    !hasHardware -> PairingCameraState.Missing
                    ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                        PackageManager.PERMISSION_GRANTED -> PairingCameraState.Ready
                    else -> PairingCameraState.Asking
                }
            )
        }
    val permissionLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            state = if (granted) PairingCameraState.Ready else PairingCameraState.Refused
        }
    LaunchedEffect(hasHardware, state) {
        if (hasHardware && state == PairingCameraState.Asking) {
            permissionLauncher.launch(Manifest.permission.CAMERA)
        }
    }
    // Re-check permission when returning from system Settings.
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, hasHardware) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME && hasHardware) {
                val granted =
                    ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                        PackageManager.PERMISSION_GRANTED
                if (granted) state = PairingCameraState.Ready
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    return state
}

/**
 * Live back-camera QR scanner embedded in the scan step. Frames stay on the phone: nothing is
 * recorded, and only a QR code's text leaves here. Stops immediately when `running` becomes false,
 * when the Activity pauses, or when this composable leaves composition (e.g. switching to Paste).
 */
@Composable
internal fun PairingCameraPreview(
    running: Boolean,
    onCode: (String) -> Unit,
    modifier: Modifier = Modifier,
    framingRect: Rect? = null,
) {
    val override = LocalPairingCameraTestOverride.current
    if (override != null) {
        DisposableEffect(running) {
            override.onRunningChanged(running)
            onDispose { override.onRunningChanged(false) }
        }
        LaunchedEffect(framingRect) { override.onFramingRectChanged(framingRect) }
        Box(modifier.fillMaxSize()) { override.scannerContent?.invoke(running, onCode) }
        return
    }

    val latestOnCode by rememberUpdatedState(onCode)
    val latestRunning by rememberUpdatedState(running)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var lifecycleResumed by remember {
        mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
    }
    val latestResumed by rememberUpdatedState(lifecycleResumed)
    var barcodeView by remember { mutableStateOf<AlignedBarcodeView?>(null) }
    val disposed = remember { java.util.concurrent.atomic.AtomicBoolean(false) }

    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> {
                    lifecycleResumed = true
                    if (latestRunning && !disposed.get()) barcodeView?.resume()
                }
                Lifecycle.Event.ON_PAUSE,
                Lifecycle.Event.ON_STOP -> {
                    lifecycleResumed = false
                    barcodeView?.pause()
                }
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            disposed.set(true)
            lifecycle.removeObserver(observer)
            barcodeView?.stopDecoding()
            barcodeView?.pause()
        }
    }

    val active = running && lifecycleResumed
    AndroidView(
        modifier = modifier.fillMaxSize(),
        factory = { ctx ->
            AlignedBarcodeView(ctx).apply {
                decoderFactory = DefaultDecoderFactory(listOf(BarcodeFormat.QR_CODE))
                cameraSettings.isAutoFocusEnabled = true
                targetFramingRect = framingRect
                startContinuous(
                    object : BarcodeCallback {
                        override fun barcodeResult(result: BarcodeResult?) {
                            val text = result?.text ?: return
                            if (!disposed.get() && latestRunning && latestResumed) {
                                latestOnCode(text)
                            }
                        }
                    }
                )
                barcodeView = this
                if (active) resume()
            }
        },
        update = { view ->
            barcodeView = view
            view.targetFramingRect = framingRect
            if (active) view.resume() else view.pause()
        },
        onRelease = { view ->
            disposed.set(true)
            view.stopDecoding()
            view.pause()
            if (barcodeView === view) barcodeView = null
        },
    )
}
