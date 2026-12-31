package dev.sebastiano.remozio.android

import android.content.Intent
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test

/** A real restart ends the test process too, so this covers only the page that the new process opens. */
class AppRestartTest {
    @get:Rule val ui = createEmptyComposeRule()

    @Test fun theRestartedAppShowsWhetherNotificationsWork() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        ActivityScenario.launch<MainActivity>(AppRestart.notificationSetup(context)).use { waitFor(R.string.registration_status_title) }
        ActivityScenario.launch<MainActivity>(Intent(context, MainActivity::class.java)).use { waitFor(R.string.nav_requests) }
    }

    private fun waitFor(id: Int) {
        val text = InstrumentationRegistry.getInstrumentation().targetContext.getString(id)
        ui.waitUntil(10_000) { ui.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }
    }
}
