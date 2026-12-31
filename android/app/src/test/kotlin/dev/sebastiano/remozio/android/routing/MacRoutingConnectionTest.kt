package dev.sebastiano.remozio.android.routing

import dev.remozio.phone.enrollment.*
import dev.remozio.phone.transport.PhoneRoutingChallenge
import dev.remozio.phone.transport.PhoneRoutingResult
import dev.remozio.phone.transport.verifiedSyntheticRouting
import dev.remozio.protocol.*
import dev.sebastiano.remozio.android.decisions.AndroidDecisionIdentity
import dev.sebastiano.remozio.android.decisions.DecisionIdentityUnavailable
import dev.sebastiano.remozio.android.decisions.DecisionKeySecurity
import dev.sebastiano.remozio.android.decisions.decisionPublicPoint
import java.io.IOException
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlin.test.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class MacRoutingConnectionTest {
    @Test
    fun refreshNeedsNoDecisionKeyAndStaleOrFailedSamplesRemainLastKnown() = runTest {
        val fixture = Fixture(testScheduler)
        val signed = fixture.status()
        val wire = fixture.statusWire { signed }
        fixture.statusWire { throw IOException("Synthetic status failure") }
        fixture.owner.use { owner ->
            assertTrue(owner.refresh())
            assertSame(signed, owner.snapshot().observation)
            assertEquals(MacRoutingAvailability.ONLINE, owner.snapshot().availability)
            assertTrue(owner.canSetAway())
            assertEquals(1, wire.joins)
            assertEquals(0, fixture.signerLoads)
            fixture.elapsedNanos += FRESH_MILLIS * 1_000_000
            assertOfflineLastKnown(owner, signed)
            assertFalse(owner.refresh())
            assertOfflineLastKnown(owner, signed)
            assertEquals(0, fixture.signerLoads)
        }
    }

    private fun assertOfflineLastKnown(
        owner: MacRoutingConnection,
        signed: PhoneRoutingResult.Verified,
    ) {
        assertEquals(MacRoutingAvailability.OFFLINE, owner.snapshot().availability)
        assertSame(signed, owner.snapshot().observation)
        assertFalse(owner.canSetAway())
    }

    @Test
    fun explicitAwayUsesOneChallengeOneDecisionSignatureAndOneApply() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.owner.use { owner ->
            val prepared = fixture.prepareOwner(revision = 0u)
            lateinit var acknowledgment: PhoneRoutingResult.Verified
            fixture.applyWire { challenge, signature ->
                fixture.verifyApply(prepared, challenge, signature)
                fixture
                    .acknowledge(
                        prepared,
                        challenge,
                        signature,
                        RoutingStatusMode.PRESENT,
                        revision = 5u,
                    )
                    .also {
                        acknowledgment = it
                    }
            }
            assertTrue(owner.setAway())
            assertEquals(MacRoutingAction.ACKNOWLEDGED, owner.snapshot().action)
            assertSame(acknowledgment, owner.snapshot().observation)
            assertEquals(RoutingStatusMode.PRESENT, acknowledgment.response.state.mode)
            assertEquals(5uL, acknowledgment.response.state.revision)
            assertEquals(listOf(0uL), fixture.revisionsChallenged)
            fixture.assertOneSubmission(expectedWires = 3)
            assertEquals(listOf(1, 1, 1), fixture.opened.map { it.joins })
        }
    }

    @Test
    fun conflictPublishesCurrentStateAndNeverSignsOrReissuesAChallenge() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.statusWire { fixture.status(revision = 1u) }
        val conflict = fixture.conflict(expected = 1u, actual = 2u)
        fixture.challengeWire { conflict }
        fixture.owner.use { owner ->
            assertTrue(owner.refresh())
            assertTrue(owner.setAway())
            assertSame(conflict, owner.snapshot().observation)
            assertEquals(RoutingStatusMode.AWAY, conflict.response.state.mode)
            assertEquals(2uL, conflict.response.state.revision)
            assertEquals(MacRoutingAction.CONFLICT, owner.snapshot().action)
            assertEquals(listOf(1uL), fixture.revisionsChallenged)
            assertEquals(2, fixture.opened.size)
            assertEquals(0, fixture.signerLoads)
            assertEquals(0, fixture.applications)
        }
    }

    @Test
    fun unavailableAndAlreadyAwayStatesCannotQueueAnAwayChoice() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.statusWire { fixture.status(mode = RoutingStatusMode.AWAY) }
        fixture.owner.use { owner ->
            assertEquals(MacRoutingAvailability.UNKNOWN, owner.snapshot().availability)
            assertFalse(owner.canSetAway())
            assertFalse(owner.setAway())
            assertTrue(fixture.opened.isEmpty())
            assertTrue(owner.refresh())
            assertEquals(MacRoutingAvailability.ONLINE, owner.snapshot().availability)
            assertFalse(owner.canSetAway())
            assertFalse(owner.setAway())
            assertEquals(1, fixture.opened.size)
            assertEquals(0, fixture.signerLoads)
            assertTrue(fixture.revisionsChallenged.isEmpty())
        }
    }

    @Test
    fun signerChecksEnrollmentKeyRoleClosureAndPostSignExpiry() = runTest {
        val fixture = Fixture(testScheduler)
        val prepared = fixture.prepare(1u)
        val challenge = assertNotNull(prepared.verified.challenge)
        fixture.identity().use { signer ->
            fixture.verifyApply(prepared, challenge, signer.signRoutingAway(challenge))
        }
        fixture.identity(key = fixture.biometricKey.private).use { signer ->
            assertFailsWith<DecisionIdentityUnavailable> { signer.signRoutingAway(challenge) }
        }
        fixture.identity(enrollment = fixture.enrollment(phone = 18)).use { signer ->
            assertFailsWith<DecisionIdentityUnavailable> { signer.signRoutingAway(challenge) }
        }
        val closed = fixture.identity()
        closed.close()
        assertFailsWith<DecisionIdentityUnavailable> { closed.signRoutingAway(challenge) }

        var producedSignature = false
        assertFailsWith<IllegalArgumentException> {
            fixture.signChallenge(challenge) { signature ->
                fixture.verifyApply(prepared, challenge, signature)
                producedSignature = true
                fixture.elapsedNanos += CHALLENGE_LIFETIME * 1_000_000
            }
        }
        assertTrue(producedSignature)
    }

    @Test
    fun enrollmentChangeAfterSigningCannotOpenTheApplyWire() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.owner.use { owner ->
            fixture.prepareOwner()
            fixture.afterSigning = { fixture.current = false }
            assertFalse(owner.setAway())
            assertEquals(2, fixture.opened.size)
            assertEquals(1, fixture.signerLoads)
            assertEquals(1, fixture.signatures)
            assertEquals(1, fixture.signerCloses)
            assertEquals(0, fixture.applications)
            assertEquals(MacRoutingAction.FAILED, owner.snapshot().action)
        }
    }

    @Test
    fun lostApplyAcknowledgmentNeverReplaysAndStatusCanReconcileCurrentState() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.owner.use { owner ->
            val prepared = fixture.prepareOwner()
            fixture.applyWire { challenge, signature ->
                fixture.verifyApply(prepared, challenge, signature)
                throw IOException("Synthetic lost acknowledgment")
            }
            val current = fixture.status(mode = RoutingStatusMode.AWAY, revision = 2u)
            fixture.statusWire { current }
            assertFalse(owner.setAway())
            assertEquals(MacRoutingAction.UNCERTAIN, owner.snapshot().action)
            assertEquals(MacRoutingAvailability.OFFLINE, owner.snapshot().availability)
            fixture.assertOneSubmission(expectedWires = 3)
            assertTrue(owner.refresh())
            assertSame(current, owner.snapshot().observation)
            assertEquals(MacRoutingAvailability.ONLINE, owner.snapshot().availability)
            assertFalse(owner.canSetAway())
            fixture.assertOneSubmission(expectedWires = 4)
        }
    }

    @Test
    fun cleanupFailureCannotEraseAVerifiedAcknowledgmentOrItsCurrentState() = runTest {
        val fixture = Fixture(testScheduler)
        val owner = fixture.owner
        try {
            val prepared = fixture.prepareOwner()
            lateinit var acknowledgment: PhoneRoutingResult.Verified
            val apply =
                fixture.applyWire(failJoin = true) { challenge, signature ->
                    fixture.verifyApply(prepared, challenge, signature)
                    fixture.acknowledge(prepared, challenge, signature).also { acknowledgment = it }
                }
            assertFalse(owner.setAway())
            assertSame(acknowledgment, owner.snapshot().observation)
            assertEquals(RoutingStatusMode.AWAY, acknowledgment.response.state.mode)
            assertEquals(2uL, acknowledgment.response.state.revision)
            assertEquals(MacRoutingAction.ACKNOWLEDGED, owner.snapshot().action)
            assertEquals(MacRoutingAvailability.OFFLINE, owner.snapshot().availability)
            fixture.assertOneSubmission(expectedWires = 3)
            assertEquals(1, apply.joins)
            assertFailsWith<IllegalStateException> { owner.refresh() }
            assertFailsWith<IllegalStateException> { owner.close() }
            assertEquals(1, apply.closes)
        } finally {
            if (owner.snapshot().availability != MacRoutingAvailability.CLOSED)
                runCatching { owner.close() }
        }
    }

    @Test
    fun retirementClosesTheOwnedWireAndWithholdsLatePublication() = runTest {
        val fixture = Fixture(testScheduler)
        val entered = CompletableDeferred<Unit>()
        val late = fixture.status()
        val release = CompletableDeferred<PhoneRoutingResult>()
        val wire = fixture.statusWire {
            entered.complete(Unit)
            withContext(NonCancellable) { release.await() }
        }
        val owner = fixture.owner
        val refreshing = async { owner.refresh() }
        try {
            entered.await()
            owner.close()
            release.complete(late)
            assertFailsWith<CancellationException> { refreshing.await() }
            assertEquals(1, wire.closes)
            assertEquals(1, wire.joins)
            assertEquals(MacRoutingAvailability.CLOSED, owner.snapshot().availability)
            assertNull(owner.snapshot().observation)
            assertFailsWith<IllegalStateException> { owner.refresh() }
            assertEquals(1, fixture.opened.size)
        } finally {
            release.complete(late)
            owner.close()
            refreshing.cancelAndJoin()
        }
    }

    @Test
    fun cancellingApplyKeepsUncertaintyAndAConcurrentPollCannotQueueOrReplay() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.owner.use { owner ->
            val prepared = fixture.prepareOwner()
            val entered = CompletableDeferred<Unit>()
            fixture.applyWire { challenge, signature ->
                fixture.verifyApply(prepared, challenge, signature)
                entered.complete(Unit)
                awaitCancellation()
            }
            val applying = async { owner.setAway() }
            entered.await()
            assertFalse(owner.refresh())
            assertFalse(owner.setAway())
            assertEquals(MacRoutingAction.SETTING_AWAY, owner.snapshot().action)
            applying.cancelAndJoin()
            assertEquals(MacRoutingAction.UNCERTAIN, owner.snapshot().action)
            fixture.assertOneSubmission(expectedWires = 3)
        }
    }

    @Test
    fun timeoutKeepsTheOwnerAvailableForStatusButNeverRetriesAnApply() = runTest {
        val fixture = Fixture(testScheduler)
        val statusStarted = CompletableDeferred<Unit>()
        fixture.statusWire {
            statusStarted.complete(Unit)
            awaitCancellation()
        }
        fixture.owner.use { owner ->
            val stalledStatus = async { owner.refresh() }
            statusStarted.await()
            advanceTimeBy(TIMEOUT_MILLIS - 1)
            assertTrue(stalledStatus.isActive)
            advanceTimeBy(1)
            runCurrent()
            assertFalse(stalledStatus.await())
            assertEquals(MacRoutingAvailability.OFFLINE, owner.snapshot().availability)

            val prepared = fixture.prepareOwner()
            val applyStarted = CompletableDeferred<Unit>()
            fixture.applyWire { challenge, signature ->
                fixture.verifyApply(prepared, challenge, signature)
                applyStarted.complete(Unit)
                awaitCancellation()
            }
            val applying = async { owner.setAway() }
            applyStarted.await()
            advanceTimeBy(TIMEOUT_MILLIS - 1)
            assertTrue(applying.isActive)
            advanceTimeBy(1)
            runCurrent()
            assertFalse(applying.await())
            assertEquals(MacRoutingAction.UNCERTAIN, owner.snapshot().action)
            assertEquals(MacRoutingAvailability.OFFLINE, owner.snapshot().availability)
            fixture.assertOneSubmission(expectedWires = 4)

            val reconciled = fixture.status(mode = RoutingStatusMode.AWAY, revision = 2u)
            fixture.statusWire { reconciled }
            assertTrue(owner.refresh())
            assertSame(reconciled, owner.snapshot().observation)
            assertFalse(owner.canSetAway())
            fixture.assertOneSubmission(expectedWires = 5)
            assertEquals(2 * TIMEOUT_MILLIS, testScheduler.currentTime)
        }
    }

    @Test
    fun incompatibleRootCannotEstablishPresenceOrLoadDecisionCustody() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.statusWire { PhoneRoutingResult.Failure(PhoneRoutingFailure.INCOMPATIBLE) }
        fixture.owner.use { owner ->
            assertTrue(owner.refresh())
            assertEquals(MacRoutingAvailability.INCOMPATIBLE, owner.snapshot().availability)
            assertNull(owner.snapshot().observation)
            assertFalse(owner.canSetAway())
            assertFalse(owner.setAway())
            assertEquals(1, fixture.opened.size)
            assertEquals(0, fixture.signerLoads)
        }
    }

    @Test
    fun cancellingTheScreenWaiterDoesNotCancelTheApplicationOwnedAwayOperation() = runTest {
        val fixture = Fixture(testScheduler)
        fixture.owner.use { owner ->
            val prepared = fixture.prepareOwner()
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            fixture.applyWire { challenge, signature ->
                fixture.verifyApply(prepared, challenge, signature)
                entered.complete(Unit)
                release.await()
                fixture.acknowledge(prepared, challenge, signature)
            }
            val application =
                CoroutineScope(
                    SupervisorJob(coroutineContext.job) + StandardTestDispatcher(testScheduler),
                )
            try {
                val operation = applicationRoutingAway(application, owner)
                val screen = launch(start = CoroutineStart.UNDISPATCHED) { operation.await() }
                entered.await()
                screen.cancelAndJoin()
                assertTrue(application.isActive)
                assertTrue(operation.isActive)
                assertEquals(MacRoutingAction.SETTING_AWAY, owner.snapshot().action)
                release.complete(Unit)
                assertTrue(operation.await())
                assertEquals(MacRoutingAction.ACKNOWLEDGED, owner.snapshot().action)
                assertEquals(
                    RoutingStatusMode.AWAY,
                    assertNotNull(owner.snapshot().observation).response.state.mode,
                )
                assertEquals(listOf(1uL), fixture.revisionsChallenged)
                fixture.assertOneSubmission(expectedWires = 3)
            } finally {
                application.coroutineContext.job.cancelAndJoin()
            }
        }
    }

    private data class Prepared(
        val control: ByteArray,
        val expectedRevision: ULong,
        val verified: PhoneRoutingResult.Verified,
    )

    private class Fixture(scheduler: TestCoroutineScheduler) {
        private val root = key()
        private val macTransport = key()
        private val phoneTransport = key()
        private val decisionKey = key()
        val biometricKey = key()
        private val scope = ChannelScope(id(1), id(2), id(3), id(4))
        private val record = StoredPhoneEnrollment(enrollment(), EnrollmentPhase.ACTIVE)

        var elapsedNanos = 1_000_000L
        var current = true
        var afterSigning: () -> Unit = {}
        var signerLoads = 0
            private set

        var signatures = 0
            private set

        var signerCloses = 0
            private set

        var applications = 0
            private set

        val revisionsChallenged = ArrayList<ULong>()
        val opened = ArrayList<Wire>()
        private val waitingWires = ArrayDeque<Wire>()

        val owner =
            MacRoutingConnection(
                record,
                open = { _, active ->
                    assertSame(record, active)
                    waitingWires.removeFirst().also(opened::add)
                },
                loadSigner = { active ->
                    assertSame(record, active)
                    signerLoads++
                    val keyCustody = identity()
                    object : RoutingDecisionSigner {
                        override fun sign(challenge: PhoneRoutingChallenge): ByteArray =
                            keyCustody.signRoutingAway(challenge).also {
                                signatures++
                                afterSigning()
                            }

                        override fun close() {
                            signerCloses++
                            keyCustody.close()
                        }
                    }
                },
                current = { current },
                freshnessMillis = { FRESH_MILLIS },
                timeoutMillis = { TIMEOUT_MILLIS },
                dispatcher = StandardTestDispatcher(scheduler),
            )

        fun enrollment(phone: Int = 3): PhoneEnrollment {
            fun reference(role: EnrollmentKeyRole, value: Int, bytes: ByteArray) =
                EnrollmentKeyReference(
                    role,
                    id(value),
                    "remozio.${role.aliasPart}.v1.${"%032x".format(value)}",
                    bytes,
                )
            return PhoneEnrollment(
                id(5),
                id(1),
                id(2),
                id(phone),
                id(4),
                "Synthetic host",
                point(root),
                macTransport.public.encoded,
                reference(EnrollmentKeyRole.TRANSPORT, 10, phoneTransport.public.encoded),
                reference(EnrollmentKeyRole.DECISION, 11, point(decisionKey)),
                reference(EnrollmentKeyRole.BIOMETRIC, 12, point(biometricKey)),
                id(13, 32),
                null,
            )
        }

        fun identity(
            key: PrivateKey = decisionKey.private,
            enrollment: PhoneEnrollment = record.enrollment,
        ) = AndroidDecisionIdentity(enrollment, key, DecisionKeySecurity.TRUSTED_ENVIRONMENT)

        fun signChallenge(
            challenge: PhoneRoutingChallenge,
            onSigned: (ByteArray) -> Unit,
        ): ByteArray =
            challenge.sign(record.enrollment) { input ->
                Signature.getInstance("SHA256withECDSAinP1363Format")
                    .run {
                        initSign(decisionKey.private)
                        update(input)
                        sign()
                    }
                    .also(onSigned)
            }

        private fun elapsed(): Long = elapsedNanos

        private fun response(
            outcome: RoutingStatusOutcome,
            mode: RoutingStatusMode,
            revision: ULong,
            control: ByteArray? = null,
            digest: ByteArray? = null,
            applied: ULong? = null,
        ): RoutingStatusResponse {
            val away = mode == RoutingStatusMode.AWAY
            val state =
                RoutingStatusState(
                    mode,
                    revision,
                    if (away) RoutingStatusDestination.PHONES
                    else RoutingStatusDestination.LOCAL_MAC,
                    if (away) RoutingStatusReason.MANUAL_AWAY
                    else RoutingStatusReason.MANUAL_PRESENT,
                    false,
                )
            return RoutingStatusResponse(
                scope,
                id(20, 32),
                outcome,
                id(21),
                100u,
                state,
                control,
                digest,
                applied,
            )
        }

        suspend fun status(
            mode: RoutingStatusMode = RoutingStatusMode.PRESENT,
            revision: ULong = 1u,
        ) =
            verifiedSyntheticRouting(
                record,
                root.private,
                response(RoutingStatusOutcome.STATUS, mode, revision),
                ::elapsed,
            )

        suspend fun prepare(expected: ULong): Prepared {
            val canonical =
                RoutingAwayControl(
                        id(1),
                        id(2),
                        id(3),
                        id(4),
                        id(22),
                        id(23, 32),
                        record.enrollment.decisionKey.keyID.copyBytes(),
                        expected,
                        100u,
                        100uL + CHALLENGE_LIFETIME.toULong(),
                    )
                    .encode(CONTROL_LIMITS)
            val response =
                response(
                    RoutingStatusOutcome.CHALLENGE,
                    RoutingStatusMode.PRESENT,
                    expected,
                    control = canonical,
                )
            val verified =
                verifiedSyntheticRouting(
                    record,
                    root.private,
                    response,
                    ::elapsed,
                    query = PhoneRoutingFrame.Challenge(response.queryNonce.copyBytes(), expected),
                )
            return Prepared(canonical, expected, verified)
        }

        suspend fun conflict(expected: ULong, actual: ULong): PhoneRoutingResult.Verified {
            val response = response(RoutingStatusOutcome.CONFLICT, RoutingStatusMode.AWAY, actual)
            return verifiedSyntheticRouting(
                record,
                root.private,
                response,
                ::elapsed,
                query = PhoneRoutingFrame.Challenge(response.queryNonce.copyBytes(), expected),
            )
        }

        suspend fun acknowledge(
            prepared: Prepared,
            challenge: PhoneRoutingChallenge,
            signature: ByteArray,
            mode: RoutingStatusMode = RoutingStatusMode.AWAY,
            revision: ULong = prepared.expectedRevision + 1u,
        ): PhoneRoutingResult.Verified {
            val digest = MessageDigest.getInstance("SHA-256").digest(prepared.control)
            val response =
                response(
                    RoutingStatusOutcome.APPLIED,
                    mode,
                    revision,
                    digest = digest,
                    applied = prepared.expectedRevision + 1u,
                )
            return verifiedSyntheticRouting(
                record,
                root.private,
                response,
                ::elapsed,
                query =
                    PhoneRoutingFrame.Apply(
                        response.queryNonce.copyBytes(),
                        prepared.control,
                        signature,
                    ),
                challenge = challenge,
            )
        }

        fun verifyApply(
            prepared: Prepared,
            challenge: PhoneRoutingChallenge,
            signature: ByteArray,
        ) {
            assertSame(prepared.verified.challenge, challenge)
            assertEquals(64, signature.size)
            assertContentEquals(
                RoutingAwaySigningInput.make(1u, prepared.control, CONTROL_LIMITS, SIGNING_LIMITS),
                challenge.signingInput(),
            )
            assertTrue(
                RoutingAwaySignature.verify(
                    signature,
                    record.enrollment.decisionKey.publicKey.copyBytes(),
                    1u,
                    prepared.control,
                    CONTROL_LIMITS,
                    SIGNING_LIMITS,
                ),
            )
        }

        suspend fun prepareOwner(revision: ULong = 1u): Prepared {
            statusWire { status(revision = revision) }
            val prepared = prepare(revision)
            challengeWire { expected ->
                assertEquals(prepared.expectedRevision, expected)
                prepared.verified
            }
            assertTrue(owner.refresh())
            return prepared
        }

        fun statusWire(result: suspend () -> PhoneRoutingResult) =
            Wire(onStatus = result).also(waitingWires::addLast)

        fun challengeWire(result: suspend (ULong) -> PhoneRoutingResult): Wire =
            Wire(
                    onChallenge = { expected ->
                        revisionsChallenged += expected
                        result(expected)
                    },
                )
                .also(waitingWires::addLast)

        fun applyWire(
            failJoin: Boolean = false,
            result: suspend (PhoneRoutingChallenge, ByteArray) -> PhoneRoutingResult,
        ): Wire =
            Wire(
                    onApply = { challenge, signature ->
                        applications++
                        result(challenge, signature)
                    },
                    failJoin = failJoin,
                )
                .also(waitingWires::addLast)

        fun assertOneSubmission(expectedWires: Int) {
            assertEquals(expectedWires, opened.size)
            assertEquals(1, applications)
            assertEquals(1, signerLoads)
            assertEquals(1, signatures)
            assertEquals(1, signerCloses)
            assertEquals(1, revisionsChallenged.size)
        }
    }

    private class Wire(
        private val onStatus: suspend () -> PhoneRoutingResult = { error("Unexpected status") },
        private val onChallenge: suspend (ULong) -> PhoneRoutingResult = {
            error("Unexpected challenge")
        },
        private val onApply: suspend (PhoneRoutingChallenge, ByteArray) -> PhoneRoutingResult =
            { _, _ ->
                error("Unexpected apply")
            },
        private val failJoin: Boolean = false,
    ) : RoutingWire {
        var joins = 0
            private set

        var closes = 0
            private set

        override suspend fun status(): PhoneRoutingResult = onStatus()

        override suspend fun challenge(expectedRevision: ULong): PhoneRoutingResult =
            onChallenge(expectedRevision)

        override suspend fun apply(
            challenge: PhoneRoutingChallenge,
            signature: ByteArray,
        ): PhoneRoutingResult = onApply(challenge, signature)

        override suspend fun closeAndJoin() {
            joins++
            if (failJoin) throw IOException("Synthetic wire cleanup failure")
        }

        override fun close() {
            closes++
        }
    }

    private companion object {
        const val FRESH_MILLIS = 1_000L
        const val TIMEOUT_MILLIS = 5_000L
        const val CHALLENGE_LIFETIME = 30_000L
        val CONTROL_LIMITS = CborLimits(1024, 2, 32)
        val SIGNING_LIMITS = CborLimits(3200, 2, 16)

        fun id(n: Int, length: Int = 16) = ByteArray(length) { n.toByte() }

        fun key(): KeyPair =
            KeyPairGenerator.getInstance("EC")
                .apply {
                    initialize(ECGenParameterSpec("secp256r1"))
                }
                .generateKeyPair()

        fun point(key: KeyPair): ByteArray = decisionPublicPoint(key.public as ECPublicKey)
    }
}
