package dev.sebastiano.remozio.android.push

import dev.remozio.protocol.CborValue
import dev.remozio.protocol.PhonePushRegistrationOutcome
import dev.remozio.protocol.PushData
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Test
import java.io.IOException
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class PushTestsTest {
    private val mac = id(1, 16)
    private val tag = id(2)
    private var next = 10
    private var shown = 0
    private var asked = mutableListOf<ByteArray>()
    private var showResult = LocalNotificationResult.SUBMITTED

    private fun id(value: Int, size: Int = 32) = CborValue.Bytes(ByteArray(size) { value.toByte() })
    private fun wake(identifier: Int, enrollmentTag: CborValue.Bytes = tag) =
        PushData.Wake(ByteArray(32) { identifier.toByte() }, enrollmentTag.copyBytes())
    private fun TestScope.tests(answer: suspend () -> PhonePushRegistrationOutcome = { PhonePushRegistrationOutcome.TEST_QUEUED }) =
        PushTests({ _, identifier -> asked += identifier; answer() }, { if (it == mac) tag else null }, { shown++; showResult },
            { ByteArray(32) { next.toByte() }.also { next++ } }, { currentTime })

    @Test fun aTestPushIsShownOnceAndBelongsToNoRequest() = runTest {
        val tests = tests()
        val run = launch { tests.run(mac) }; runCurrent()
        assertEquals(PushTest.Sent, tests.status.value[mac])
        advanceTimeBy(4_000)
        assertFalse(tests.received(wake(99)), "Another push is a request")
        assertFalse(tests.received(wake(10, id(3))), "The tag of another pairing")
        assertTrue(tests.received(wake(10)))
        assertTrue(tests.received(wake(10)), "Firebase can deliver a push twice")
        assertEquals(1, shown)
        assertEquals(PushTest.Arrived(4_000, LocalNotificationResult.SUBMITTED), tests.status.value[mac])
        advanceTimeBy(100_000); assertTrue(run.isCompleted)
        assertEquals(PushTest.Arrived(4_000, LocalNotificationResult.SUBMITTED), tests.status.value[mac])
    }

    @Test fun thePushCanArriveBeforeTheAnswerOfTheMac() = runTest {
        val answer = CompletableDeferred<PhonePushRegistrationOutcome>()
        val tests = tests { answer.await() }
        launch { tests.run(mac) }; runCurrent()
        assertEquals(PushTest.Asking, tests.status.value[mac])
        assertTrue(tests.received(wake(10)))
        answer.complete(PhonePushRegistrationOutcome.TEST_QUEUED); runCurrent()
        assertIs<PushTest.Arrived>(tests.status.value[mac])
    }

    @Test fun aPushThatDoesNotComeFailsAndALateOneStillCounts() = runTest {
        val tests = tests()
        launch { tests.run(mac) }; advanceTimeBy(74_000)
        assertEquals(PushTest.Sent, tests.status.value[mac])
        advanceTimeBy(3_000)
        assertEquals(PushTest.Failed.NOT_ARRIVED, tests.status.value[mac])
        assertTrue(tests.received(wake(10)))
        assertIs<PushTest.Arrived>(tests.status.value[mac])
    }

    @Test fun eachAnswerOfTheMacHasItsOwnResult() = runTest {
        for ((answer, expected) in mapOf(PhonePushRegistrationOutcome.TEST_LIMITED to PushTest.Failed.TOO_SOON,
            PhonePushRegistrationOutcome.UNAVAILABLE to PushTest.Failed.NOT_READY)) {
            val tests = tests { answer }; tests.run(mac)
            assertEquals(expected, tests.status.value[mac])
        }
        val tests = tests { throw IOException("offline") }; tests.run(mac)
        assertEquals(PushTest.Failed.UNREACHABLE, tests.status.value[mac])
        assertEquals(0, shown)
    }

    @Test fun aFailedReadOfThePairingsEndsTheTestAndNotTheApp() = runTest {
        var broken = true
        val tests = PushTests({ _, identifier -> asked += identifier; PhonePushRegistrationOutcome.TEST_LIMITED },
            { if (broken) throw IOException("storage") else tag }, { showResult }, { ByteArray(32) }, { currentTime })
        tests.run(mac)
        assertEquals(PushTest.Failed.NOT_STARTED, tests.status.value[mac]); assertTrue(asked.isEmpty())
        broken = false; tests.run(mac)
        assertEquals(PushTest.Failed.TOO_SOON, tests.status.value[mac])
    }

    @Test fun aBlockedNotificationIsNotASuccess() = runTest {
        showResult = LocalNotificationResult.BLOCKED
        val tests = tests(); launch { tests.run(mac) }; runCurrent()
        assertTrue(tests.received(wake(10)))
        assertEquals(PushTest.Arrived(0, LocalNotificationResult.BLOCKED), tests.status.value[mac])
    }

    @Test fun aSecondTapWaitsForTheFirstTestAndANewTestReplacesAnOldOne() = runTest {
        val tests = tests()
        launch { tests.run(mac) }; runCurrent()
        tests.run(mac)
        assertEquals(1, asked.size)
        assertTrue(tests.received(wake(10)))
        launch { tests.run(mac) }; runCurrent()
        assertEquals(2, asked.size)
        assertEquals(PushTest.Sent, tests.status.value[mac])
        assertFalse(tests.received(wake(10)), "Only the newest test counts")
    }

    @Test fun aRemovedPairingForgetsItsTestAndAnUnknownMacGetsNone() = runTest {
        val tests = tests()
        launch { tests.run(mac) }; runCurrent()
        tests.forget(setOf(mac))
        assertTrue(tests.status.value.isEmpty())
        assertFalse(tests.received(wake(10)))
        advanceTimeBy(100_000); assertTrue(tests.status.value.isEmpty())
        tests.run(id(9, 16)); assertEquals(1, asked.size)
    }
}
