package dev.remozio.phone.transport

import dev.remozio.phone.audit.AuditArchiveCipher
import dev.remozio.phone.audit.AuditCacheBinding
import dev.remozio.phone.audit.AuditEvidenceLimits
import dev.remozio.phone.audit.AuditExchange
import dev.remozio.phone.audit.AuditHistoryQuery
import dev.remozio.phone.audit.AuditPageLimits
import dev.remozio.phone.audit.AuditPageQuery
import dev.remozio.phone.audit.AuditQuery
import dev.remozio.phone.audit.AuditRoundLimits
import dev.remozio.phone.audit.AuditSyncFailure
import dev.remozio.phone.audit.AuditSyncPhase
import dev.remozio.phone.audit.AuditSyncSession
import dev.remozio.phone.audit.EncryptedAuditCache
import dev.remozio.phone.audit.PhoneAuditSyncConnection
import dev.remozio.phone.enrollment.EnrollmentKeyReference
import dev.remozio.phone.enrollment.EnrollmentKeyRole
import dev.remozio.phone.enrollment.EnrollmentPhase
import dev.remozio.phone.enrollment.PhoneEnrollment
import dev.remozio.phone.enrollment.StoredPhoneEnrollment
import dev.remozio.phone.requests.ElapsedInstant
import dev.remozio.protocol.AuditAuthentication
import dev.remozio.protocol.AuditBatchSigningInput
import dev.remozio.protocol.AuditCategory
import dev.remozio.protocol.AuditEventKind
import dev.remozio.protocol.AuditEventMetadata
import dev.remozio.protocol.AuditHistoryDisposition
import dev.remozio.protocol.AuditHistoryStatusSigningInput
import dev.remozio.protocol.AuditOutcome
import dev.remozio.protocol.AuditReason
import dev.remozio.protocol.CborLimits
import dev.remozio.protocol.CborValue
import dev.remozio.protocol.DeterministicCbor
import java.io.IOException
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class PhoneAuditSyncConnectionTest {
    private class Storage : dev.remozio.phone.audit.AuditCiphertextStorage {
        var writes = 0
        var closed = false
        var failWrite = false
        var failClose = false
        var ciphertext: ByteArray? = null
        override fun read(maximumBytes: Int): ByteArray? = ciphertext?.copyOf()
        override fun replace(ciphertext: ByteArray) {
            check(!closed)
            writes++
            if (failWrite) throw IOException("Synthetic storage refusal")
            this.ciphertext = ciphertext.copyOf()
        }
        override fun close() {
            if (failClose) throw IOException("Synthetic close failure")
            closed = true
        }
    }

    private class FakePeer(
        private val reply: suspend (AuditQuery) -> PhoneAuditResult,
    ) : AuditExchange {
        var queries = 0
        var closes = 0
        var joins = 0
        var failJoin = false
        val waiting = CompletableDeferred<Unit>()
        val joining = CompletableDeferred<Unit>()
        var joinGate: CompletableDeferred<Unit>? = null

        override suspend fun exchange(query: AuditQuery): PhoneAuditResult {
            queries++
            waiting.complete(Unit)
            return reply(query)
        }

        override fun close() {
            closes++
        }

        override suspend fun closeAndJoin() {
            joins++
            joining.complete(Unit)
            joinGate?.await()
            if (failJoin) throw IOException("Synthetic wire cleanup failure")
        }
    }

    private class Fixture(phone: Int = 3) {
        var now = 100uL
        fun clock() = ElapsedInstant(1L, now)
        val record = enrollment(phone)
        val storage = Storage()
        val cache = EncryptedAuditCache.open(
            storage,
            AuditArchiveCipher(aesKey, bound.maxBytes),
            AuditCacheBinding(id(20), id(21), record.enrollment.authorityPublicKey.copyBytes()),
            AuditPageLimits(bound, bound, bound, 8, bound, bound),
            AuditEvidenceLimits(100, 1_000_000, 100, 20),
            bound,
        )
        val session = AuditSyncSession(cache, 20, 1_000u, ::clock)

        fun unverified(
            query: AuditQuery,
            signer: KeyPair = rootKey,
            targetRecord: StoredPhoneEnrollment = record,
        ): PhoneAuditResult.Unverified {
            val body = body(query)
            val input = when (query) {
                is AuditHistoryQuery -> AuditHistoryStatusSigningInput.make(1u, body, bound, bound)
                is AuditPageQuery -> AuditBatchSigningInput.make(1u, body, bound, bound)
            }
            val sig = sign(signer, input)
            return PhoneAuditResult.Unverified(query, targetRecord, CborValue.Bytes(body), CborValue.Bytes(sig))
        }

        private fun descriptor() = fields(
            0uL to number(1u), 1uL to bytes(20), 2uL to bytes(21), 3uL to bytes(30),
            4uL to number(7u), 5uL to number(1u), 6uL to CborValue.Null, 7uL to CborValue.Null, 8uL to CborValue.Null,
        )

        private fun body(query: AuditQuery): ByteArray = when (query) {
            is AuditHistoryQuery -> {
                val available = query.requestedEpoch?.contentEquals(id(30)) == true
                val disposition = when {
                    query.requestedEpoch == null -> AuditHistoryDisposition.DISCOVERY
                    !available -> AuditHistoryDisposition.UNAVAILABLE
                    checkNotNull(query.requestedAfter) > 1u -> AuditHistoryDisposition.CURSOR_AHEAD
                    else -> AuditHistoryDisposition.AVAILABLE
                }
                fields(
                    0uL to number(1u), 1uL to bytes(20), 2uL to bytes(21), 3uL to CborValue.Bytes(query.queryNonce),
                    4uL to (query.requestedEpoch?.let { CborValue.Bytes(it) } ?: CborValue.Null),
                    5uL to (query.requestedAfter?.let(::number) ?: CborValue.Null),
                    6uL to number(disposition.tag), 7uL to CborValue.Bytes(descriptor()),
                    8uL to number(0u), 9uL to number(1u),
                    10uL to (if (available) CborValue.Bytes(descriptor()) else CborValue.Null),
                    11uL to (if (available) number(0u) else CborValue.Null),
                    12uL to (if (available) number(1u) else CborValue.Null),
                )
            }
            is AuditPageQuery -> {
                val event = AuditEventMetadata(
                    id(31), id(20), id(21), id(30), 1u, id(32), null, null,
                    AuditEventKind.REQUEST_CREATED, AuditCategory.COMMAND, null, null,
                    AuditAuthentication.SYSTEM, AuditOutcome.ACCEPTED, AuditReason.NONE, null, null,
                ).encode(bound)
                fields(
                    0uL to number(1u), 1uL to bytes(20), 2uL to bytes(21), 3uL to CborValue.Bytes(query.journalEpoch),
                    4uL to number(query.epochCreationGeneration), 5uL to number(query.requestedAfter),
                    6uL to number(0u), 7uL to number(1u), 8uL to CborValue.Bytes(query.queryNonce),
                    9uL to CborValue.ArrayValue(listOf(CborValue.Bytes(event))),
                )
            }
        }
    }

    @Test fun settingsCapturedOnceAndSharedByEveryQueryUntilNextRound() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        var currentLimits = AuditRoundLimits(2, 1_000)
        val observed = mutableListOf<AuditRoundLimits>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, limits ->
                observed += limits
                if (observed.size == 1) currentLimits = AuditRoundLimits(4, 9_000)
                FakePeer { q -> f.unverified(q) }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { currentLimits },
            dispatcher = dispatcher,
        )
        assertTrue(connection.refresh())
        assertEquals(listOf(AuditRoundLimits(2, 1_000), AuditRoundLimits(2, 1_000)), observed)
        val firstProofs = f.cache.snapshot().proofs.map { it.canonicalBody }.toSet()
        assertEquals(2, firstProofs.size)
        assertFalse(f.storage.closed)

        assertTrue(connection.refresh())
        assertEquals(AuditRoundLimits(4, 9_000), observed.last())
        val secondProofs = f.cache.snapshot().proofs.map { it.canonicalBody }.toSet()
        assertTrue(secondProofs.containsAll(firstProofs))
        assertEquals(3, secondProofs.size)
        assertFalse(f.storage.closed)
        connection.closeAndJoin()
        assertTrue(f.storage.closed)
    }

    @Test fun explicitContinuationUsesNewLimitsWithoutDroppingPausedEvidenceOrReopeningCache() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        var currentLimits = AuditRoundLimits(1, 1_000)
        val timeouts = mutableListOf<Long>()
        val budgets = mutableListOf<Int>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, limits ->
                timeouts += limits.timeoutMillis
                budgets += limits.responseBudget
                FakePeer { q -> f.unverified(q) }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { currentLimits },
            dispatcher = dispatcher,
        )
        assertTrue(connection.refresh())
        assertEquals(AuditSyncPhase.PAUSED, connection.state.value.phase)
        assertEquals(1, f.storage.writes)
        assertFalse(f.storage.closed)

        currentLimits = AuditRoundLimits(2, 5_000)
        assertTrue(connection.resume())
        assertEquals(AuditSyncPhase.COMPLETE, connection.state.value.phase)
        assertEquals(listOf(1_000L, 5_000L), timeouts)
        assertEquals(listOf(1, 2), budgets)
        assertEquals(2, f.cache.snapshot().proofs.size)
        assertEquals(2, f.storage.writes)
        assertFalse(f.storage.closed)
        connection.closeAndJoin()
    }

    @Test fun savingALongerTimeoutCannotExtendAnInflightRoundOrReadSettingsFromBusyCalls() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        var currentLimits = AuditRoundLimits(2, 1_000)
        var reads = 0
        val peers = mutableListOf<FakePeer>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> FakePeer { awaitCancellation() }.also { peers += it } },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { reads++; currentLimits },
            dispatcher = dispatcher,
        )
        val active = async { connection.refresh() }
        runCurrent()
        assertEquals(1, peers.size)
        assertTrue(peers.single().waiting.isCompleted)

        currentLimits = AuditRoundLimits(2, 60_000)
        assertFalse(connection.refresh())
        assertFalse(connection.resume())
        assertEquals(1, reads)

        advanceTimeBy(1_000)
        runCurrent()
        assertFalse(active.await())
        assertEquals(1, peers.single().joins)
        assertNull(connection.state.value.lastCompletedAt)
        assertEquals(AuditSyncFailure.TRANSPORT, connection.state.value.failure)
        connection.closeAndJoin()
    }

    @Test fun completesSignedHistoryAndPageWithOneJoinedStreamPerQuery() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val peers = mutableListOf<FakePeer>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> FakePeer { q -> f.unverified(q) }.also { peers += it } },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertTrue(connection.refresh())
        assertEquals(AuditSyncPhase.COMPLETE, connection.state.value.phase)
        assertEquals(2, f.cache.snapshot().proofs.size)
        assertEquals(2, f.storage.writes)
        assertEquals(2, peers.size)
        assertTrue(peers.all { it.queries == 1 && it.joins == 1 })
        assertNotNull(connection.state.value.lastCompletedAt)
        assertFalse(f.storage.closed)

        connection.closeAndJoin()
        assertTrue(f.storage.closed)
        assertEquals(AuditSyncPhase.CLOSED, connection.state.value.phase)
    }

    @Test fun responseBudgetPausesAndExplicitResumeKeepsOriginalRound() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val peers = mutableListOf<FakePeer>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> FakePeer { q -> f.unverified(q) }.also { peers += it } },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(1, 1_000) },
            dispatcher = dispatcher,
        )
        assertTrue(connection.refresh())
        assertEquals(AuditSyncPhase.PAUSED, connection.state.value.phase)
        assertEquals(1, f.storage.writes)
        assertNull(connection.state.value.lastCompletedAt)

        assertFalse(connection.refresh())
        assertEquals(1, peers.size)

        assertTrue(connection.resume())
        assertEquals(AuditSyncPhase.COMPLETE, connection.state.value.phase)
        assertEquals(2, peers.size)
        assertEquals(2, f.storage.writes)
        connection.closeAndJoin()
    }

    @Test fun revocationAfterReplyCannotWriteOrPublishSuccess() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        var current = true
        val peers = mutableListOf<FakePeer>()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                FakePeer { q ->
                    f.unverified(q).also { current = false }
                }.also { peers += it }
            },
            withCurrent = { action -> if (current) { action(f.record); true } else false },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertFalse(connection.refresh())
        assertEquals(0, f.storage.writes)
        assertNull(connection.state.value.lastCompletedAt)
        assertEquals(AuditSyncPhase.FAILED, connection.state.value.phase)
        assertEquals(1, peers.single().joins)
        connection.closeAndJoin()
    }

    @Test fun absentOrWrongCurrentEnrollmentCannotOpenFirstStream() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val other = enrollment(phone = 99)
        // Absent (gate returns false).
        run {
            val f = Fixture()
            var opened = 0
            val connection = PhoneAuditSyncConnection(
                record = f.record,
                session = f.session,
                open = { _, _, _ -> opened++; error("must not open") },
                withCurrent = { false },
                roundLimits = { AuditRoundLimits() },
                dispatcher = dispatcher,
            )
            assertFalse(connection.refresh())
            assertEquals(0, opened)
            connection.closeAndJoin()
        }
        // Wrong phone enrollment passed to gate.
        run {
            val f = Fixture()
            var opened = 0
            val connection = PhoneAuditSyncConnection(
                record = f.record,
                session = f.session,
                open = { _, _, _ -> opened++; error("must not open") },
                withCurrent = { action -> action(other); true },
                roundLimits = { AuditRoundLimits() },
                dispatcher = dispatcher,
            )
            assertFalse(connection.refresh())
            assertEquals(0, opened)
            connection.closeAndJoin()
        }
        // Mismatched enrollment/session constructor.
        run {
            val f = Fixture()
            val mismatched = StoredPhoneEnrollment(
                PhoneEnrollment(
                    id(1), id(77), id(21), id(3), id(4), "Other host",
                    rootKey.public.encoded.takeLast(65).toByteArray(),
                    macTransportKey.public.encoded,
                    localKey(EnrollmentKeyRole.TRANSPORT, phoneTransportKey),
                    localKey(EnrollmentKeyRole.DECISION, decisionKey),
                    localKey(EnrollmentKeyRole.BIOMETRIC, biometricKey),
                    ByteArray(32) { 5 }, null,
                ),
                EnrollmentPhase.ACTIVE,
            )
            assertFailsWith<IllegalArgumentException> {
                PhoneAuditSyncConnection(
                    record = mismatched,
                    session = f.session,
                    open = { _, _, _ -> error("unreachable") },
                    withCurrent = { true },
                    roundLimits = { AuditRoundLimits() },
                    dispatcher = dispatcher,
                )
            }
            f.session.close()
        }
    }

    @Test fun busyRefreshDoesNotQueueAndCancellationJoinsWithoutClosingCache() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val peers = mutableListOf<FakePeer>()
        var block = true
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                FakePeer { q ->
                    if (block) awaitCancellation() else f.unverified(q)
                }.also { peers += it }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 5_000) },
            dispatcher = dispatcher,
        )
        val first = async { connection.refresh() }
        runCurrent()
        assertEquals(1, peers.size)
        assertFalse(connection.refresh())
        assertFalse(connection.resume())
        assertEquals(1, peers.size)

        first.cancelAndJoin()
        assertEquals(1, peers.single().joins)
        assertEquals(AuditSyncPhase.CANCELLED, connection.state.value.phase)
        assertFalse(f.storage.closed)

        block = false
        assertTrue(connection.refresh())
        assertEquals(AuditSyncPhase.COMPLETE, connection.state.value.phase)
        connection.closeAndJoin()
    }

    @Test fun retirementWaitsForActualStreamJoinBeforeClosingCache() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val gate = CompletableDeferred<Unit>()
        val peer = FakePeer { awaitCancellation() }.also { it.joinGate = gate }
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> peer },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 5_000) },
            dispatcher = dispatcher,
        )
        val active = async { connection.refresh() }
        runCurrent()
        val retiring = async { connection.closeAndJoin() }
        runCurrent()
        assertTrue(peer.joining.isCompleted)
        assertFalse(retiring.isCompleted)
        assertFalse(f.storage.closed)
        assertEquals(0, f.storage.writes)

        gate.complete(Unit)
        runCurrent()
        retiring.await()
        runCatching { active.await() }
        assertTrue(f.storage.closed)
        assertEquals(AuditSyncPhase.CLOSED, connection.state.value.phase)
    }

    @Test fun retirementUnderEnrollmentMutexCancelsWaitingAcceptanceWithoutDeadlock() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val holdMutex = CompletableDeferred<Unit>()
        var checkCount = 0
        val f = Fixture()
        val mutex = Mutex()
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                FakePeer { q ->
                    f.unverified(q).also { holdMutex.complete(Unit) }
                }
            },
            withCurrent = { action ->
                checkCount++
                if (checkCount == 4) {
                    mutex.withLock { action(f.record); true }
                } else {
                    action(f.record); true
                }
            },
            roundLimits = { AuditRoundLimits(20, 5_000) },
            dispatcher = dispatcher,
        )
        mutex.lock()
        try {
            val job = async { connection.refresh() }
            runCurrent()
            assertTrue(holdMutex.isCompleted)
            assertEquals(4, checkCount)
            assertFalse(job.isCompleted)
            // Calling closeAndJoin while still holding mutex must cancel job and finish without deadlock.
            connection.closeAndJoin()
            runCatching { job.await() }
        } finally {
            mutex.unlock()
        }
        assertEquals(0, f.storage.writes)
        assertTrue(f.storage.closed)
        assertNull(connection.state.value.lastCompletedAt)
    }

    @Test fun timeoutClosesQueryAndAllowsOnlyAFreshRound() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val peers = mutableListOf<FakePeer>()
        var hangFirst = true
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                FakePeer { q ->
                    if (hangFirst) {
                        hangFirst = false
                        awaitCancellation()
                    } else {
                        f.unverified(q)
                    }
                }.also { peers += it }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 100) },
            dispatcher = dispatcher,
        )
        val active = async { connection.refresh() }
        runCurrent()
        advanceTimeBy(100)
        runCurrent()
        assertFalse(active.await())
        assertEquals(0, f.storage.writes)
        assertEquals(1, peers.single().joins)
        assertEquals(AuditSyncFailure.TRANSPORT, connection.state.value.failure)

        assertTrue(connection.refresh())
        assertEquals(3, peers.size)
        connection.closeAndJoin()
    }

    @Test fun wrongSignatureAndStorageFailureCannotAdvanceCompletion() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        // (a) Wrong signing key.
        run {
            val f = Fixture()
            val connection = PhoneAuditSyncConnection(
                record = f.record,
                session = f.session,
                open = { _, _, _ -> FakePeer { q -> f.unverified(q, signer = wrongRootKey) } },
                withCurrent = { action -> action(f.record); true },
                roundLimits = { AuditRoundLimits(20, 1_000) },
                dispatcher = dispatcher,
            )
            assertFalse(connection.refresh())
            assertEquals(AuditSyncFailure.INVALID_RESPONSE, connection.state.value.failure)
            assertEquals(0, f.storage.writes)
            assertNull(connection.state.value.lastCompletedAt)
            connection.closeAndJoin()
        }
        // (b) Storage write failure.
        run {
            val f = Fixture().also { it.storage.failWrite = true }
            val peers = mutableListOf<FakePeer>()
            val connection = PhoneAuditSyncConnection(
                record = f.record,
                session = f.session,
                open = { _, _, _ -> FakePeer { q -> f.unverified(q) }.also { peers += it } },
                withCurrent = { action -> action(f.record); true },
                roundLimits = { AuditRoundLimits(20, 1_000) },
                dispatcher = dispatcher,
            )
            assertFalse(connection.refresh())
            assertEquals(AuditSyncFailure.STORAGE, connection.state.value.failure)
            assertNull(connection.state.value.lastCompletedAt)
            assertTrue(f.cache.snapshot().proofs.isEmpty())
            assertFalse(connection.refresh())
            assertEquals(1, peers.size)
            connection.closeAndJoin()
        }
    }

    @Test fun unsettledCleanupKeepsCacheOwnedAndBlocksNewOperations() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        var firstPeer: FakePeer? = null
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                FakePeer { q -> f.unverified(q) }.also {
                    if (firstPeer == null) {
                        it.failJoin = true
                        firstPeer = it
                    }
                }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertFalse(connection.refresh())
        assertFalse(f.storage.closed)
        assertEquals(1, f.cache.snapshot().proofs.size)
        assertFailsWith<IllegalStateException> { connection.refresh() }
        assertFailsWith<IOException> { connection.closeAndJoin() }
        assertFalse(f.storage.closed)

        firstPeer!!.failJoin = false
        connection.closeAndJoin()
        assertTrue(f.storage.closed)
    }

    @Test fun lateOpeningTransportIsJoinedBeforeRetirementReleasesCache() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val openStarted = CompletableDeferred<Unit>()
        val allowOpenFinish = CompletableDeferred<Unit>()
        val latePeer = FakePeer { awaitCancellation() }
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                withContext(NonCancellable) {
                    openStarted.complete(Unit)
                    allowOpenFinish.await()
                    latePeer
                }
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 5_000) },
            dispatcher = dispatcher,
        )
        val active = async { connection.refresh() }
        runCurrent()
        assertTrue(openStarted.isCompleted)
        val retiring = async { connection.closeAndJoin() }
        runCurrent()
        assertFalse(retiring.isCompleted)
        assertFalse(f.storage.closed)

        allowOpenFinish.complete(Unit)
        runCurrent()
        retiring.await()
        runCatching { active.await() }
        assertEquals(1, latePeer.joins)
        assertEquals(0, f.storage.writes)
        assertTrue(f.storage.closed)
    }

    @Test fun resultForAnotherQueryCannotReachCache() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        val otherFixture = Fixture().also { it.session.start() }
        val foreignQuery = assertNotNull(otherFixture.session.next())
        val foreignResult = otherFixture.unverified(foreignQuery, targetRecord = f.record)
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> FakePeer { foreignResult } },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertFalse(connection.refresh())
        assertEquals(0, f.storage.writes)
        assertNull(connection.state.value.lastCompletedAt)
        connection.closeAndJoin()
        otherFixture.session.close()
    }

    @Test fun operationCannotRetireItselfOrDeadlockItsParentJob() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture()
        lateinit var owner: PhoneAuditSyncConnection
        owner = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ ->
                owner.closeAndJoin()
                error("unreachable")
            },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertFalse(owner.refresh())
        assertEquals(0, f.storage.writes)
        assertFalse(f.storage.closed)
        owner.closeAndJoin()
        assertTrue(f.storage.closed)
    }

    @Test fun failedCacheClosureCannotBeMistakenForAReleasedOwnerOnRetry() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val f = Fixture().also { it.storage.failClose = true }
        val connection = PhoneAuditSyncConnection(
            record = f.record,
            session = f.session,
            open = { _, _, _ -> error("unreachable") },
            withCurrent = { action -> action(f.record); true },
            roundLimits = { AuditRoundLimits(20, 1_000) },
            dispatcher = dispatcher,
        )
        assertFailsWith<IOException> { connection.closeAndJoin() }
        assertFalse(f.storage.closed)
        f.storage.failClose = false
        assertFailsWith<IllegalStateException> { connection.closeAndJoin() }
        assertFalse(f.storage.closed)
    }

    companion object {
        private val bound = CborLimits(65_536, 8, 2_048)
        private val rootKey: KeyPair = ecKey()
        private val wrongRootKey: KeyPair = ecKey()
        private val macTransportKey: KeyPair = ecKey()
        private val phoneTransportKey: KeyPair = ecKey()
        private val decisionKey: KeyPair = ecKey()
        private val biometricKey: KeyPair = ecKey()
        private val aesKey: SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

        private fun ecKey(): KeyPair = KeyPairGenerator.getInstance("EC")
            .apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()

        private fun id(n: Int) = ByteArray(16) { n.toByte() }
        private fun number(n: ULong) = CborValue.Unsigned(n)
        private fun bytes(n: Int) = CborValue.Bytes(id(n))
        private fun fields(vararg values: Pair<ULong, CborValue>) = DeterministicCbor.encode(CborValue.Fields(mapOf(*values)), bound)
        private fun sign(key: KeyPair, data: ByteArray): ByteArray = Signature.getInstance("SHA256withECDSAinP1363Format").run {
            initSign(key.private); update(data); sign()
        }

        private fun localKey(role: EnrollmentKeyRole, pair: KeyPair) = EnrollmentKeyReference(
            role,
            id(role.ordinal + 10),
            "remozio.${role.aliasPart}.v1.${"%032x".format(role.ordinal + 10)}",
            if (role == EnrollmentKeyRole.TRANSPORT) pair.public.encoded else pair.public.encoded.takeLast(65).toByteArray(),
        )

        private fun enrollment(phone: Int = 3) = StoredPhoneEnrollment(
            PhoneEnrollment(
                id(1), id(20), id(21), id(phone), id(4), "Synthetic audit host",
                rootKey.public.encoded.takeLast(65).toByteArray(),
                macTransportKey.public.encoded,
                localKey(EnrollmentKeyRole.TRANSPORT, phoneTransportKey),
                localKey(EnrollmentKeyRole.DECISION, decisionKey),
                localKey(EnrollmentKeyRole.BIOMETRIC, biometricKey),
                ByteArray(32) { 5 }, null,
            ),
            EnrollmentPhase.ACTIVE,
        )
    }
}
