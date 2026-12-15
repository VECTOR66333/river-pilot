package ai.river.pilot.kit

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject

class DesktopOrderTest {
    @Test
    fun desktopFamiliesSetWarpOrderBeforeFilteringOrFolding() {
        val fixture = Fixtures.json("sidebar_parity.json").jsonObject
        val snapshot = fixture.decode<Snapshot>()
        val mac = HostState("mac", "Mac", true, 0, snapshot, snapshot.warps.orEmpty())
        fun sections(place: Placement) = ThreadTriage.sections(listOf(mac), mac.id, place)
        fun order(place: Placement) = sections(place).map { s -> s.rows.map { it.thread.id } }
        val active = fixture.getValue("active").decode<List<List<String>>>()
        val backlog = fixture.getValue("backlog").decode<List<List<String>>>()
        assertEquals(active, order(Placement.Active))
        assertEquals(backlog, order(Placement.Backlog))
        assertEquals(
            fixture.getValue("retiredOrder").decode<List<List<String>>>(),
            order(Placement.Retired),
        )
        assertEquals(
            (active + backlog).flatten(),
            ThreadTriage.fleet(listOf(mac), includeBacklog = true).map { it.thread.id },
        )
        val group = sections(Placement.Active).last().rows
        fun visible(needs: Boolean) = ThreadTriage.fold(group, false, Instant.EPOCH, needs).members
        assertEquals(listOf(0, 1, 2, 1), visible(true).take(4).map { it.depth })
        assertEquals(
            fixture.getValue("folded").decode<List<String>>(),
            visible(false).map { it.row.thread.id },
        )
        assertEquals(
            fixture.getValue("needs").decode<List<String>>(),
            visible(true).map { it.row.thread.id },
        )
    }

    @Test
    fun personalPeerWithoutSidebarOrderUsesTheNextDisplayedRoot() {
        val base = Fixtures.json("sidebar_parity.json").decode<Snapshot>()
        val warps = listOf("A", "B", "C").map { Warp(it, it, 0) }
        for ((ids, moved, before) in
            listOf(
                Triple(listOf("B", "C", "A"), "A", "C"),
                Triple(listOf("child", "B", "A", "Q", "P"), "B", "Q"),
                Triple(listOf("child", "B", "A", "P"), "B", "P"),
                Triple(listOf("B", "A", "P", "child"), "B", "P"),
            )) {
            val rows =
                ids.mapIndexed { i, id ->
                    base.threads
                        .first()
                        .copy(
                            id = id,
                            position = i,
                            warp = warps.find { it.id == id }?.id,
                            parent = mapOf("child" to "P", "C" to "B")[id],
                        )
                }
            val hub = HostState("hub", "Mac", true, 0)
            fun peer(roots: Boolean): HostState {
                val edits =
                    Capabilities(warpEdits = true, sidebarOrder = false, rootWarpMoves = roots)
                val snapshot = base.copy(threads = rows, capabilities = edits)
                return HostState("vm", "VM", true, 0, snapshot, warps)
            }
            assertEquals(false, peer(false).canMoveWarps)
            val updated = peer(true)
            assertEquals(true, updated.canMoveWarps)
            val sections = ThreadTriage.sections(listOf(hub, updated), updated.id, Placement.Active)
            assertEquals(before, ThreadTriage.moveBefore(sections, moved, 1))
        }
    }

    @Test
    fun pickerAndSearchFollowTheSelectedDisplaysWarpEvenWhenTheOwnerHasChanged() {
        val base = Fixtures.json("sidebar_parity.json").decode<Snapshot>()
        val row =
            Fixtures.json("sidebar_order.json")
                .jsonObject
                .getValue("sidebarThreads")
                .decode<List<SidebarThread>>()[2]
        val rows =
            listOf(
                row.copy(id = "a", warp = "a", position = 0),
                row.copy(id = "b", warp = null, position = 1),
                row.copy(id = "c", warp = "a", position = 2),
            )
        val vm =
            HostState(
                row.host,
                "VM",
                true,
                0,
                base.copy(threads = rows.map { it.thread.copy(warp = null) }),
            )
        val mac =
            HostState(
                "mac",
                "Mac",
                true,
                0,
                base.copy(threads = emptyList(), sidebarThreads = rows),
                base.warps.orEmpty(),
            )
        for (search in listOf(true, false)) {
            fun order(host: String?) =
                ThreadTriage.fleet(listOf(vm, mac), search, host, mac.id).map { it.thread.id }
            assertEquals(listOf("a", "c", "b"), order(mac.id))
            assertEquals(listOf("a", "b", "c"), order(ThreadGrouping.ALL_HOSTS))
        }
    }

