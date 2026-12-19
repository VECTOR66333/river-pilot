package ai.river.pilot.lab

import ai.river.pilot.PaletteChoice

private data class Baseline(val group: String, val large: Boolean, val wide: Boolean)

private val baseline by lazy {
    checkNotNull(Scene::class.java.getResourceAsStream("/baseline.tsv"))
        .bufferedReader()
        .useLines { rows ->
            rows.drop(1).associate { row ->
                val (id, group, large, wide) = row.split('\t')
                id to Baseline(group, large.toBooleanStrict(), wide.toBooleanStrict())
            }
        }
}

internal data class Frame(val scene: Scene, val preset: String, val display: Display) {
    val viewport =
        when (preset) {
            "wide" -> Viewport.Wide
            "compact",
            "compact-black" -> Viewport.Compact
            else -> Viewport.Reference
        }
    val width = viewport.width
    val path = "$preset/${display.mode.name.lowercase()}/${scene.id}.png"
}

internal fun matrix(selection: String, preset: String): List<Frame> {
    val catalog = SceneCatalog.byId
    val scenes =
        when (selection) {
            "baseline" ->
                baseline.map { (id, entry) ->
                    catalog.getValue(id).also { check(it.group.title == entry.group) }
                }
            "smoke" ->
                listOf(
                        "welcome",
                        "threads",
                        "inbox",
                        "chat",
                        "question-choice",
                        "queue-edit",
                        "workspace",
                        "search",
                        "docs",
                        "merge-dialog",
                        "settings",
                        "offline-chat",
                        "thread-row",
                    )
                    .map(catalog::getValue)
            "all" -> SceneCatalog.scenes
            "extras" -> SceneCatalog.scenes.filterNot { it.id in baseline }
            else ->
                selection
                    .split(',')
                    .flatMap { token ->
                        val key = token.trim()
                        catalog[key]?.let { listOf(it) }
                            ?: SceneCatalog.scenes
                                .filter { it.group.title == key || it.group.name == key }
                                .also {
                                    require(it.isNotEmpty()) { "Unknown scene or group: $key" }
                                }
                    }
                    .distinct()
        }
    return scenes.flatMap { scene ->
        check(Renderer.Capture in scene.renderers) { "Missing capture renderer: ${scene.id}" }
        val light = Display(palette = scene.initialPalette)
        val pair =
            listOf(
                Frame(scene, "reference", light),
                Frame(scene, "reference", light.copy(mode = Mode.Dark)),
            )
        val large = Frame(scene, "large", light.copy(font = 150))
        val wide = Frame(scene, "wide", light)
        when (preset) {
            "light" -> pair.take(1)
            "dark" -> pair.takeLast(1)
            "reference" -> pair
            "large" -> listOf(large)
            "compact" ->
                listOf(
                    Frame(scene, "compact", light),
                    Frame(scene, "compact-black", light.copy(mode = Mode.Black, font = 200)),
                )
            "wide" -> listOf(wide)
            "sweep" ->
                buildList {
                    addAll(pair)
                    if (baseline[scene.id]?.large == true) add(large)
                    if (baseline[scene.id]?.wide == true) add(wide)
                }
            "stress" ->
                listOf(
                    Frame(
                        scene,
                        "rtl",
                        light.copy(palette = PaletteChoice.Clearwater, rtl = true, longText = true),
                    ),
                    Frame(
                        scene,
                        "black",
                        light.copy(palette = PaletteChoice.Genesis, mode = Mode.Black, font = 200),
                    ),
                    Frame(
                        scene,
                        "reading",
                        light.copy(palette = PaletteChoice.RiverPilot, reading = 120, font = 130),
                    ),
                )
            else -> error("Unknown preset: $preset")
        }
    }
}
