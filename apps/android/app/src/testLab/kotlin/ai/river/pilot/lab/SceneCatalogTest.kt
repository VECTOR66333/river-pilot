package ai.river.pilot.lab

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SceneCatalogTest {
    @Test
    fun baselineIsCompleteAndEveryFrameHasAUniqueDestination() {
        assertEquals(SceneCatalog.scenes.size, SceneCatalog.byId.size)
        assertEquals(Group.entries.toSet(), SceneCatalog.scenes.map { it.group }.toSet())
        val frames = matrix("baseline", "sweep")
        assertEquals(359, frames.map { it.path }.distinct().size)
        assertEquals(143, frames.map { it.scene }.distinct().size)
        assertEquals(47, frames.count { it.preset == "large" })
        assertEquals(26, frames.count { it.preset == "wide" })
        assertEquals(Group.entries.toSet(), matrix("smoke", "light").map { it.scene.group }.toSet())
        for (scene in SceneCatalog.scenes) {
            assertTrue(scene.id, scene.id.matches(Regex("[a-zA-Z0-9-]+")))
            assertTrue(scene.id, scene.readyTag.isNotBlank())
            assertEquals(scene.id, Renderer.entries.toSet(), scene.renderers)
        }
    }

    @Test
    fun selectsExactStatesAndGroupsWithoutFallingBackToASweep() {
        val pair = matrix("question-choice", "reference")
        assertEquals(listOf(Mode.Light, Mode.Dark), pair.map { it.display.mode })
        assertTrue(
            matrix("Docs & briefs", "large").all {
                it.scene.group == Group.Docs && it.display.font == 150
            }
        )
        assertThrows(IllegalArgumentException::class.java) { matrix("missing", "light") }
    }
}
