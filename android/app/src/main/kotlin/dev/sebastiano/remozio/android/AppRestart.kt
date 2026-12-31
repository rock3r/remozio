package dev.sebastiano.remozio.android

import android.content.Context
import android.content.Intent
import com.jakewharton.processphoenix.ProcessPhoenix

/** Ends this process and opens the app again. Firebase accepts one project for each process. */
internal object AppRestart {
    private const val SHOW_NOTIFICATION_SETUP = "dev.sebastiano.remozio.android.SHOW_NOTIFICATION_SETUP"

    /** The new process opens the page that shows whether notifications work. */
    fun intoNotificationSetup(context: Context) =
        ProcessPhoenix.triggerRebirth(context, notificationSetup(context))

    fun notificationSetup(context: Context): Intent =
        Intent(context, MainActivity::class.java).setAction(SHOW_NOTIFICATION_SETUP)

    /** The action only selects a page, so it is safe from any caller. */
    fun showsNotificationSetup(intent: Intent?) = intent?.action == SHOW_NOTIFICATION_SETUP
}
