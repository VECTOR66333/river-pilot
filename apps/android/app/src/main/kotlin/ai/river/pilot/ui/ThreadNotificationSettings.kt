package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.ThreadAlertChoice
import ai.river.pilot.ThreadAlerts
import ai.river.pilot.kit.ThreadKey
import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.RadioButton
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
            Text(stringResource(R.string.thread_alerts_master), Modifier.weight(1f))
            Switch(checked = alerts.enabled, onCheckedChange = null)
        }
        if (alerts.enabled) {
            AlertSwitch("notify-needs-you", R.string.thread_alerts_needs_you, alerts.needsYou) {
                alerts.categories(it, alerts.finishedReplies)
            }
            AlertSwitch(
                "notify-replies",
                R.string.thread_alerts_finished_replies,
                alerts.finishedReplies,
            ) {
                alerts.categories(alerts.needsYou, it)
            }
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

@Composable
private fun AlertSwitch(tag: String, label: Int, checked: Boolean, onChange: (Boolean) -> Unit) {
    SettingsDivider()
    SettingsRow(
        Modifier.testTag(tag).toggleable(checked, role = Role.Switch, onValueChange = onChange)
    ) {
        Text(stringResource(label), Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = null)
    }
}

@Composable
internal fun ThreadNotificationDialog(alerts: ThreadAlerts, key: ThreadKey, dismiss: () -> Unit) {
    val selected = alerts.choice(key) ?: return
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(stringResource(R.string.thread_alerts)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
                Text(
                    stringResource(
                        if (alerts.enabled) R.string.thread_alerts_choices
                        else R.string.thread_alerts_off
                    )
                )
                for (choice in ThreadAlertChoice.entries) {
                    val label =
                        when (choice) {
                            ThreadAlertChoice.Default -> R.string.thread_alerts_default
                            ThreadAlertChoice.Always -> R.string.thread_alerts_always
                            ThreadAlertChoice.Mute -> R.string.thread_alerts_mute
                        }
                    SettingsRow(
                        Modifier.testTag("thread-alert-$choice").selectable(
                            selected == choice,
                            role = Role.RadioButton,
                        ) {
                            alerts.choose(key, choice)
                            dismiss()
                        }
                    ) {
                        RadioButton(selected == choice, onClick = null)
                        Text(stringResource(label))
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = dismiss) { Text(stringResource(R.string.common_cancel)) }
        },
    )
}
