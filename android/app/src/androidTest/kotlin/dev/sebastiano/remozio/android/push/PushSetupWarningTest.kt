package dev.sebastiano.remozio.android.push

import android.Manifest
import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.lifecycle.Lifecycle
import androidx.test.platform.app.InstrumentationRegistry
import dev.sebastiano.remozio.android.MainActivity
import dev.sebastiano.remozio.android.R
import dev.sebastiano.remozio.android.RemozioApplication
import dev.sebastiano.remozio.android.ui.RemozioTheme
import org.junit.Assert.assertEquals
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test

/** A phone that its Macs cannot wake says so, and leads to the page that repairs it. */
class PushSetupWarningTest {
    @get:Rule val ui = createAndroidComposeRule<MainActivity>()

    @Before fun allowNotifications() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        instrumentation.uiAutomation.grantRuntimePermission(instrumentation.targetContext.packageName, Manifest.permission.POST_NOTIFICATIONS)
        // The screens read the permission again when they come back.
        ui.activityRule.scenario.moveToState(Lifecycle.State.STARTED).moveToState(Lifecycle.State.RESUMED)
    }

    @Test fun theRowIsThereOnlyWhileTheUserMustSetUpPush() {
        var push by mutableStateOf<PushClientStatus?>(PushClientStatus.UNCONFIGURED)
        var opened = 0
        ui.activityRule.scenario.onActivity { it.setContent { RemozioTheme { NotificationWarningRow(push) { opened++ } } } }
        waitFor(R.string.push_warning_requests)
        ui.onNodeWithText(text(R.string.push_warning_set_up)).performClick()
        ui.runOnIdle { assertEquals(1, opened) }
        for (working in listOf(PushClientStatus.CLIENT_READY, PushClientStatus.REGISTRATION_FAILED, null)) {
            ui.runOnIdle { push = PushClientStatus.UNCONFIGURED }
            waitFor(R.string.push_warning_requests)
            ui.runOnIdle { push = working }
            ui.waitForIdle()
            ui.onNodeWithText(text(R.string.push_warning_requests)).assertDoesNotExist()
        }
    }

    @Test fun theNotificationsSettingSaysThatItIsNotSetUpAndOpensTheSetup() {
        assumeTrue((ui.activity.application as RemozioApplication).pushClient.status.value == PushClientStatus.UNCONFIGURED)
        ui.onNodeWithText(text(R.string.nav_settings)).performClick()
        waitFor(R.string.settings_not_set_up)
        ui.onNodeWithText(text(R.string.notification_settings_title)).performClick()
        waitFor(R.string.fcm_import_configuration)
        // The tab starts at its first page again.
        ui.onNodeWithText(text(R.string.nav_requests)).performClick()
        ui.onNodeWithText(text(R.string.nav_settings)).performClick()
        waitFor(R.string.settings_not_set_up)
    }

    private fun text(id: Int) = ui.activity.getString(id)
    private fun waitFor(id: Int) = ui.waitUntil(5_000) { ui.onAllNodesWithText(text(id)).fetchSemanticsNodes().isNotEmpty() }
}
