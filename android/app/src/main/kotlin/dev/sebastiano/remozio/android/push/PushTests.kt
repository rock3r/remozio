package dev.sebastiano.remozio.android.push

import dev.remozio.protocol.CborValue
import dev.remozio.protocol.PhonePushRegistrationOutcome
import dev.remozio.protocol.PushData
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/** How far the last test push of one Mac came. */
internal sealed interface PushTest {
    data object Asking : PushTest
    /** The Mac will send the push, and it has not arrived yet. */
    data object Sent : PushTest
    data class Arrived(val afterMillis: Long, val shown: LocalNotificationResult) : PushTest
    enum class Failed : PushTest {
        /** The phone could not read its pairings. */
        NOT_STARTED,
        /** The Mac did not answer. */
        UNREACHABLE,
        /** The Mac has no relay, or it cannot send to this phone yet. */
        NOT_READY,
        /** The Mac sent a test a moment ago. */
        TOO_SOON,
        /** The Mac accepted the test, but no push came. */
        NOT_ARRIVED,
    }
    val running get() = this == Asking || this == Sent
}

/**
 * Asks a Mac for a push that only this phone recognises, by a random identifier. The relay and Firebase see an ordinary
 * wake. The app keeps no test on disk: when Android stops the app before the push arrives, the push fetches requests instead.
 */
internal class PushTests(
    /** Sends the identifier to the Mac and returns its answer. */
    private val ask: suspend (CborValue.Bytes, ByteArray) -> PhonePushRegistrationOutcome,
    /** The tag of an active pairing, or null. */
    private val tag: suspend (CborValue.Bytes) -> CborValue.Bytes?,
    private val show: () -> LocalNotificationResult,
    private val newIdentifier: () -> ByteArray,
    /** Elapsed realtime, because the phone can sleep while it waits. */
    private val clock: () -> Long,
    private val waitMillis: Long = 75_000,
) {
    private class Entry(val identifier: CborValue.Bytes, val tag: CborValue.Bytes, val startedAt: Long)
    private val entries = mutableMapOf<CborValue.Bytes, Entry>()
    private val states = MutableStateFlow<Map<CborValue.Bytes, PushTest>>(emptyMap())
    val status = states.asStateFlow()

    /** Returns when the test has its result. A test that still runs for this Mac makes this call do nothing. */
    suspend fun run(recordID: CborValue.Bytes) {
        val tag = try { tag(recordID) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {
            synchronized(this) { if (states.value[recordID]?.running != true) states.update { it + (recordID to PushTest.Failed.NOT_STARTED) } }
            return
        } ?: return
        // The push can arrive before the Mac's answer, so the phone knows the identifier first.
        val identifier = newIdentifier()
        val entry = Entry(CborValue.Bytes(identifier), tag, clock())
        synchronized(this) {
            if (states.value[recordID]?.running == true) return
            entries[recordID] = entry
            states.update { it + (recordID to PushTest.Asking) }
        }
        try {
            when (ask(recordID, identifier)) {
                PhonePushRegistrationOutcome.TEST_QUEUED -> advance(recordID, entry, PushTest.Sent)
                PhonePushRegistrationOutcome.TEST_LIMITED -> advance(recordID, entry, PushTest.Failed.TOO_SOON)
                else -> advance(recordID, entry, PushTest.Failed.NOT_READY)
            }
        } catch (cancelled: CancellationException) { advance(recordID, entry, PushTest.Failed.UNREACHABLE); throw cancelled }
        catch (_: Exception) { advance(recordID, entry, PushTest.Failed.UNREACHABLE) }
        while (isWaiting(recordID, entry) && clock() - entry.startedAt < waitMillis) delay(1_000)
        advance(recordID, entry, PushTest.Failed.NOT_ARRIVED)
    }

    /** True for a test push, also when it comes late or twice. It then belongs to no request. */
    fun received(wake: PushData.Wake): Boolean = synchronized(this) {
        val identifier = CborValue.Bytes(wake.identifier)
        val (recordID, entry) = entries.entries.firstOrNull {
            it.value.identifier == identifier && it.value.tag == CborValue.Bytes(wake.enrollmentTag)
        } ?: return false
        if (states.value[recordID] !is PushTest.Arrived) {
            val after = clock() - entry.startedAt
            val arrived = PushTest.Arrived(after, show())
            states.update { it + (recordID to arrived) }
        }
        true
    }

    /** Pairing invokes this before it changes the pairings. */
    fun forget(recordIDs: Set<CborValue.Bytes>) = synchronized(this) {
        entries -= recordIDs
        states.update { it - recordIDs }
    }

    private fun isWaiting(recordID: CborValue.Bytes, entry: Entry) = synchronized(this) {
        entries[recordID] === entry && states.value[recordID] == PushTest.Sent
    }
    /** A result stays as it is: only a test that still runs can move on. */
    private fun advance(recordID: CborValue.Bytes, entry: Entry, next: PushTest) = synchronized(this) {
        if (entries[recordID] === entry && states.value[recordID]?.running == true) states.update { it + (recordID to next) }
    }
}