    @Test
    fun pickerAndSearchAppendUnlinkedComputersInSidebarOrder() {
        val base = Fixtures.json("sidebar_parity.json").decode<Snapshot>()
        fun host(id: String, vararg ids: String): HostState {
            val rows =
                ids.mapIndexed { i, name ->
                    base.threads
                        .first()
                        .copy(
                            id = name,
                            position = i,
                            warp = null,
                            parent = if (name == "child") "root" else null,
                        )
                }
            return HostState(id, id, true, 0, base.copy(threads = rows))
        }
        val hosts = listOf(host("a", "child", "root"), host("b", "selected"))
        for (search in listOf(true, false)) {
            assertEquals(
                listOf("selected", "root", "child"),
                ThreadTriage.fleet(hosts, search, "b").map { it.thread.id },
            )
        }
    }

    @Test
    fun moveBetweenRootsWhenTargetChildArrivedFirst() {
        val base = Fixtures.json("sidebar_parity.json").decode<Snapshot>()
        val rows =
            listOf("child", "C", "B", "A").mapIndexed { i, id ->
                base.threads
                    .first()
                    .copy(
                        id = id,
                        position = i,
                        warp = if (i == 0) "B" else id,
                        parent = if (i == 0) "B" else null,
                    )
            }
        val mac =
            HostState(
                "mac",
                "Mac",
                true,
                0,
                base.copy(threads = rows),
                listOf("A", "B", "C").map { Warp(it, it, 0) },
            )
        val sections = ThreadTriage.sections(listOf(mac), mac.id, Placement.Active)
        assertEquals(listOf("C", "B", "A"), sections.map { it.warpId })
        assertEquals("B", ThreadTriage.moveBefore(sections, "A", 1))
    }

    @Test
    fun movingPastAnEarlyLooseChildTargetsTheParent() {
        val base = Fixtures.json("sidebar_parity.json").decode<Snapshot>()
        val warps = listOf("A", "B").map { Warp(it, it, 0) }
        fun sections(ids: List<String>): List<WarpSection> {
            val rows =
                ids.mapIndexed { i, id ->
                    base.threads
                        .first()
                        .copy(
                            id = id,
                            position = i,
                            warp = id.takeIf { it == "A" || it == "B" },
                            parent = if (id == "child") "P" else null,
                        )
                }
            val mac = HostState("mac", "Mac", true, 0, base.copy(threads = rows), warps)
            return ThreadTriage.sections(listOf(mac), mac.id, Placement.Active)
        }
        val rows = sections(listOf("child", "B", "A", "P"))
        assertEquals("P", ThreadTriage.moveBefore(rows, "B", 1))
    }

    @Test
    fun preferredDisplayOwnsPositionsAndMissingPositionsFallBackToId() {
        val fixture = Fixtures.json("sidebar_order.json").jsonObject
        val stubs = fixture.getValue("sidebarThreads").decode<List<SidebarThread>>()
        val a = stubs[2].copy(id = "a", position = 1)
        val b = a.copy(id = "b", position = 0)
        val missing =
            JsonObject(
                    fixture.getValue("sidebarThreads").decode<List<JsonObject>>()[2] - "position"
                )
                .decode<SidebarThread>()
        val owner =
            Fixtures.snapshot()
                .copy(
                    threads = listOf(a.thread.copy(position = 0), b.thread.copy(position = 1)),
                    sidebarThreads = null,
                )
        val vm = HostState(a.host, "VM", true, 0, owner)
        val display =
            owner.copy(
                threads = emptyList(),
                sidebarThreads = listOf(missing.copy(id = "y"), a, missing.copy(id = "x"), b),
            )
        val mac = HostState("mac", "Mac", true, 0, display)
        val hosts = listOf(vm, mac)
        fun order(preferred: String) =
            ThreadTriage.sections(hosts, null, Placement.Active, preferred)
                .flatMap { it.rows }
                .map { it.thread.id }
        assertEquals(listOf("b", "a", "x", "y"), order(mac.id))
        assertEquals(listOf("a", "b", "x", "y"), order(vm.id))
        assertEquals(
            listOf("b", "a"),
            ThreadTriage.fleet(hosts, preferredOrderingHost = mac.id).map { it.thread.id },
        )
        val legacy =
            JsonObject(
                Fixtures.json("sidebar_parity.json")
                    .jsonObject
                    .getValue("threads")
                    .decode<List<JsonObject>>()[0] - "position"
            )
        assertEquals(null, legacy.decode<RiverPilotThread>().position)
    }
}
