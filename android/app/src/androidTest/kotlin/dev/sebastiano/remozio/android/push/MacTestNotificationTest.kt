package dev.sebastiano.remozio.android.push

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.os.SystemClock
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.test.platform.app.InstrumentationRegistry
import dev.sebastiano.remozio.android.MainActivity
import dev.sebastiano.remozio.android.R
import dev.sebastiano.remozio.android.ui.RemozioTheme
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Rule
import org.junit.Test

class MacTestNotificationTest {
    @get:Rule val ui = createAndroidComposeRule<MainActivity>()
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext.applicationContext
    private val manager = context.getSystemService(NotificationManager::class.java)
    private fun tests() = manager.activeNotifications.filter { it.tag == "remozio.mac-notification-test" }

    @Before fun allow() {
        instrumentation.uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        RequestNotificationChannel.ensure(context, manager)
    }
    @After fun clear() { tests().forEach { manager.cancel(it.tag, it.id) } }

    @Test fun androidShowsATestLikeARequestButItIsNoRequest() {
        assertEquals(LocalNotificationResult.SUBMITTED, AndroidNotificationSetup(context).postMacTest())
        val end = SystemClock.elapsedRealtime() + 5_000
        while (tests().isEmpty() && SystemClock.elapsedRealtime() < end) SystemClock.sleep(20)
        val shown = tests().single(); val value = shown.notification
        assertEquals("The same sound and vibration as a request", RequestNotificationChannel.ID, value.channelId)
        assertEquals("It shows on a locked phone", Notification.VISIBILITY_PUBLIC, value.visibility)
        assertEquals(text(R.string.push_test_title), value.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString())
        assertNull("Nothing to approve or deny", value.actions)
        assertFalse("The app counts these as waiting requests", shown.tag.startsWith("remozio.wake.") || shown.id == 1)
    }

    @Test fun theRowSaysHowFarTheTestCame() {
        var state by mutableStateOf<PushTest?>(null); var sent = 0
        ui.activityRule.scenario.onActivity { it.setContent { RemozioTheme { Column { PushTestRow("Studio", state) { sent++ } } } } }
        val button = ui.onNodeWithContentDescription(context.getString(R.string.push_test_send_from, "Studio"))
        button.performClick(); ui.runOnIdle { assertEquals(1, sent) }
        for ((step, label) in listOf(PushTest.Asking to R.string.push_test_asking, PushTest.Sent to R.string.push_test_sent)) {
            ui.runOnIdle { state = step }
            ui.onNodeWithText(text(label)).assertExists(); button.assertIsNotEnabled()
        }
        for ((step, label) in listOf(PushTest.Failed.NOT_STARTED to R.string.push_test_not_started, PushTest.Failed.UNREACHABLE to R.string.push_test_unreachable,
            PushTest.Failed.NOT_READY to R.string.push_test_not_ready, PushTest.Failed.TOO_SOON to R.string.push_test_too_soon,
            PushTest.Failed.NOT_ARRIVED to R.string.push_test_not_arrived,
            PushTest.Arrived(900, LocalNotificationResult.BLOCKED) to R.string.push_test_blocked)) {
            ui.runOnIdle { state = step }
            ui.onNodeWithText(text(label)).assertExists(); button.assertIsEnabled()
        }
        ui.runOnIdle { state = PushTest.Arrived(2_400, LocalNotificationResult.SUBMITTED) }
        ui.onNodeWithText(context.resources.getQuantityString(R.plurals.push_test_arrived, 2, 2)).assertExists()
    }

    private fun text(id: Int) = context.getString(id)
}
