package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role

@Composable
internal fun ThreadNotificationSettings(model: AppModel) {
    val context = LocalContext.current
    val alerts = model.alerts
    var blocked by rememberSaveable { mutableStateOf(false) }
    val permission =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) alerts.choose(true)
            blocked = !alerts.enabled
        }
    SettingsSection(
        stringResource(R.string.thread_alerts),
        stringResource(R.string.thread_alerts_summary),
    ) {
        SettingsRow(
            Modifier.testTag("thread-alerts").toggleable(alerts.enabled, role = Role.Switch) { on ->
                blocked = false
                if (
                    on &&
                        Build.VERSION.SDK_INT >= 33 &&
                        context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                            PackageManager.PERMISSION_GRANTED
                ) {
                    permission.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else {
                    alerts.choose(on)
                    blocked = on && !alerts.enabled
                }
            }
        ) {
            Text(stringResource(R.string.thread_alerts_setting), Modifier.weight(1f))
            Switch(checked = alerts.enabled, onCheckedChange = null)
        }
        if (blocked) {
            TextButton(
                onClick = {
                    val settings =
                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                    context.startActivity(settings)
                }
            ) {
                Text(stringResource(R.string.thread_alerts_blocked))
            }
        }
    }
}
