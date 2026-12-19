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
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect

@Composable
internal fun ThreadNotificationSettings(model: AppModel) {
    val context = LocalContext.current
    val alerts = model.alerts
    var allowed by remember(alerts) { mutableStateOf(alerts.allowed()) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { allowed = alerts.allowed() }
    val permission =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) alerts.choose(true)
            allowed = alerts.allowed()
        }
    ThreadNotificationControls(
        allowed = allowed,
        enabled = alerts.enabled,
        needsYou = alerts.needsYou,
        replies = alerts.finishedReplies,
        onEnable = { on ->
            if (
                on &&
                    Build.VERSION.SDK_INT >= 33 &&
                    context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                        PackageManager.PERMISSION_GRANTED
            ) {
                permission.launch(Manifest.permission.POST_NOTIFICATIONS)
            } else {
                alerts.choose(on)
                allowed = alerts.allowed()
            }
        },
        onNeedsYou = { alerts.categories(it, alerts.finishedReplies) },
        onReplies = { alerts.categories(alerts.needsYou, it) },
        onSettings = {
            val settings =
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            context.startActivity(settings)
        },
    )
}

@Composable
internal fun ThreadNotificationControls(
    allowed: Boolean,
    enabled: Boolean,
    needsYou: Boolean,
    replies: Boolean,
    onEnable: (Boolean) -> Unit,
    onNeedsYou: (Boolean) -> Unit,
    onReplies: (Boolean) -> Unit,
    onSettings: () -> Unit,
) {
    SettingsSection(
        stringResource(R.string.thread_alerts),
        stringResource(R.string.thread_alerts_summary),
    ) {
        SettingsRow(
            Modifier.testTag("thread-alerts")
                .toggleable(enabled, role = Role.Switch, onValueChange = onEnable)
        ) {
            Column(Modifier.weight(1f)) {
                Text(stringResource(R.string.thread_alerts_master))
                Text(
                    stringResource(
                        if (allowed) R.string.settings_alerts_allowed
                        else R.string.settings_alerts_not_allowed
                    ),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(checked = enabled, onCheckedChange = null)
        }
        if (enabled) {
            AlertSwitch("notify-needs-you", R.string.thread_alerts_needs_you, needsYou, onNeedsYou)
            AlertSwitch(
                "notify-replies",
                R.string.thread_alerts_finished_replies,
                replies,
                onReplies,
            )
        }
        if (!allowed) {
            TextButton(onClick = onSettings) {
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
internal fun ThreadNotificationMenuItem(onClick: () -> Unit) {
    DropdownMenuItem(
        text = { Text(stringResource(R.string.thread_alerts)) },
        onClick = onClick,
        modifier = Modifier.testTag("row-thread-alerts"),
    )
}

@Composable
internal fun ThreadNotificationDialog(alerts: ThreadAlerts, key: ThreadKey, dismiss: () -> Unit) {
    val selected = alerts.choice(key) ?: return
    ThreadNotificationChoices(selected, alerts.enabled, { alerts.choose(key, it) }, dismiss)
}

@Composable
internal fun ThreadNotificationChoices(
    selected: ThreadAlertChoice,
    enabled: Boolean,
    choose: (ThreadAlertChoice) -> Unit,
    dismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(stringResource(R.string.thread_alerts)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
                Text(
                    stringResource(
                        if (enabled) R.string.thread_alerts_choices else R.string.thread_alerts_off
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
                            choose(choice)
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
