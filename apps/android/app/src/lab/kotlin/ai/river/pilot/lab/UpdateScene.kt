package ai.river.pilot.lab

import ai.river.pilot.kit.AvailableRelease
import ai.river.pilot.kit.UpdateState
import ai.river.pilot.ui.RiverPilotMetrics
import ai.river.pilot.ui.SettingsSection
import ai.river.pilot.ui.UpdateBannerContent
import ai.river.pilot.ui.UpdatesSettingsContent
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import kotlinx.coroutines.delay

private val release = AvailableRelease(124, "0".repeat(64), "https://example.invalid/preview.apk")
private val permission = UpdateState.NeedsInstallPermission(release, "preview.apk")
private val confirmation = UpdateState.NeedsConfirmation(release, 1)

@Composable
internal fun UpdateScene(id: String) {
    var state by remember {
        mutableStateOf<UpdateState>(
            when (id) {
                "update-available" -> UpdateState.Available(release)
                "update-download" -> UpdateState.Downloading(release, 12_000_000, 32_000_000)
                "update-permission" -> permission
                "update-confirm" -> confirmation
                "update-installing" -> UpdateState.Installing(release)
                "update-failed" ->
                    UpdateState.Failed("Download interrupted. Check your connection.", release)
                else -> error("Unknown update scene: $id")
            }
        )
    }
    var dismissed by remember { mutableStateOf(false) }
    var autoCheck by remember { mutableStateOf(true) }
    var started by remember { mutableStateOf(false) }
    // Only user-initiated transitions advance; directly opened progress states stay reproducible.
    LaunchedEffect(state) {
        if (started) {
            when (state) {
                is UpdateState.Downloading -> {
                    delay(1_500)
                    state = permission
                }
                is UpdateState.Installing -> {
                    delay(1_500)
                    state = UpdateState.UpToDate
                }
                else -> Unit
            }
        }
    }
    fun install() {
        started = true
        dismissed = false
        state =
            when (state) {
                is UpdateState.NeedsInstallPermission -> confirmation
                is UpdateState.NeedsConfirmation -> UpdateState.Installing(release)
                else -> UpdateState.Downloading(release, 12_000_000, 32_000_000)
            }
    }
    fun cancel() {
        state = UpdateState.Available(release)
    }

    Column(Modifier.statusBarsPadding().verticalScroll(rememberScrollState())) {
        if (!dismissed && state != UpdateState.UpToDate) {
            UpdateBannerContent(
                state,
                onDismiss = { dismissed = true },
                onInstall = ::install,
                onCancel = ::cancel,
            )
        }
        Column(Modifier.padding(RiverPilotMetrics.pageMargin)) {
            SettingsSection {
                UpdatesSettingsContent(
                    state = state,
                    currentVersionCode = 123,
                    autoCheckEnabled = autoCheck,
                    onAutoCheck = { autoCheck = it },
                    onCheck = { state = UpdateState.Available(release) },
                    onInstall = ::install,
                    onCancel = ::cancel,
                )
            }
        }
    }
}
