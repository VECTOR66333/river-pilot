package ai.river.pilot

import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobInfo
import android.net.ConnectivityManager

// Reaching the paired runtime is a scene bug, not a successful simulated interaction.
internal fun ConnectivityManager.watchDefaultNetwork(
    callback: ConnectivityManager.NetworkCallback
): Unit = error("Lab attempted to monitor connectivity")

internal fun JobInfo.Builder.persistAcrossBoots(): JobInfo.Builder =
    error("Lab attempted to schedule background refresh")

internal fun NotificationManager.postThreadAlert(token: String, note: Notification): Unit =
    error("Lab attempted to post a notification")
