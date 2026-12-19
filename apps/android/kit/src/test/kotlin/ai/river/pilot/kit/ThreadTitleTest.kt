package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put

class ThreadTitleTest {
    @Test
    fun onlyTheCurrentOwnerCanAdvertiseRenameAndDowngradesStopIt() = runTest {
        val base = Fixtures.snapshotJson()
        var enabled = true
        val harness =
            Harness(
                this,
                responder = { frame ->
                    if (
                        frame["call"] == JsonPrimitive("snapshot") &&
                            frame["host"] == JsonPrimitive(Fixtures.MINI)
                    ) {
                        val caps = buildJsonObject { put("titleEdits", enabled) }
                        FakeHost.result(frame, JsonObject(base + ("capabilities" to caps)))
                    } else FakeHost.responder()(frame)
                },
            )
        harness.connect(this)
        val action = Action.SetTitle(Fixtures.SHIP, "New title")
        assertFalse(harness.store.act(Fixtures.MAC, action))
        assertFalse(harness.store.act(Fixtures.MINI, action.copy(threadId = "not-owned")))
        assertTrue(harness.store.act(Fixtures.MINI, action))
        enabled = false
        harness.store.resync(Fixtures.MINI)
        runCurrent()
        assertEquals(false, harness.store.host(Fixtures.MINI)?.snapshot?.capabilities?.titleEdits)
        assertFalse(harness.store.act(Fixtures.MINI, action))
        val sent = harness.socket.calls("act").single()
        assertEquals(JsonPrimitive(Fixtures.MINI), sent["host"])
        val expected = buildJsonObject {
            put("action", "set_title")
            put("id", Fixtures.SHIP)
            put("title", action.title)
        }
        assertEquals(expected, sent.getValue("args").jsonObject["action"])
    }
}
