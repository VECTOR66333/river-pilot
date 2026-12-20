package ai.river.pilot.ui

import ai.river.pilot.kit.Action
import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.PlacementConfirmation
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadKey
import ai.river.pilot.kit.ThreadMark
import ai.river.pilot.kit.ThreadPersistence
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.kit.WarpSection
import android.app.Application
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ThreadRowActionTest {
    @get:Rule val compose = createComposeRule()

    @Test
    fun runningMarkMovesUntilTheThreadIsIdle() {
        val mark = mutableStateOf(ThreadMark.Running)
        compose.mainClock.autoAdvance = false
        compose.setContent {
            RiverPilotTheme { Box(Modifier.testTag("mark")) { StateMark(mark.value) } }
        }
        fun frame() = compose.onNodeWithTag("mark").captureToImage().asAndroidBitmap()

        compose.mainClock.advanceTimeByFrame()
        val running = frame()
        compose.mainClock.advanceTimeBy(250)
        assertFalse("The running arc must move", running.sameAs(frame()))

        compose.runOnIdle { mark.value = ThreadMark.Quiet }
        compose.mainClock.advanceTimeByFrame()
        val idle = frame()
        compose.mainClock.advanceTimeBy(250)
        assertTrue("The idle ring must stay still", idle.sameAs(frame()))
    }

    @Test
    fun projectStatusCountsStayInlineAndHideUnreadUntilCollapsed() {
        val working = RiverPilotThread("chief", "Chief of Staff", "", "", Placement.Active, 0, status = ThreadStatus.Running, unread = false)
        val unread = RiverPilotThread("notes", "Notes", "", "", Placement.Active, 1, status = ThreadStatus.Idle, unread = true)
        val row = ThreadRow("mac", "Mac", true, working, Attention.Running, null)
        val unreadRow = ThreadRow("mac", "Mac", true, unread, Attention.Unread, null)
        val staff = WarpSection("staff", "mac", "staff", Placement.Active, "Staff", 1, listOf(row, unreadRow))
        val section = mutableStateOf(staff)
        val collapsed = mutableStateOf(false)
        val startable = mutableStateOf(false)
        compose.setContent {
            RiverPilotTheme {
                ProjectHeader(
                    section.value,
                    canArrange = true,
                    liveHosts = setOf(row.hostId),
                    collapsed = collapsed.value,
                    onToggle = {},
                    onStart = if (startable.value) ({}) else null,
                ) {}
            }
        }
        val count = compose.onNodeWithContentDescription("1 Working", useUnmergedTree = true)
        val end = compose.onRoot().getBoundsInRoot().right.value
        assertEquals(14f, end - count.getBoundsInRoot().right.value, 1f)
        compose.onNodeWithContentDescription("1 Unread", useUnmergedTree = true).assertDoesNotExist()

        compose.runOnIdle {
            val waiting = row.copy(thread = working.copy(id = "review", status = ThreadStatus.Waiting), attention = Attention.Waiting)
            section.value = staff.copy(title = "Website Development", rows = listOf(waiting, row, unreadRow))
            startable.value = true
            collapsed.value = true
        }
        val add = compose.onNodeWithTag("new-in-staff").getBoundsInRoot()
        assertTrue((add.right - add.left).value >= 44f)
        val unreadCount = compose.onNodeWithContentDescription("1 Unread", useUnmergedTree = true).assertIsDisplayed()
        assertEquals(8f, add.left.value - unreadCount.getBoundsInRoot().right.value, 1f)
        val workingBounds = count.getBoundsInRoot()
        val waitingBounds = compose.onNodeWithContentDescription("1 Needs you", useUnmergedTree = true).getBoundsInRoot()
        assertTrue(workingBounds.right.value < waitingBounds.left.value)
    }

    @Test
    fun rowsHaveNoSwipeActionsAndMenuAndTalkBackUseTheSameCommands() {
        val running = RiverPilotThread("review", "Review", "", "", Placement.Active, 0, status = ThreadStatus.Running, unread = true)
        val row = mutableStateOf(ThreadRow("mac", "Mac", true, running, Attention.Running, null))
        val actions = mutableListOf<Action>()
        compose.setContent {
            RiverPilotTheme {
                ThreadRowView(row.value, depth = 0, showHost = false, online = true,
                    onOpen = {}, onAction = { actions.add(it) })
            }
        }
        val target = compose.onNodeWithTag("thread-review")
        compose.onNodeWithTag("row-read").assertDoesNotExist()
        compose.onNodeWithTag("row-stop").assertDoesNotExist()
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Stop").assertIsDisplayed().performClick()
        assertEquals(listOf(Action.Stop("review")), actions)
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Mark as read").performClick()
        assertEquals(Action.SetUnread("review", false), actions.last())

        compose.runOnIdle { row.value = row.value.copy(thread = running.copy(status = ThreadStatus.Idle, unread = false)) }
        val shortcuts = target.fetchSemanticsNode().config[SemanticsActions.CustomActions]
        assertEquals(listOf("Mark as unread"), shortcuts.map { it.label })
        compose.runOnIdle { assertTrue(shortcuts.single().action()) }
        assertEquals(Action.SetUnread("review", true), actions.last())
    }

    @Test
    fun placementMenuActionsRespectCapabilityPlacementAndRunningState() {
        val activeIdle = RiverPilotThread("t1", "Build", "", "", Placement.Active, 0, status = ThreadStatus.Idle, unread = false)
        val row = mutableStateOf(ThreadRow("mac", "Mac", true, activeIdle, Attention.Idle, null))
        val canEdit = mutableStateOf(false)
        val handlePlacement = mutableStateOf(true)
        val actions = mutableListOf<Action>()
        val placements = mutableListOf<Placement>()
        compose.setContent {
            RiverPilotTheme {
                ThreadRowView(
                    row = row.value,
                    depth = 0,
                    showHost = false,
                    online = true,
                    canEditPlacement = canEdit.value,
                    onOpen = {},
                    onAction = { actions.add(it) },
                    onSetPlacement = if (handlePlacement.value) ({ placements.add(it) }) else null,
                )
            }
        }
        val target = compose.onNodeWithTag("thread-t1")

        // Without placementEdits capability, placement items are absent.
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Retire").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Move to Active").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText("Mark as unread").performClick()

        // Without onSetPlacement callback, placement items stay hidden even when canEditPlacement is true.
        compose.runOnIdle {
            canEdit.value = true
            handlePlacement.value = false
        }
        assertEquals(
            listOf("Mark as unread"),
            target.fetchSemanticsNode().config[SemanticsActions.CustomActions].map { it.label },
        )

        // Active idle thread with placementEdits offers Move to Backlog and Retire.
        compose.runOnIdle { handlePlacement.value = true }
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Backlog").assertIsDisplayed().assertIsEnabled()
        compose.onNodeWithText("Retire").assertIsDisplayed().assertIsEnabled()
        assertTrue(compose.onAllNodesWithText("Move to Active").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText("Move to Backlog").performClick()
        assertEquals(listOf(Placement.Backlog), placements)

        val activeShortcuts = target.fetchSemanticsNode().config[SemanticsActions.CustomActions].map { it.label }
        assertEquals(listOf("Mark as unread", "Move to Backlog", "Retire"), activeShortcuts)

        // Running Active thread disables Retire in menu and omits it from TalkBack shortcuts.
        compose.runOnIdle { row.value = row.value.copy(thread = activeIdle.copy(status = ThreadStatus.Running)) }
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Backlog").assertIsDisplayed().assertIsEnabled()
        compose.onNodeWithText("Retire").assertIsDisplayed().assertIsNotEnabled()
        compose.onNodeWithText("Stop").performClick()
        val runningShortcuts = target.fetchSemanticsNode().config[SemanticsActions.CustomActions].map { it.label }
        assertEquals(listOf("Mark as unread", "Stop", "Move to Backlog"), runningShortcuts)

        // Backlog idle thread offers Move to Active and Retire (not Move to Backlog).
        compose.runOnIdle { row.value = row.value.copy(thread = activeIdle.copy(placement = Placement.Backlog)) }
        target.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Active").assertIsDisplayed().assertIsEnabled()
        compose.onNodeWithText("Retire").assertIsDisplayed().assertIsEnabled()
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText("Move to Active").performClick()
        assertEquals(listOf(Placement.Backlog, Placement.Active), placements)

        // Subthreads and pinned Active threads offer no placement actions.
        compose.runOnIdle { row.value = row.value.copy(thread = activeIdle.copy(parent = "parent-1")) }
        assertEquals(
            listOf("Mark as unread"),
            target.fetchSemanticsNode().config[SemanticsActions.CustomActions].map { it.label },
        )
        compose.runOnIdle { row.value = row.value.copy(thread = activeIdle.copy(delegate = true)) }
        assertEquals(
            listOf("Mark as unread"),
            target.fetchSemanticsNode().config[SemanticsActions.CustomActions].map { it.label },
        )
    }

    @Test
    fun placementConfirmDialogMirrorsDesktopWordingAndSurfacesRefusals() {
        val standing =
            RiverPilotThread(
                "stand-1",
                "Monitor",
                "",
                "",
                Placement.Active,
                0,
                status = ThreadStatus.Idle,
                unread = false,
                persistent = ThreadPersistence(3600),
            )
        val confirmation = mutableStateOf<PlacementConfirmation?>(
            PlacementConfirmation(standing, Placement.Retired, listOf("Child Watcher")),
        )
        var shouldFail = true
        var confirmed = 0
        compose.setContent {
            RiverPilotTheme {
                confirmation.value?.let { pending ->
                    PlacementConfirmDialog(
                        confirmation = pending,
                        onDismiss = { confirmation.value = null },
                        onConfirm = {
                            confirmed += 1
                            if (shouldFail) throw IllegalStateException("Stop the active turn before retiring this thread")
                        },
                    )
                }
            }
        }

        // Retire confirmation matches desktop copy, notes desktop restore, and lists persistent subthreads.
        compose.onNodeWithText("Retire thread?").assertIsDisplayed()
        compose.onNodeWithText("You can restore saved threads on your computer.", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Persistence turns off, so it stops waking itself.").assertIsDisplayed()
        compose.onNodeWithText("Its persistent subthread retires with it: Child Watcher").assertIsDisplayed()

        // Refused move stays open and shows the daemon error inline.
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        compose.waitForIdle()
        assertEquals(1, confirmed)
        compose.onNodeWithTag("placement-confirm-error").assertIsDisplayed()
        compose.onNodeWithText("Stop the active turn before retiring this thread").assertIsDisplayed()

        // Succeeding move closes the dialog.
        shouldFail = false
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        compose.waitForIdle()
        assertEquals(2, confirmed)
        assertTrue(confirmation.value == null)

        // Non-persistent Retire shows desktop-restore guidance without the persistence warning.
        val plain = standing.copy(id = "plain-1", title = "Notes", persistent = null)
        compose.runOnIdle {
            confirmation.value = PlacementConfirmation(plain.copy(status = ThreadStatus.Waiting), Placement.Retired, emptyList())
        }
        compose.onNodeWithText("“Notes” will leave this list.", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Retiring ends the current turn and skips the open question.").assertIsDisplayed()
        assertTrue(compose.onAllNodesWithText("Persistence turns off, so it stops waking itself.").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithTag("placement-confirm-cancel").performClick()
        compose.waitForIdle()
        assertEquals(2, confirmed)
        assertTrue(confirmation.value == null)

        // Backlog confirmation matches desktop copy and shows unavailable cross-host subthread warnings.
        compose.runOnIdle {
            confirmation.value =
                PlacementConfirmation(
                    standing,
                    Placement.Backlog,
                    subthreads = emptyList(),
                    unknownSubthreads = listOf("Offline Child"),
                )
        }
        compose.onNodeWithText("Move to Backlog?").assertIsDisplayed()
        compose.onNodeWithText("“Monitor” will leave Active. You can move it back anytime.").assertIsDisplayed()
        assertTrue(compose.onAllNodesWithText("restore saved threads", substring = true).fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("permanently deleted", substring = true).fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText("It keeps waking itself. To stop that, use Stop persisting.").assertIsDisplayed()
        compose
            .onNodeWithText("Subthread persistence on another computer couldn’t be checked; if persistent it keeps waking itself: Offline Child")
            .assertIsDisplayed()
        compose.onNodeWithTag("placement-confirm-cancel").performClick()
        compose.waitForIdle()
        assertEquals(2, confirmed)
        assertTrue(confirmation.value == null)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ThreadListPlacementJourneyTest : RiverPilotJourneyBase() {
    @Test
    fun persistentThreadWithSidebarThreadsStillConfirmsBeforeRetiring() {
        // Connect to fixture host (which sends both sidebarThreads and threads with placementEdits=true).
        connect(placementEdits = true)
        val targetThread =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && it.parent == null && it.delegate != true }
                ?: error("expected an idle active thread in fixture snapshot")
        val idleThreadId = targetThread.id
        // Update the thread in owner.snapshot.threads with persistent while sidebarThreads omits persistent.
        host.publishThread(
            idleThreadId,
            buildJsonObject {
                put("id", targetThread.id)
                put("title", targetThread.title)
                put("cwd", targetThread.cwd)
                put("model", targetThread.model)
                put("placement", "active")
                put("position", targetThread.position)
                put("status", "idle")
                put("unread", targetThread.unread)
                put("persistent", buildJsonObject { put("tickSecs", 3600) })
            },
        )
        settled { model.store.host(host.id)?.snapshot?.threads?.firstOrNull { it.id == idleThreadId }?.isPersistent == true }
        waitFor("thread-$idleThreadId")

        // Long-press the persistent thread and pick Retire -> must show confirmation dialog (NOT send immediately!).
        compose.onNodeWithTag("thread-$idleThreadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithText("Persistence turns off, so it stops waking itself.").assertIsDisplayed()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // Confirm -> sends set_placement(retired) to the daemon.
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(idleThreadId, text(sent, "id"))
        assertEquals("retired", text(sent, "placement"))
    }

    @Test
    fun nonPersistentThreadMovesToBacklogAndBackToActiveUsingDaemonThreadId() {
        connect(placementEdits = true)
        val activeThread =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && !it.isPersistent && it.parent == null && it.delegate != true }
                ?: error("expected a non-persistent idle active thread in fixture snapshot")
        val threadId = activeThread.id
        waitFor("thread-$threadId")

        val row = compose.onNodeWithTag("thread-$threadId")
        row.performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Backlog").assertIsDisplayed().performClick()
        compose.onNodeWithText("Move to Backlog?").assertIsDisplayed()
        compose.onNodeWithTag("placement-confirm-cancel").performClick()
        compose.waitForIdle()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // Accessibility actions must ask too, before sending the bare daemon thread ID.
        val shortcut = row.fetchSemanticsNode().config[SemanticsActions.CustomActions].single { it.label == "Move to Backlog" }
        compose.runOnIdle { assertTrue(shortcut.action()) }
        compose.onNodeWithText("Move to Backlog?").assertIsDisplayed()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val toBacklog = acted("set_placement")
        assertEquals(threadId, text(toBacklog, "id"))
        assertEquals("backlog", text(toBacklog, "placement"))
        host.actions.clear()

        // Reflect Backlog placement in snapshot + sidebar, switch to Backlog view, and move back to Active.
        val backlogRow =
            buildJsonObject {
                put("id", activeThread.id)
                put("title", activeThread.title)
                put("cwd", activeThread.cwd)
                put("model", activeThread.model)
                put("placement", "backlog")
                put("position", activeThread.position)
                put("status", "idle")
                put("unread", activeThread.unread)
            }
        val backlogSidebar =
            buildJsonObject {
                put("id", activeThread.id)
                put("host", host.id)
                put("title", activeThread.title)
                put("placement", "backlog")
                put("position", activeThread.position)
                put("status", "idle")
                put("unread", activeThread.unread)
            }
        host.snapshotOverride = { _, base ->
            val threads =
                base.getValue("threads").jsonArray.map { entry ->
                    if (entry.jsonObject.getValue("id").jsonPrimitive.content == threadId) backlogRow else entry
                }
            val sidebar =
                base.getValue("sidebarThreads").jsonArray.map { entry ->
                    if (entry.jsonObject.getValue("id").jsonPrimitive.content == threadId) backlogSidebar else entry
                }
            JsonObject(base + ("threads" to JsonArray(threads)) + ("sidebarThreads" to JsonArray(sidebar)))
        }
        compose.runOnIdle { model.store.resync(host.id) }
        settled {
            model.store.host(host.id)?.snapshot?.threads?.firstOrNull { it.id == threadId }?.placement == Placement.Backlog
        }
        compose.onNodeWithTag("sidebar-options").performClick()
        compose.onNodeWithText("Backlog").performClick()
        waitFor("thread-$threadId")

        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Active").assertIsDisplayed().performClick()
        val toActive = acted("set_placement")
        assertEquals(threadId, text(toActive, "id"))
        assertEquals("active", text(toActive, "placement"))
    }

    @Test
    fun sidebarOnlyThreadMissingOwnerFullRowHidesPlacementActions() {
        connect(placementEdits = true)
        val stubId = "00000000-0000-4000-8000-0000000057ab"
        val stubSidebar =
            buildJsonObject {
                put("id", stubId)
                put("host", host.id)
                put("title", "Sidebar Stub")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        host.snapshotOverride = { _, base ->
            val sidebar = listOf(stubSidebar) + base.getValue("sidebarThreads").jsonArray
            JsonObject(base + ("sidebarThreads" to JsonArray(sidebar)))
        }
        compose.runOnIdle { model.store.resync(host.id) }
        waitFor("thread-$stubId")

        // Even though host advertises placementEdits=true, the missing full row must hide placement items.
        compose.onNodeWithTag("thread-$stubId").performSemanticsAction(SemanticsActions.OnLongClick)
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Retire").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Move to Active").fetchSemanticsNodes().isEmpty())
    }

    @Test
    fun twoHostSidebarHonorsOwningHostPlacementEditsCapabilityNotOrderingHost() {
        connect(placementEdits = true)
        val vmThreadId = "00000000-0000-4000-8000-00000000b001"
        val macThread =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && !it.isPersistent && it.parent == null && it.delegate != true }
                ?: error("expected an idle active thread on ordering host")
        val macThreadId = macThread.id
        val macReadLabel = if (macThread.unread) "Mark as read" else "Mark as unread"
        var macCanEdit = true
        var vmCanEdit = false
        val vmFullThread =
            buildJsonObject {
                put("id", vmThreadId)
                put("title", "VM Task")
                put("cwd", "/repo")
                put("model", "m")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        val vmSidebarEntry =
            buildJsonObject {
                put("id", vmThreadId)
                put("host", host.secondHost)
                put("title", "VM Task")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        host.snapshotOverride = { targetHost, base ->
            val caps = base.getValue("capabilities").jsonObject
            if (targetHost == host.id) {
                val updatedCaps = if (macCanEdit) caps + ("placementEdits" to JsonPrimitive(true)) else caps - "placementEdits"
                val sidebar = listOf(vmSidebarEntry) + base.getValue("sidebarThreads").jsonArray
                JsonObject(base + ("capabilities" to JsonObject(updatedCaps)) + ("sidebarThreads" to JsonArray(sidebar)))
            } else {
                val updatedCaps = if (vmCanEdit) caps + ("placementEdits" to JsonPrimitive(true)) else caps - "placementEdits"
                JsonObject(
                    base +
                        ("capabilities" to JsonObject(updatedCaps)) +
                        ("threads" to JsonArray(listOf(vmFullThread))) +
                        ("sidebarThreads" to JsonArray(listOf(vmSidebarEntry))),
                )
            }
        }
        host.publishMacs(includeSecond = true)
        compose.runOnIdle { model.store.resync(host.id) }
        // The VM can render in its own section before the Mac adds it to the shared sidebar.
        // Wait for both snapshots so regrouping cannot dispose the row during the long press.
        settled {
            val mac = model.store.host(host.id)
            mac?.hasCurrentSnapshot == true &&
                mac.snapshot?.sidebarThreads?.any { it.host == host.secondHost && it.id == vmThreadId } == true &&
                model.store.host(host.secondHost)?.hasCurrentSnapshot == true
        }
        waitFor("thread-$vmThreadId")

        // Case A: ordering host (mac) has placementEdits=true, owning host (VM) lacks it -> VM row hides items.
        compose.onNodeWithTag("thread-$vmThreadId").performSemanticsAction(SemanticsActions.OnLongClick)
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Retire").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText("Mark as unread").performClick()

        // Case B: ordering host (mac) lacks placementEdits, owning host (VM) has placementEdits=true ->
        // Mac row hides items, VM row offers Move to Backlog and routes to owning VM host with bare vmThreadId.
        macCanEdit = false
        vmCanEdit = true
        host.actionCalls.clear()
        compose.runOnIdle {
            model.store.resync(host.id)
            model.store.resync(host.secondHost)
        }
        settled {
            model.store.host(host.id)?.snapshot?.capabilities?.placementEdits != true &&
                model.store.host(host.secondHost)?.snapshot?.capabilities?.placementEdits == true
        }

        compose.onNodeWithTag("thread-$macThreadId").performSemanticsAction(SemanticsActions.OnLongClick)
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        compose.onNodeWithText(macReadLabel).performClick()

        compose.onNodeWithTag("thread-$vmThreadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Backlog").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        settled {
            host.actionCalls.any { (_, action) -> action.getValue("action").jsonPrimitive.content == "set_placement" }
        }
        val (routedHost, routedAction) =
            host.actionCalls.first { (_, action) -> action.getValue("action").jsonPrimitive.content == "set_placement" }
        assertEquals(host.secondHost, routedHost)
        assertEquals(vmThreadId, text(routedAction, "id"))
        assertEquals("backlog", text(routedAction, "placement"))
    }

    @Test
    fun nonPersistentRetireConfirmsAndCancellingDoesNothing() {
        connect(placementEdits = true)
        val activeThread =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && !it.isPersistent && it.parent == null && it.delegate != true }
                ?: error("expected a non-persistent idle active thread in fixture snapshot")
        val threadId = activeThread.id
        waitFor("thread-$threadId")

        // Tapping Retire on a non-persistent thread opens confirmation and sends nothing yet.
        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithText("“${activeThread.title}” will leave this list.", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Threads without saved content are permanently deleted.", substring = true).assertIsDisplayed()
        compose.onNodeWithText("You can restore saved threads on your computer.", substring = true).assertIsDisplayed()
        assertTrue(compose.onAllNodesWithText("Persistence turns off, so it stops waking itself.").fetchSemanticsNodes().isEmpty())
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // A turn can begin or pause for a question while confirmation is open.
        fun publish(status: ThreadStatus) {
            host.publishThread(threadId, Json.encodeToJsonElement(RiverPilotThread.serializer(), activeThread.copy(status = status)).jsonObject)
            settled { model.store.host(host.id)?.snapshot?.threads?.firstOrNull { it.id == threadId }?.status == status }
        }
        publish(ThreadStatus.Running)
        compose.onNodeWithTag("placement-confirm-accept").assertIsNotEnabled()
        publish(ThreadStatus.Waiting)
        compose.onNodeWithTag("placement-confirm-accept").assertIsEnabled()
        compose.onNodeWithText("Retiring ends the current turn and skips the open question.").assertIsDisplayed()

        // Cancelling the dialog leaves the thread untouched and sends no action.
        compose.onNodeWithTag("placement-confirm-cancel").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("placement-confirm-accept").assertDoesNotExist()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // Re-opening Retire and confirming sends set_placement(retired) with the bare daemon thread ID.
        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(threadId, text(sent, "id"))
        assertEquals("retired", text(sent, "placement"))
    }

    @Test
    fun retiringThreadWithUnsentLocalDraftRefusesInlineWithoutCallingHost() {
        connect(placementEdits = true)
        val threadId = "00000000-0000-4000-8000-00000000d001"
        val idleRow =
            buildJsonObject {
                put("id", threadId)
                put("title", "Draft Thread")
                put("cwd", "/repo")
                put("model", "m")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        val idleSidebar =
            buildJsonObject {
                put("id", threadId)
                put("host", host.id)
                put("title", "Draft Thread")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        host.snapshotOverride = { _, base ->
            val threads = listOf(idleRow) + base.getValue("threads").jsonArray
            val sidebar = listOf(idleSidebar) + base.getValue("sidebarThreads").jsonArray
            JsonObject(base + ("threads" to JsonArray(threads)) + ("sidebarThreads" to JsonArray(sidebar)))
        }
        compose.runOnIdle { model.store.resync(host.id) }
        waitFor("thread-$threadId")

        // Open the thread, wait for its draft editor to load, enter an unsent local draft, and return to the sidebar.
        val key = open(threadId)
        compose.onNodeWithTag("composer").performTextInput("do not lose this draft")
        settled { model.messageDraft(key).text == "do not lose this draft" }
        compose.runOnIdle { model.back() }
        waitFor("thread-$threadId")

        // Retiring refuses inline without sending set_placement while the draft exists.
        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        waitFor("placement-confirm-error")
        compose
            .onNodeWithText("This thread has an unsent message or draft. Send, copy, or clear it before retiring the thread.")
            .assertIsDisplayed()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // Cancelling, reopening the thread to clear the draft, and retrying Retire succeeds.
        compose.onNodeWithTag("placement-confirm-cancel").performClick()
        open(threadId)
        compose.runOnIdle { model.messageDraft(key).discard() }
        settled { !model.messageDraft(key).retainingText }
        compose.runOnIdle { model.back() }
        waitFor("thread-$threadId")

        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(threadId, text(sent, "id"))
        assertEquals("retired", text(sent, "placement"))
    }

    @Test
    fun retiringWaitingThreadWithUnfinishedQuestionDraftRefusesInlineWithoutCallingHost() {
        connect(placementEdits = true)
        val waitingThread =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && it.status == ThreadStatus.Waiting && it.parent == null && it.delegate != true }
                ?: error("expected a waiting active thread in fixture snapshot")
        val threadId = waitingThread.id
        open(threadId)
        val pendingQuestion =
            model.store.host(host.id)?.snapshot?.items
                ?.first { it.threadId == threadId && it.isPendingRequest }
                ?: error("expected a pending question item on waiting thread")
        val questionId = pendingQuestion.request?.questions?.firstOrNull()?.id ?: error("expected a question id")

        // Save an unfinished question answer draft and return to the sidebar.
        compose.runOnIdle {
            model.drafts.set(host.id, pendingQuestion, questionId, ai.river.pilot.kit.Answer(text = "Use the canary rollout"))
            model.back()
        }
        waitFor("thread-$threadId")

        // Confirming Retire refuses inline without sending set_placement while the question draft exists.
        compose.onNodeWithTag("thread-$threadId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        waitFor("placement-confirm-error")
        compose
            .onNodeWithText("This thread has an unsent message or draft. Send, copy, or clear it before retiring the thread.")
            .assertIsDisplayed()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        // Clearing the unfinished answer lets confirmation proceed and send set_placement(retired).
        compose.runOnIdle {
            model.drafts.set(host.id, pendingQuestion, questionId, ai.river.pilot.kit.Answer(text = ""))
        }
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(threadId, text(sent, "id"))
        assertEquals("retired", text(sent, "placement"))
    }

    @Test
    fun crossComputerPersistentChildTriggersBacklogConfirmation() {
        connect(placementEdits = true)
        val macParent =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && !it.isPersistent && it.parent == null && it.delegate != true }
                ?: error("expected a non-persistent idle active thread on ordering host")
        val vmChildId = "00000000-0000-4000-8000-00000000c001"
        val vmChildThread =
            buildJsonObject {
                put("id", vmChildId)
                put("title", "VM Monitor")
                put("cwd", "/repo")
                put("model", "m")
                put("placement", "active")
                put("position", 0)
                put("parent", macParent.id)
                put("status", "idle")
                put("unread", false)
                put("persistent", buildJsonObject { put("tickSecs", 1800) })
            }
        host.snapshotOverride = { targetHost, base ->
            if (targetHost == host.secondHost) {
                JsonObject(
                    base +
                        ("threads" to JsonArray(listOf(vmChildThread))) +
                        ("sidebarThreads" to JsonArray(emptyList())),
                )
            } else {
                base
            }
        }
        host.publishMacs(includeSecond = true)
        settled { model.store.host(host.secondHost)?.snapshot?.threads?.any { it.id == vmChildId } == true }
        waitFor("thread-${macParent.id}")

        // Moving the non-persistent Mac parent to Backlog must confirm because its VM child is persistent.
        compose.onNodeWithTag("thread-${macParent.id}").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Move to Backlog").assertIsDisplayed().performClick()
        compose
            .onNodeWithText("Its persistent subthread moves with it and keeps waking itself: VM Monitor")
            .assertIsDisplayed()
        assertTrue(host.actions.none { text(it, "action") == "set_placement" })

        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(macParent.id, text(sent, "id"))
        assertEquals("backlog", text(sent, "placement"))
    }

    @Test
    fun retiredDescendantWithStaleSidebarStubAndSavedDraftDoesNotBlockParentRetire() {
        connect(placementEdits = true)
        val parentId = "00000000-0000-4000-8000-00000000e001"
        val retiredChildId = "00000000-0000-4000-8000-00000000e002"
        val parentRow =
            buildJsonObject {
                put("id", parentId)
                put("title", "Parent Task")
                put("cwd", "/repo")
                put("model", "m")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        val parentSidebar =
            buildJsonObject {
                put("id", parentId)
                put("host", host.id)
                put("title", "Parent Task")
                put("placement", "active")
                put("position", 0)
                put("status", "idle")
                put("unread", false)
            }
        val staleActiveChildStub =
            buildJsonObject {
                put("id", retiredChildId)
                put("host", host.secondHost)
                put("title", "Retired Child")
                put("placement", "active")
                put("position", 1)
                put("parent", parentId)
                put("status", "idle")
                put("unread", false)
            }
        host.snapshotOverride = { targetHost, base ->
            if (targetHost == host.id) {
                JsonObject(
                    base +
                        ("threads" to JsonArray(listOf(parentRow) + base.getValue("threads").jsonArray)) +
                        ("sidebarThreads" to JsonArray(listOf(parentSidebar, staleActiveChildStub) + base.getValue("sidebarThreads").jsonArray)),
                )
            } else {
                JsonObject(
                    base +
                        ("threads" to JsonArray(emptyList())) +
                        ("sidebarThreads" to JsonArray(emptyList())) +
                        ("retiredTitles" to buildJsonObject { put(retiredChildId, "Retired Child") }),
                )
            }
        }
        host.publishMacs(includeSecond = true)
        compose.runOnIdle { model.store.resync(host.id) }
        settled {
            model.store.host(host.secondHost)?.snapshot?.retiredTitles?.containsKey(retiredChildId) == true &&
                model.store.host(host.id)?.snapshot?.threads?.any { it.id == parentId } == true
        }
        // Leave a saved draft on the already-retired child thread.
        val childDraftKey = ThreadKey(host.secondHost, retiredChildId)
        val childDraft = model.messageDraft(childDraftKey)
        compose.runOnIdle { childDraft.enter() }
        settled { childDraft.ready }
        compose.runOnIdle {
            childDraft.text = "orphaned draft on retired child"
            childDraft.leave()
        }
        settled { !childDraft.retainingText }
        waitFor("thread-$parentId")

        // Retiring the parent must succeed despite the stale active stub and orphaned draft on the retired child.
        compose.onNodeWithTag("thread-$parentId").performSemanticsAction(SemanticsActions.OnLongClick)
        compose.onNodeWithText("Retire").assertIsDisplayed().performClick()
        compose.onNodeWithTag("placement-confirm-accept").performClick()
        val sent = acted("set_placement")
        assertEquals(parentId, text(sent, "id"))
        assertEquals("retired", text(sent, "placement"))
    }

    @Test
    fun olderHostWithoutPlacementEditsCapabilityHidesPlacementMenuItems() {
        connect(placementEdits = false)
        val idleThreadId =
            model.store.host(host.id)?.snapshot?.threads
                ?.first { it.placement == Placement.Active && !it.isRunning && it.parent == null && it.delegate != true }
                ?.id
                ?: error("expected an idle active thread in fixture snapshot")
        waitFor("thread-$idleThreadId")

        compose.onNodeWithTag("thread-$idleThreadId").performSemanticsAction(SemanticsActions.OnLongClick)
        assertTrue(compose.onAllNodesWithText("Move to Backlog").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Retire").fetchSemanticsNodes().isEmpty())
        assertTrue(compose.onAllNodesWithText("Move to Active").fetchSemanticsNodes().isEmpty())
    }
}
