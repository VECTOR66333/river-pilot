package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.R
import ai.river.pilot.kit.Action
import ai.river.pilot.kit.ModelList
import ai.river.pilot.kit.ModelSettings
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadKey
import androidx.compose.foundation.horizontalScroll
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
import androidx.compose.material3.RadioButton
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
    ModalBottomSheet(
        onDismissRequest = { if (!applying) onDismiss() },
        sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded)),
        sheetGesturesEnabled = !applying,
        properties = ModalBottomSheetProperties(shouldDismissOnBackPress = !applying, shouldDismissOnClickOutside = !applying),
    ) {
        BoxWithConstraints(Modifier.fillMaxWidth().imePadding()) {
            val listMaxHeight = (maxHeight * 0.42f).coerceIn(120.dp, 280.dp)
            Column(
                Modifier.fillMaxWidth().padding(horizontal = RiverPilotMetrics.pageMargin).testTag("model-sheet"),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(Modifier.fillMaxWidth().heightIn(min = RiverPilotMetrics.touchTarget), verticalAlignment = Alignment.CenterVertically) {
                    Text("Model", Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleMedium)
                    TextButton(onClick = onDismiss, enabled = !applying) { Text("Cancel") }
                }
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
                        // In short windows, scroll the options instead of squeezing the models to
                        // zero height.
                        Column(
                            Modifier.fillMaxWidth()
                                .weight(1f, fill = false)
                                .verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            RiverPilotTextField(query, { query = it }, "Search models", Modifier.fillMaxWidth().testTag("model-search"))
                            LazyColumn(
                                Modifier.fillMaxWidth().heightIn(max = listMaxHeight).selectableGroup(),
                                contentPadding = PaddingValues(vertical = 4.dp),
                            ) {
                                if (rows.isEmpty()) item { Text("No model matches.", Modifier.testTag("model-empty"), color = MaterialTheme.colorScheme.onSurfaceVariant) }
                                items(rows, key = { it.id }) { row ->
                                    Row(
                                        Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = RiverPilotMetrics.touchTarget)
                                            .selectable(selected = row.id == picked.model, role = Role.RadioButton) {
                                                focus.clearFocus()
                                                // An effort or window the new model does not take falls back, as on the desktop.
                                                chosen = ModelSettings(row.id, list.effort(row.id, picked.effort), list.window(row.id, picked.contextWindow))
                                            }.testTag("model-${row.id}"),
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        RadioButton(selected = row.id == picked.model, onClick = null)
                                        Column(Modifier.weight(1f)) {
                                            Text(row.id, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                            val default = if (thread == null && row.id == list.defaultModel) stringResource(R.string.destination_default) else null
                                            val detail = listOfNotNull(row.owner, default).joinToString(stringResource(R.string.conversation_detail_separator))
                                            if (detail.isNotEmpty()) Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                        }
                                    }
                                }
                            }
                            val efforts = option?.efforts.orEmpty()
                            if (efforts.isNotEmpty()) {
                                Choices("Reasoning effort") {
                                    for (effort in efforts) {
                                        FilterChip(
                                            selected = effort == picked.effort,
                                            onClick = { chosen = picked.copy(effort = effort) },
                                            label = { Text(effort) },
                                            modifier = Modifier.testTag("effort-$effort"),
                                        )
                                    }
                                }
                            }
                            val windows = option?.contextWindows.orEmpty()
                            if (windows.size > 1) {
                                Choices("Context window") {
                                    FilterChip(
                                        selected = picked.contextWindow == null || picked.contextWindow == windows[0],
                                        onClick = { chosen = picked.copy(contextWindow = null) },
                                        label = { Text("Default (${ModelList.windowLabel(windows[0])})") },
                                        modifier = Modifier.testTag("window-default"),
                                    )
                                    for (window in windows.drop(1)) {
                                        FilterChip(
                                            selected = picked.contextWindow == window,
                                            onClick = { chosen = picked.copy(contextWindow = window) },
                                            label = { Text(ModelList.windowLabel(window)) },
                                            modifier = Modifier.testTag("window-$window"),
                                        )
                                    }
                                }
                            }
                        }
                        if (refused) Text("The computer did not make the change. Try again.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                        Row(
                            Modifier.fillMaxWidth().padding(bottom = 12.dp),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            if (reset != null)
                                TextButton(
                                    onClick = {
                                        reset()
                                        onDismiss()
                                    },
                                    enabled = !applying,
                                    modifier = Modifier.weight(1f).testTag("model-reset"),
                                ) {
                                    Text(stringResource(R.string.destination_reset_model))
                                }
                            Button(
                                enabled = picked.model.isNotBlank() && (thread == null || picked != current) && !applying,
                                modifier = Modifier.weight(1f).testTag("model-apply"),
                                onClick = {
                                    applying = true
                                    refused = false
                                    scope.launch {
                                        try {
                                            if (apply(picked)) onDismiss() else refused = true
                                        } finally {
                                            applying = false
                                        }
                                    }
                                },
                            ) {
                                Text(
                                    if (thread == null)
                                        stringResource(R.string.destination_use_model)
                                    else if (applying) "Applying…" else "Apply"
                                )
                            }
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
    Column {
        Text(title, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) { chips() }
    }
}
