package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.RelayClient
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.Snapshot
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.kit.WebSocketConnection
import android.app.Application
import android.content.ComponentCallbacks2
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertContentDescriptionEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onParent
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.dp
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class SidebarComponentsAndLicensesTest {
    @get:Rule val compose = createComposeRule()

    @After
    fun tearDown() {
        ThirdPartyNotices.reset()
        clearPictureCache()
    }

    private fun threadRow(
        id: String = "t1",
        title: String = "Thread",
        status: ThreadStatus = ThreadStatus.Idle,
        attention: Attention = Attention.Idle,
        activity: String? = null,
    ) =
        ThreadRow(
            hostId = "mac",
            hostName = "Ada's Mac",
            hostOnline = true,
            thread =
                RiverPilotThread(
                    id = id,
                    title = title,
                    cwd = "/repo",
                    model = "",
                    placement = Placement.Active,
                    position = 0,
                    status = status,
                    unread = attention == Attention.Unread,
                ),
            attention = attention,
            warpName = null,
            activity = activity,
        )

    @Test
    fun chiefCardRendersFallbackTextWaitingBadgeSemanticsAndHandlesClick() {
        var clicks = 0
        val row = threadRow(id = "chief", title = "", attention = Attention.Waiting)
        compose.setContent {
            RiverPilotTheme { ChiefCard(chief = row, waitingCount = 2, onClick = { clicks += 1 }) }
        }

        compose.onNodeWithText("Chief of Staff").assertIsDisplayed()
        compose.onNodeWithText("Runs your threads and tells you what needs you").assertIsDisplayed()
        val card = compose.onNodeWithTag("chief-card")
        assertEquals(
            "2 threads need you",
            card.fetchSemanticsNode().config[SemanticsProperties.StateDescription],
        )
        card.performClick()
        assertEquals(1, clicks)
    }

    @Test
    fun threadOverviewMapsStatesAndFormatsSingularAndPluralCounts() {
        assertEquals(
            OverviewState.NeedsYou,
            threadRow(status = ThreadStatus.Waiting, attention = Attention.Waiting).overviewState,
        )
        assertEquals(
            OverviewState.Stopped,
            threadRow(status = ThreadStatus.Failed, attention = Attention.Idle).overviewState,
        )
        assertEquals(
            OverviewState.Stopped,
            threadRow(status = ThreadStatus.Disconnected, attention = Attention.Idle).overviewState,
        )
        assertEquals(
            OverviewState.Working,
            threadRow(status = ThreadStatus.Running, attention = Attention.Running).overviewState,
        )
        assertEquals(
            OverviewState.Finished,
            threadRow(status = ThreadStatus.Idle, attention = Attention.Unread).overviewState,
        )
        assertEquals(OverviewState.Quiet, threadRow().overviewState)

        assertEquals("1 needs you", OverviewState.NeedsYou.phrase(1))
        assertEquals("3 need you", OverviewState.NeedsYou.phrase(3))

        compose.setContent {
            RiverPilotTheme {
                ThreadOverview(
                    placement = Placement.Backlog,
                    counts =
                        mapOf(
                            OverviewState.NeedsYou to 1,
                            OverviewState.Working to 2,
                            OverviewState.Quiet to 5,
                        ),
                )
            }
        }
        compose.onNodeWithText("BACKLOG", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("8 threads", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("1 needs you", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("2 working", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText("5 quiet", useUnmergedTree = true).assertIsDisplayed()
    }

    @Test
    fun threadFocusSwitchTogglesSelectionAndReportsCountSemantics() {
        val needsOnly = mutableStateOf(false)
        compose.setContent {
            RiverPilotTheme {
                ThreadFocusSwitch(
                    needsOnly = needsOnly.value,
                    needsCount = 4,
                    onChange = { needsOnly.value = it },
                )
            }
        }

        val all = compose.onNodeWithTag("focus-all")
        val needs = compose.onNodeWithTag("focus-needs-you")
        all.assertIsSelected()
        needs.assertIsNotSelected()
        needs.assertContentDescriptionEquals("Needs you, 4")

        needs.performClick()
        assertTrue(needsOnly.value)
        needs.assertIsSelected()
        all.assertIsNotSelected()
    }

    @Test
    fun thirdPartyLicensesShowsMissingNoticeInCheckoutBuildAndCachesLoad() {
        val assets = RuntimeEnvironment.getApplication().assets
        val first = runBlocking { ThirdPartyNotices.load(assets) }
        assertEquals(ThirdPartyNotices.State.Missing, first)
        assertEquals(ThirdPartyNotices.State.Missing, ThirdPartyNotices.loaded)

        var backed = false
        compose.setContent {
            RiverPilotTheme { ThirdPartyLicensesScreen(onBack = { backed = true }) }
        }
        compose
            .onNodeWithText(
                "A build from a checkout carries no THIRD-PARTY-NOTICES.txt; release builds bundle it."
            )
            .assertIsDisplayed()
        compose.onNodeWithTag("third-party-notices").assertIsDisplayed()
        assertEquals(false, backed)
    }

    @Test
    @Suppress("DEPRECATION")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun hostPictureRetriesAfterFailureOpensFullscreenAndRespectsTrimMemory() {
        val attempts = AtomicInteger(0)
        val frames = Channel<String>(Channel.UNLIMITED)
        val pngDataUrl =
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        val socket =
            object : WebSocketConnection {
                override suspend fun send(text: String) {
                    val frame =
                        ai.river.pilot.kit.RiverPilotJson.parseToJsonElement(text).jsonObject
                    val call = frame.getValue("call").jsonPrimitive.content
                    val host = frame.getValue("host").jsonPrimitive.content
                    val id = frame.getValue("id")
                    val reply =
                        when (call) {
                            "read_image" -> {
                                if (attempts.incrementAndGet() == 1) {
                                    buildJsonObject {
                                        put("type", "error")
                                        put("host", host)
                                        put("id", id)
                                        put("error", "temporary failure")
                                    }
                                } else {
                                    buildJsonObject {
                                        put("type", "result")
                                        put("host", host)
                                        put("id", id)
                                        put(
                                            "result",
                                            buildJsonObject {
                                                put("path", "chart.png")
                                                put("url", pngDataUrl)
                                            },
                                        )
                                    }
                                }
                            }
                            else ->
                                buildJsonObject {
                                    put("type", "result")
                                    put("host", host)
                                    put("id", id)
                                    put(
                                        "result",
                                        buildJsonObject {
                                            putJsonArray("threads") {}
                                            putJsonArray("items") {}
                                            putJsonArray("queued") {}
                                        },
                                    )
                                }
                        }
                    frames.trySend(reply.toString())
                }

                override suspend fun receive(): String = frames.receive()

                override suspend fun ping() = Unit

                override fun close() {
                    frames.close()
                }
            }

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val relay =
            RelayClient(
                "wss://pic.invalid/client",
                { socket },
                Dispatchers.Default.limitedParallelism(1),
            )
        val store = ThreadStore(relay, scope, Dispatchers.Default)
        try {
            compose.runOnUiThread { store.start() }
            frames.trySend(
                """{"type":"hosts","hosts":[{"id":"mac","name":"Mac","protocol":1,"version":"1.0"}]}"""
            )
            compose.waitUntil(5_000) {
                ShadowLooper.idleMainLooper()
                store.host("mac")?.online == true
            }

            compose.setContent {
                RiverPilotTheme {
                    HostPicture(
                        source = PictureSource(store, "mac", "/repo"),
                        path = "chart.png",
                        description = "Chart",
                    )
                }
            }

            compose.waitUntil(5_000) {
                ShadowLooper.idleMainLooper()
                compose.onNodeWithTag("picture-failed").let {
                    runCatching { it.assertIsDisplayed() }.isSuccess
                }
            }

            compose.onNodeWithText("Try again").performClick()
            compose.waitUntil(5_000) {
                ShadowLooper.idleMainLooper()
                runCatching { compose.onNodeWithTag("picture").assertIsDisplayed() }.isSuccess
            }
            assertEquals(2, attempts.get())

            // Tap opens fullscreen dialog, tap on the dialog backdrop closes it.
            compose.onNodeWithTag("picture").performClick()
            compose.waitForIdle()
            compose
                .onNodeWithTag("picture-whole", useUnmergedTree = true)
                .assertExists()
                .onParent()
                .performClick()
            compose.waitForIdle()
            compose.onNodeWithTag("picture-whole", useUnmergedTree = true).assertDoesNotExist()

            // Trim memory evicts cached bitmaps without error.
            trimPictureCache(ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW)
            trimPictureCache(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND)
        } finally {
            runBlocking { relay.close() }
            scope.cancel()
        }
    }

    @Test
    fun foldIdleThreadsSettingControlsThreadListFoldingAndKeepsNeedsYouWorking() {
        val old = "2026-01-01T00:00:00Z"
        val threads =
            listOf(
                RiverPilotThread(
                    id = "waiting",
                    title = "Needs input",
                    cwd = "/repo",
                    model = "",
                    placement = Placement.Active,
                    position = 0,
                    status = ThreadStatus.Waiting,
                    unread = false,
                )
            ) +
                (0 until 6).map { index ->
                    RiverPilotThread(
                        id = "idle-$index",
                        title = "Quiet thread $index",
                        cwd = "/repo",
                        model = "",
                        placement = Placement.Active,
                        position = index + 1,
                        lastUsedAt = old,
                        status = ThreadStatus.Idle,
                        unread = false,
                    )
                }
        val snapshotJson =
            RiverPilotJson.encodeToString(
                Snapshot(
                    threads = threads,
                    items = emptyList(),
                    queued = emptyList(),
                    alerts = emptyMap(),
                )
            )
        val frames = Channel<String>(Channel.UNLIMITED)
        val socket =
            object : WebSocketConnection {
                override suspend fun send(text: String) {
                    val frame = RiverPilotJson.parseToJsonElement(text).jsonObject
                    val call = frame["call"]?.jsonPrimitive?.content ?: return
                    val host = frame["host"]?.jsonPrimitive?.content ?: return
                    val id = frame["id"] ?: return
                    val result = if (call == "snapshot") snapshotJson else "{}"
                    frames.trySend("""{"type":"result","host":"$host","id":$id,"result":$result}""")
                }

                override suspend fun receive(): String = frames.receive()

                override suspend fun ping() = Unit

                override fun close() {
                    frames.close()
                }
            }

        val app = RuntimeEnvironment.getApplication() as Application
        val relay =
            RelayClient(
                "wss://fold.invalid/client",
                { socket },
                Dispatchers.Default.limitedParallelism(1),
            )
        val model = AppModel(app, relay)
        try {
            assertTrue(model.foldIdleThreads)
            model.chooseOrderingHost("mac")
            compose.runOnUiThread { model.store.start() }
            frames.trySend(
                """{"type":"hosts","hosts":[{"id":"mac","name":"Workstation","protocol":1,"version":"1.0"}]}"""
            )
            compose.setContent {
                RiverPilotTheme {
                    if (model.showSettings) {
                        SettingsScreen(model, onDone = { model.showSettings = false })
                    } else {
                        ThreadListScreen(
                            model = model,
                            placement = Placement.Active,
                            fleet = emptyList(),
                            waitingCount = 1,
                            bottomClearance = 0.dp,
                            onHeaderScrolled = {},
                        )
                    }
                }
            }
            compose.waitUntil(5_000) {
                ShadowLooper.idleMainLooper()
                model.store.host("mac")?.hasCurrentSnapshot == true
            }
            compose.waitForIdle()

            // Default ON: the 6 quiet threads fold behind the fold control.
            val foldControl = compose.onNodeWithTag("fold-quiet-mac/active/waiting")
            compose.onNodeWithText("Needs input").assertIsDisplayed()
            foldControl.assertIsDisplayed()
            assertTrue(compose.onAllNodesWithText("Quiet thread 0").fetchSemanticsNodes().isEmpty())

            // Expanding via the fold control reveals quiet threads while keeping the control
            // for collapsing.
            foldControl.performClick()
            compose.waitForIdle()
            compose.onNodeWithText("Quiet thread 0").assertIsDisplayed()
            foldControl.assertIsDisplayed()

            // Open Settings and turn Fold idle threads OFF.
            compose.runOnUiThread { model.showSettings = true }
            compose.waitForIdle()
            compose
                .onNodeWithTag("fold-idle-threads")
                .performScrollTo()
                .assertIsOn()
                .performClick()
                .assertIsOff()
            assertFalse(model.foldIdleThreads)

            // Return to ThreadListScreen: all quiet threads stay visible and the fold control
            // is gone.
            compose.runOnUiThread { model.showSettings = false }
            compose.waitForIdle()
            compose.onNodeWithText("Quiet thread 0").assertIsDisplayed()
            foldControl.assertDoesNotExist()

            // Needs you still filters out quiet threads when idle folding is off.
            compose.runOnUiThread { model.filterSidebar(true) }
            compose.waitForIdle()
            compose.onNodeWithText("Needs input").assertIsDisplayed()
            assertTrue(compose.onAllNodesWithText("Quiet thread 0").fetchSemanticsNodes().isEmpty())
        } finally {
            runBlocking {
                model.close()
                relay.close()
            }
        }
    }
}
