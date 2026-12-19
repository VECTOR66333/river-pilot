package ai.river.pilot

import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobInfo
import android.net.ConnectivityManager

internal fun ConnectivityManager.watchDefaultNetwork(
    callback: ConnectivityManager.NetworkCallback
) = registerDefaultNetworkCallback(callback)

internal fun JobInfo.Builder.persistAcrossBoots(): JobInfo.Builder = setPersisted(true)

internal fun NotificationManager.postThreadAlert(token: String, note: Notification) =
    notify(token, 0, note)
