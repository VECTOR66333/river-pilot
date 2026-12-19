package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.ConnectionState
import ai.river.pilot.kit.HostState
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.placementActions
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle

/** Only offer reversible moves here. Older hosts keep their confirmation flow in the list. */
@Composable
internal fun ConversationActions(
    model: AppModel,
    host: HostState,
    thread: RiverPilotThread,
    connection: ConnectionState,
    transientInput: Boolean,
    dismiss: () -> Unit,
    onPlacementMove: () -> Unit,
    onForceStop: () -> Unit,
) {
    val key = ThreadKey(host.id, thread.id)
    val connections by model.store.hostConnections.collectAsStateWithLifecycle()
    val statuses by model.pairingStatuses.collectAsStateWithLifecycle()
    val online = isHostConnected(host, connection, connections, statuses)
    val history = model.store.placementUndo
    val moves by history.moves.collectAsStateWithLifecycle()
    val snapshot = host.snapshot
    val actions =
        if (
            online &&
                host.hasCurrentSnapshot &&
                snapshot?.capabilities?.placementUndo == true &&
                snapshot.threads.any { it.id == thread.id } &&
                moves.none { it.key == key && (it.pending || it.undoing) }
        ) {
            placementActions(
                    thread,
                    canEditPlacement = true,
                    pendingApproval = thread.id in snapshot.threadsWithApproval,
                )
                .filterNot { it.placement == Placement.Active }
        } else emptyList()
    if (actions.isEmpty() && !thread.isRunning) return
    HorizontalDivider()
    for (action in actions) {
        val target = action.placement
        val enabled = action.enabled && !transientInput
        DropdownMenuItem(
            text = {
                Text(
                    placementLabel(target),
                    color =
                        if (enabled && target == Placement.Retired) MaterialTheme.colorScheme.error
                        else LocalContentColor.current,
                )
            },
            enabled = enabled,
            onClick = {
                dismiss()
                history.place(key, thread.placement, target, model::hasUnsentWork)
                // The thread list owns pending feedback, failures, and Undo.
                onPlacementMove()
            },
            modifier = Modifier.testTag("chat-placement-$target"),
        )
    }
    if (thread.isRunning)
        ForceStopMenuItem(online) {
            dismiss()
            onForceStop()
        }
}

@Composable
internal fun ForceStopMenuItem(online: Boolean, onForceStop: () -> Unit) {
    DropdownMenuItem(
        text = {
            Text(
                stringResource(R.string.conversation_force_stop),
                color = if (online) MaterialTheme.colorScheme.error else LocalContentColor.current,
            )
        },
        onClick = onForceStop,
        enabled = online,
        modifier = Modifier.testTag("force-stop"),
    )
}
