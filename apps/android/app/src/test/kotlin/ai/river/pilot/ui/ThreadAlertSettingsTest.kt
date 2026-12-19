package ai.river.pilot.ui

import ai.river.pilot.ThreadAlertChoice
import android.Manifest
import android.app.Application
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class, qualifiers = "w411dp-h891dp")
class ThreadAlertSettingsTest : RiverPilotJourneyBase() {
    @Test
    fun threadMenuReflectsEachChoiceWithoutTurningOnNotifications() {
        connect()
        val key = open(host.runningThread)
        fun menu() {
            compose.onNodeWithTag("thread-menu").performClick()
            compose.onNodeWithTag("menu-thread-alerts").performScrollTo().performClick()
        }
        menu()
        compose.onNodeWithTag("thread-alert-Default").assertIsSelected()
        compose.onNodeWithTag("thread-alert-Mute").performClick()
        assertEquals(ThreadAlertChoice.Mute, model.alerts.choice(key))
        menu()
        compose.onNodeWithTag("thread-alert-Mute").assertIsSelected()
        compose.onNodeWithTag("thread-alert-Always").performClick()
        assertFalse(model.alerts.enabled)
        menu()
        compose.onNodeWithTag("thread-alert-Always").assertIsSelected()
        compose.onNodeWithTag("thread-alert-Default").performClick()
        assertEquals(ThreadAlertChoice.Default, model.alerts.choice(key))
        assertEquals(key, model.route)
    }

    @Test
    fun defaultsCanBeChangedIndependentlyAndSurviveTurningOffTheMaster() {
        shadowOf(RuntimeEnvironment.getApplication() as Application)
            .grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        connect()
        compose.runOnIdle { model.showSettings = true }
        val master = compose.onNodeWithTag("thread-alerts")
        val needs = compose.onNodeWithTag("notify-needs-you")
        val replies = compose.onNodeWithTag("notify-replies")
        master.performScrollTo().assertIsOff().performClick()
        replies.performScrollTo().assertIsDisplayed().assertIsOn().performClick()
        needs.assertIsOn().performClick()
        replies.assertIsOff().performClick()
        needs.assertIsOff()
        master.performScrollTo().assertIsOn().performClick()
        needs.assertDoesNotExist()
        master.assertIsOff().performClick()
        needs.performScrollTo().assertIsOff()
        replies.performScrollTo().assertIsOn()
    }
}
