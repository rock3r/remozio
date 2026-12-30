package dev.sebastiano.remozio.android.push

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.core.app.NotificationCompat
import dev.sebastiano.remozio.android.AppRestart
import dev.sebastiano.remozio.android.MainActivity
import dev.sebastiano.remozio.android.R

internal object RequestNotificationChannel {
    /** Requests that wait for a decision. */
    const val ID = "urgent_approval_requests"
    /** Silent notes: the app is loading a request, or a request ended. */
    const val RESULTS_ID = "request_results"
    /** Android never changes the vibration of a channel that exists, so the urgent channel needed a new ID. */
    private const val RETIRED_ID = "approval_requests"
    private val VIBRATION = longArrayOf(0, 400, 200, 400, 200, 800)

    fun ensure(context: Context, manager: NotificationManager) {
        manager.deleteNotificationChannel(RETIRED_ID)
        fun channel(id: String, name: Int, description: Int, importance: Int) =
            NotificationChannel(id, context.getString(name), importance).apply {
                this.description = context.getString(description)
            }
        manager.createNotificationChannels(listOf(
            channel(ID, R.string.request_notification_channel, R.string.request_notification_channel_description,
                NotificationManager.IMPORTANCE_HIGH).apply { vibrationPattern = VIBRATION; enableVibration(true) },
            channel(RESULTS_ID, R.string.request_results_channel, R.string.request_results_channel_description,
                NotificationManager.IMPORTANCE_LOW)))
    }
}

/** Only local notification diagnostics. No enrollment, provider or request authority is accessed. */
internal class AndroidNotificationSetup(context: Context) {
    private val app = context.applicationContext
    private val manager get() = requireNotNull(app.getSystemService(NotificationManager::class.java))

    fun read(): NotificationAccess = try {
        notificationAccess(app.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED,
            manager.areNotificationsEnabled(), manager.getNotificationChannel(RequestNotificationChannel.ID)?.importance)
    } catch (_: RuntimeException) { NotificationAccess.UNAVAILABLE }

    fun prepare(): Boolean = try { RequestNotificationChannel.ensure(app, manager); true }
        catch (_: RuntimeException) { false }

    fun settingsIntent(channel: Boolean): Intent = Intent(
        if (channel) Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS else Settings.ACTION_APP_NOTIFICATION_SETTINGS,
    ).putExtra(Settings.EXTRA_APP_PACKAGE, app.packageName).apply {
        if (channel) putExtra(Settings.EXTRA_CHANNEL_ID, RequestNotificationChannel.ID)
    }

    fun postLocalTest(): LocalNotificationResult = postTest(TEST_TAG, R.string.notification_test_title, R.string.notification_test_body,
        PendingIntent.getActivity(app, 1, Intent(app, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))

    /** A push that this phone asked a Mac for has arrived. Tapping it opens the page with the result. */
    fun postMacTest(): LocalNotificationResult = postTest(MAC_TEST_TAG, R.string.push_test_title, R.string.push_test_body,
        PendingIntent.getActivity(app, 2, AppRestart.notificationSetup(app), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))

    private fun postTest(tag: String, title: Int, body: Int, open: PendingIntent): LocalNotificationResult {
        if (!read().canTest) return LocalNotificationResult.BLOCKED
        return try {
            if (app.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                return LocalNotificationResult.BLOCKED
            }
            val notification = NotificationCompat.Builder(app, RequestNotificationChannel.ID)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(app.getString(title))
                .setContentText(app.getString(body))
                .setContentIntent(open).setAutoCancel(true)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setCategory(NotificationCompat.CATEGORY_STATUS).setTimeoutAfter(60_000).build()
            manager.notify(tag, TEST_ID, notification)
            LocalNotificationResult.SUBMITTED
        } catch (_: SecurityException) { LocalNotificationResult.BLOCKED }
          catch (_: RuntimeException) { LocalNotificationResult.FAILED }
    }

    private companion object {
        const val TEST_TAG = "remozio.local-notification-test"
        const val MAC_TEST_TAG = "remozio.mac-notification-test"
        /** Requests use 1, and the app counts those as waiting. */
        const val TEST_ID = 2
    }
}
