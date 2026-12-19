package ai.river.pilot.lab

import ai.river.pilot.ui.RiverPilotTextField
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

@Composable
internal fun LabBrowser(
    initial: Scene?,
    initialDisplay: Display,
    savedFavorites: Set<String>,
    saveFavorites: (Set<String>) -> Unit,
) {
    var query by rememberSaveable { mutableStateOf("") }
    var group by rememberSaveable { mutableStateOf<Group?>(null) }
    var starred by rememberSaveable { mutableStateOf(false) }
    var favorites by remember { mutableStateOf(savedFavorites) }
    val scroll = rememberLazyListState()
    val filterScroll = rememberLazyListState()
    val matches =
        remember(query, group, starred, favorites) {
            val terms = query.trim().split(Regex("\\s+"))
            SceneCatalog.scenes.filter { row ->
                (group == null || group == row.group) &&
                    (!starred || row.id in favorites) &&
                    terms.all { term -> row.tags.any { it.contains(term, ignoreCase = true) } }
            }
        }
    var selected by rememberSaveable { mutableStateOf(initial?.id) }
    var reset by remember { mutableIntStateOf(0) }
    var controls by remember { mutableStateOf(false) }
    var fullScreen by rememberSaveable { mutableStateOf(false) }
    var display by rememberSaveable(stateSaver = displaySaver) { mutableStateOf(initialDisplay) }
    val scene = SceneCatalog.byId[selected]
    fun show(id: String?) {
        controls = false
        val next = SceneCatalog.byId[id]
        if (
            next != null &&
                next.initialPalette != ai.river.pilot.PaletteChoice.Default &&
                id != selected
        ) {
            display = display.copy(palette = next.initialPalette)
        }
        selected = id
        reset++
    }
    fun back() {
        when {
            controls -> controls = false
            fullScreen -> fullScreen = false
            else -> show(null)
        }
    }
    BackHandler(scene != null, ::back)
    Surface(Modifier.fillMaxSize()) {
        if (scene == null) {
            Column(
                Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(horizontal = 18.dp)
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        "River Pilot Lab",
                        Modifier.weight(1f).padding(vertical = 12.dp),
                        style = MaterialTheme.typography.headlineLarge,
                    )
                    TextButton({ controls = true }) { Text("Display") }
                }
                RiverPilotTextField(
                    query,
                    { query = it },
                    "Search ${SceneCatalog.scenes.size} scenes",
                    Modifier.fillMaxWidth().testTag("lab-search"),
                )
                LazyRow(state = filterScroll, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    item { FilterChip(starred, { starred = !starred }, { Text("Favorites") }) }
                    item { FilterChip(group == null, { group = null }, { Text("All") }) }
                    items(Group.entries) { family ->
                        FilterChip(
                            group == family,
                            { group = if (group == family) null else family },
                            { Text(family.title) },
                        )
                    }
                }
                if (matches.isEmpty())
                    Text("No scenes match. Clear the search or change the filters.")
                LazyColumn(state = scroll) {
                    matches
                        .groupBy { it.group }
                        .forEach { (section, rows) ->
                            item(key = section) {
                                Text(
                                    section.title,
                                    Modifier.padding(vertical = 12.dp).semantics { heading() },
                                    style = MaterialTheme.typography.titleMedium,
                                )
                            }
                            items(rows, key = Scene::id) { row ->
                                Row(
                                    Modifier.fillMaxWidth().testTag("open-${row.id}").clickable {
                                        show(row.id)
                                    },
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Column(Modifier.weight(1f).padding(vertical = 10.dp)) {
                                        Text(row.name)
                                        Text(
                                            row.id,
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        )
                                    }
                                    val pinned = row.id in favorites
                                    IconButton({
                                        favorites =
                                            if (pinned) favorites - row.id else favorites + row.id
                                        saveFavorites(favorites)
                                    }) {
                                        Icon(
                                            Icons.Default.Star,
                                            if (pinned) "Remove ${row.name} from favorites"
                                            else "Favorite ${row.name}",
                                            tint =
                                                if (pinned) MaterialTheme.colorScheme.primary
                                                else MaterialTheme.colorScheme.outlineVariant,
                                        )
                                    }
                                }
                                HorizontalDivider()
                            }
                        }
                }
            }
        } else {
            val siblings = if (scene in matches) matches else SceneCatalog.scenes
            val index = siblings.indexOf(scene)
            Column {
                if (!fullScreen) {
                    Row(
                        Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.statusBars),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        IconButton(::back) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, "Scene catalog")
                        }
                        IconButton({ show(siblings[index - 1].id) }, enabled = index > 0) {
                            Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, "Previous scene")
                        }
                        TextButton(
                            { controls = true },
                            Modifier.weight(1f).testTag("lab-controls"),
                        ) {
                            Text("${scene.id} ▾", maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        IconButton(
                            { show(siblings[index + 1].id) },
                            enabled = index < siblings.lastIndex,
                        ) {
                            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, "Next scene")
                        }
                        IconButton({ reset++ }, Modifier.testTag("lab-reset")) {
                            Icon(Icons.Default.Refresh, "Reset scene")
                        }
                    }
                    if (display.viewport != Viewport.Device)
                        Text(
                            "Scaled · ${display.viewport.width} × ${display.viewport.height} dp",
                            Modifier.padding(horizontal = 16.dp),
                            style = MaterialTheme.typography.bodySmall,
                        )
                    HorizontalDivider()
                }
                SceneHost(scene, display, reset) { id -> if (id in SceneCatalog.byId) show(id) }
            }
        }
        if (controls)
            LabControls(
                scene,
                display,
                { display = it },
                ::show,
                { controls = false },
                {
                    controls = false
                    fullScreen = true
                },
            )
    }
}
