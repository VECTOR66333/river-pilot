package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.Action
import ai.river.pilot.kit.ModelList
import ai.river.pilot.kit.ModelSettings
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadKey
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalBottomSheetProperties
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.Icon
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

internal sealed interface ModelCatalog {
    data object Loading : ModelCatalog

    data class Failed(val reason: String) : ModelCatalog

    data class Loaded(val list: ModelList) : ModelCatalog
}

/**
 * The thread's model, reasoning effort and context window, as the desktop's picker offers them.
 * The choices come from the thread's computer when the sheet opens; Apply sends all three at once.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ModelSheet(
    model: AppModel,
    key: ThreadKey,
    thread: RiverPilotThread,
    onDismiss: () -> Unit,
) {
    ModelPicker(model, key.host, thread, null, onDismiss) { picked ->
        model.store.act(key.host, Action.SetModel(key.thread, picked.model, picked.effort, picked.contextWindow))
    }
}

/** Applying to a new draft is local; an existing thread must wait for its computer. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ModelPicker(
    model: AppModel,
    host: String,
    thread: RiverPilotThread?,
    initial: ModelSettings?,
    onDismiss: () -> Unit,
    reset: (() -> Unit)? = null,
    apply: suspend (ModelSettings) -> Boolean,
) {
    val key = host to thread?.id
    val store = model.store
    var catalog by remember(key) { mutableStateOf<ModelCatalog>(ModelCatalog.Loading) }
    var attempt by remember(key) { mutableIntStateOf(0) }
    LaunchedEffect(key, attempt) {
        catalog = ModelCatalog.Loading
        catalog =
            try {
                ModelCatalog.Loaded(store.models(host))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                store.error.value = failure.message
                ModelCatalog.Failed(failure.message ?: "The computer did not answer.")
            }
    }
    ModelPickerContent(key, catalog, thread, initial, onDismiss, reset, retry = { attempt++ }, apply = apply)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ModelPickerContent(
    key: Pair<String, String?>,
    catalog: ModelCatalog,
    thread: RiverPilotThread?,
    initial: ModelSettings?,
    onDismiss: () -> Unit,
    reset: (() -> Unit)?,
    retry: () -> Unit,
    initialSelection: ModelSettings? = null,
    initialQuery: String = "",
    apply: suspend (ModelSettings) -> Boolean,
) {
    val scope = rememberCoroutineScope()
    var chosen by remember(key) { mutableStateOf(initialSelection) }
    var query by remember(key) { mutableStateOf(initialQuery) }
    var applying by remember(key) { mutableStateOf(false) }
    var refused by remember(key) { mutableStateOf(false) }
    PilotSheet(onDismiss, locked = applying) {
        SheetHeader("Model", onDismiss, label = stringResource(R.string.common_cancel), enabled = !applying)
        BoxWithConstraints(Modifier.fillMaxWidth().imePadding()) {
            Column(
                Modifier.fillMaxWidth().padding(horizontal = RiverPilotMetrics.pageMargin).testTag("model-sheet"),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                when (val shown = catalog) {
                    ModelCatalog.Loading ->
                        Box(Modifier.fillMaxWidth().height(240.dp), contentAlignment = Alignment.Center) {
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                                Text("Loading models…", color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    is ModelCatalog.Failed -> {
                        Text("Couldn’t load the models: ${shown.reason}", color = MaterialTheme.colorScheme.error)
                        TextButton(onClick = retry, modifier = Modifier.padding(bottom = 12.dp)) { Text("Try again") }
                    }
                    is ModelCatalog.Loaded -> {
                        val list = shown.list
                        val current = remember(list, thread, initial) {
                            thread?.let(list::settings) ?: initial ?: ModelSettings(list.defaultModel, list.defaultEffort, null)
                        }
                        val picked = chosen ?: current
                        val option = list.option(picked.model)
                        val focus = LocalFocusManager.current
                        val rows = remember(list, current.model, query) { list.listed(current.model, query) }
                        val efforts = option?.efforts.orEmpty()
                        val windows = option?.contextWindows.orEmpty()
                        LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false).selectableGroup()) {
                            item {
                                RiverPilotTextField(query, { query = it }, "Search models", Modifier.fillMaxWidth().padding(bottom = 8.dp).testTag("model-search"), enabled = !applying)
                            }
                            if (rows.isEmpty()) item { Text("No model matches.", Modifier.testTag("model-empty"), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                            itemsIndexed(rows, key = { _, row -> row.id }) { index, row ->
                                Column(Modifier.clip(groupShape(index == 0, index == rows.lastIndex)).background(RiverPilotPalette.card)) {
                                    if (index > 0) SettingsDivider()
                                    SettingsRow(
                                        Modifier
                                            .selectable(selected = row.id == picked.model, enabled = !applying, role = Role.RadioButton) {
                                                focus.clearFocus()
                                                // An effort or window the new model does not take falls back, as on the desktop.
                                                chosen = ModelSettings(row.id, list.effort(row.id, picked.effort), list.window(row.id, picked.contextWindow))
                                            }.testTag("model-${row.id}"),
                                    ) {
                                        Column(Modifier.weight(1f)) {
                                            Text(row.id)
                                            val default = if (thread == null && row.id == list.defaultModel) stringResource(R.string.destination_default) else null
                                            val detail = listOfNotNull(row.owner, default).joinToString(stringResource(R.string.conversation_detail_separator))
                                            if (detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                        if (row.id == picked.model) Icon(Icons.Filled.Check, null)
                                    }
                                }
                            }
                            item {
                            if (efforts.isNotEmpty()) {
                                Choices("Reasoning effort") {
                                    for (effort in efforts) {
                                        FilterChip(
                                            enabled = !applying,
                                            selected = effort == picked.effort,
                                            onClick = { chosen = picked.copy(effort = effort) },
                                            label = { Text(effort) },
                                            modifier = Modifier.testTag("effort-$effort"),
                                        )
                                    }
                                }
                            }
                            if (windows.size > 1) {
                                Choices("Context window") {
                                    FilterChip(
                                            enabled = !applying,
                                        selected = picked.contextWindow == null || picked.contextWindow == windows[0],
                                        onClick = { chosen = picked.copy(contextWindow = null) },
                                        label = { Text("Default (${ModelList.windowLabel(windows[0])})") },
                                        modifier = Modifier.testTag("window-default"),
                                    )
                                    for (window in windows.drop(1)) {
                                        FilterChip(
                                            enabled = !applying,
                                            selected = picked.contextWindow == window,
                                            onClick = { chosen = picked.copy(contextWindow = window) },
                                            label = { Text(ModelList.windowLabel(window)) },
                                            modifier = Modifier.testTag("window-$window"),
                                        )
                                    }
                                }
                            }
                            }
                        }
                        if (refused) Text("The computer did not make the change. Try again.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                        Column(Modifier.fillMaxWidth().padding(bottom = 12.dp).heightIn(max = this@BoxWithConstraints.maxHeight / 2).verticalScroll(rememberScrollState())) {
                            if (reset != null)
                                TextButton(
                                    onClick = {
                                        reset()
                                        onDismiss()
                                    },
                                    enabled = !applying,
                                    modifier = Modifier.fillMaxWidth().testTag("model-reset"),
                                ) {
                                    Text(stringResource(R.string.destination_reset_model))
                                }
                            SheetAction(
                                label = if (thread == null) stringResource(R.string.destination_use_model) else if (applying) "Applying…" else "Apply",
                                enabled = picked.model.isNotBlank() && (thread == null || picked != current) && !applying,
                                modifier = Modifier.testTag("model-apply"),
                                onClick = {
                                    if (applying) return@SheetAction
                                    val selection = chosen ?: current
                                    applying = true
                                    refused = false
                                    scope.launch {
                                        try {
                                            if (apply(selection)) onDismiss() else refused = true
                                        } finally {
                                            applying = false
                                        }
                                    }
                                },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun Choices(
    title: String,
    chips: @Composable () -> Unit,
) {
    Column(Modifier.padding(top = 10.dp)) {
        Text(title, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) { chips() }
    }
}
