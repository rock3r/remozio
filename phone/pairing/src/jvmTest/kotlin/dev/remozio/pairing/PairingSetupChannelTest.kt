package dev.remozio.pairing

import dev.remozio.protocol.CborValue
import dev.remozio.protocol.ChannelOffer
import dev.remozio.protocol.ChannelRole
import dev.remozio.protocol.ChannelScope
import dev.remozio.protocol.P256SignatureEncoding
import dev.remozio.protocol.PairingInvitation
import dev.remozio.protocol.PairingInvitationV2
import dev.remozio.protocol.PairingKey
import dev.remozio.protocol.PairingPhoneProposal
import dev.remozio.protocol.PairingProofPurpose
import dev.remozio.protocol.PairingSetupFrame
import dev.remozio.protocol.PairingSetupPreludeV2
import dev.remozio.protocol.PairingTranscript
import dev.remozio.protocol.validateMacClaims
import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import kotlinx.io.IOException
import org.junit.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class PairingSetupChannelTest {
    private class ScriptedStream(
        initial: List<ByteArray> = emptyList(),
        private val failSendAtCall: Int? = null,
    ) : PairingByteStream {
        private val incoming = Channel<ByteArray?>(Channel.UNLIMITED).also { ch -> initial.forEach { ch.trySend(it) } }
        private val out = ByteArrayOutputStream()
        var sendCalls = 0
        var closes = 0
        val sentBytes: ByteArray get() = out.toByteArray()

        fun push(bytes: ByteArray) {
            incoming.trySend(bytes)
        }

        override suspend fun awaitOpen() = Unit

        override suspend fun send(bytes: ByteArray) {
            sendCalls++
            if (failSendAtCall != null && sendCalls == failSendAtCall) {
                throw IOException("Simulated send failure")
            }
            out.write(bytes)
        }

        override suspend fun receive(): ByteArray? = incoming.receive()

        override fun close() {
            closes++
            incoming.trySend(null)
        }

        override suspend fun awaitClosed() = Unit
    }

    private class ScriptedV2Stream(
        initial: List<ByteArray> = emptyList(),
        override val requiresDecisionProof: Boolean = false,
        private val exporterBytes: ByteArray = ByteArray(32) { 17 },
    ) : PairingV2ByteStream {
        private val incoming = Channel<ByteArray?>(Channel.UNLIMITED).also { ch -> initial.forEach { ch.trySend(it) } }
        private val out = ByteArrayOutputStream()
        var closes = 0
        val sentBytes: ByteArray get() = out.toByteArray()

        override fun pairingExporter(): ByteArray = exporterBytes.copyOf()

        override suspend fun awaitOpen() = Unit

        override suspend fun send(bytes: ByteArray) {
            out.write(bytes)
        }

        override suspend fun receive(): ByteArray? = incoming.receive()

        override fun close() {
            closes++
            incoming.trySend(null)
        }

        override suspend fun awaitClosed() = Unit
    }

    private fun wire(bytes: ByteArray): ByteArray = byteArrayOf(
        (bytes.size ushr 24).toByte(),
        (bytes.size ushr 16).toByte(),
        (bytes.size ushr 8).toByte(),
        bytes.size.toByte(),
    ) + bytes

    private fun fragment(bytes: ByteArray, size: Int): List<ByteArray> =
        bytes.toList().chunked(size).map { it.toByteArray() }

    private fun countFramedMessages(bytes: ByteArray): Int {
        var offset = 0
        var count = 0
        while (offset + 4 <= bytes.size) {
            val len = ((bytes[offset].toInt() and 0xff) shl 24) or
                ((bytes[offset + 1].toInt() and 0xff) shl 16) or
                ((bytes[offset + 2].toInt() and 0xff) shl 8) or
                (bytes[offset + 3].toInt() and 0xff)
            offset += 4 + len
            count++
        }
        return count
    }

    private fun firstFramedBody(bytes: ByteArray): ByteArray {
        val len = ((bytes[0].toInt() and 0xff) shl 24) or
            ((bytes[1].toInt() and 0xff) shl 16) or
            ((bytes[2].toInt() and 0xff) shl 8) or
            (bytes[3].toInt() and 0xff)
        return bytes.copyOfRange(4, 4 + len)
    }

    private fun signTranscript(key: KeyPair, target: PairingTranscript, purpose: PairingProofPurpose): ByteArray =
        P256SignatureEncoding.fromDer(Signature.getInstance("SHA256withECDSA").run {
            initSign(key.private)
            update(target.signingInput(purpose))
            sign()
        })

    @Test fun fragmentedAndCoalescedFramesProduceOneVerifiedReceipt() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        for (chunkSize in listOf(1, 32_768)) {
            val helloBytes = wire(PairingSetupFrame.Hello.encode())
            val transcriptBytes = wire(PairingSetupFrame.Transcript(transcript).encode())
            val receiptSig = signTranscript(authorityKey, transcript, PairingProofPurpose.MAC_COMMIT)
            val receiptBytes = wire(PairingSetupFrame.Receipt(transcript.setupID.copyBytes(), transcript.digest(), receiptSig).encode())
            val all = fragment(helloBytes + transcriptBytes + receiptBytes, chunkSize)
            val stream = ScriptedStream(all)
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                assertContentEquals(transcript.encode(), channel.transcript.encode())
                val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
                val receipt = channel.submitProof(transcript.digest(), bioSig)
                assertTrue(transcript.verify(receipt, point(authorityKey), PairingProofPurpose.MAC_COMMIT))
                val proofSubmissionsAfterFirst = countFramedMessages(stream.sentBytes) - 1
                assertEquals(1, proofSubmissionsAfterFirst)
                assertFails { channel.submitProof(transcript.digest(), bioSig) }
                assertEquals(1, countFramedMessages(stream.sentBytes) - 1)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
            assertEquals(1, stream.closes)
        }
    }

    @Test fun lostOrInvalidReceiptClosesWithoutRepeatingSubmission() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        // (a) Lost reply (IOException on proof send).
        run {
            val stream = ScriptedStream(
                listOf(wire(PairingSetupFrame.Hello.encode()), wire(PairingSetupFrame.Transcript(transcript).encode())),
                failSendAtCall = 3, // 1=proposal len, 2=proposal body, 3=proof len
            )
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
                assertFailsWith<IOException> { channel.submitProof(transcript.digest(), bioSig) }
                assertFails { channel.submitProof(transcript.digest(), bioSig) }
                assertEquals(1, stream.sendCalls - 2)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
        // (b) Wrong-purpose receipt signature.
        run {
            val wrongPurposeSig = signTranscript(authorityKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
            val stream = ScriptedStream(
                listOf(
                    wire(PairingSetupFrame.Hello.encode()),
                    wire(PairingSetupFrame.Transcript(transcript).encode()),
                    wire(PairingSetupFrame.Receipt(transcript.setupID.copyBytes(), transcript.digest(), wrongPurposeSig).encode()),
                )
            )
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
                assertFails { channel.submitProof(transcript.digest(), bioSig) }
                assertFails { channel.submitProof(transcript.digest(), bioSig) }
                assertEquals(1, countFramedMessages(stream.sentBytes) - 1)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
    }

    @Test fun failedBeforeProofCallbackSendsZeroProofBytes() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val stream = ScriptedStream(
            listOf(wire(PairingSetupFrame.Hello.encode()), wire(PairingSetupFrame.Transcript(transcript).encode()))
        )
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            val before = stream.sentBytes.size
            val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
            var invocations = 0
            assertFailsWith<IOException> {
                channel.submitProof(transcript.digest(), bioSig) {
                    invocations++
                    throw IOException("Checkpoint failed")
                }
            }
            assertEquals(1, invocations)
            assertEquals(before, stream.sentBytes.size)
            assertFails { channel.submitProof(transcript.digest(), bioSig) }
            assertEquals(before, stream.sentBytes.size)
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun invalidConfirmationDigestOrProofSignatureSendsNothing() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        // Wrong digest.
        run {
            val stream = ScriptedStream(listOf(wire(PairingSetupFrame.Hello.encode()), wire(PairingSetupFrame.Transcript(transcript).encode())))
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                val before = stream.sentBytes.size
                val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
                assertFailsWith<IllegalArgumentException> { channel.submitProof(ByteArray(32) { 0x42 }, bioSig) }
                assertEquals(before, stream.sentBytes.size)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
        // Zeroed 64-byte proof signature.
        run {
            val stream = ScriptedStream(listOf(wire(PairingSetupFrame.Hello.encode()), wire(PairingSetupFrame.Transcript(transcript).encode())))
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                val before = stream.sentBytes.size
                assertFailsWith<IllegalArgumentException> { channel.submitProof(transcript.digest(), ByteArray(64)) }
                assertEquals(before, stream.sentBytes.size)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
    }

    @Test fun expiryAndParentCancellationCloseASuspendedExchange() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        // (a) Expiry via virtual time.
        run {
            val stream = ScriptedStream(listOf(wire(PairingSetupFrame.Hello.encode())))
            val parent = SupervisorJob()
            val job = async {
                runCatching {
                    PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, timeoutMillis = 500, dispatcher = dispatcher)
                }
            }
            runCurrent()
            assertFalse(job.isCompleted)
            advanceTimeBy(500)
            runCurrent()
            assertTrue(job.await().isFailure)
            assertEquals(1, stream.closes)
            parent.cancelAndJoin()
        }
        // (b) Parent cancellation.
        run {
            val stream = ScriptedStream(listOf(wire(PairingSetupFrame.Hello.encode())))
            val parent = SupervisorJob()
            val job = async {
                runCatching {
                    PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, timeoutMillis = 30_000, dispatcher = dispatcher)
                }
            }
            runCurrent()
            assertFalse(job.isCompleted)
            parent.cancelAndJoin()
            assertTrue(job.await().isFailure)
            assertEquals(1, stream.closes)
        }
    }

    @Test fun authenticatedRouteSendsNoProposalAndHumanTranscriptWaitUsesLongerDeadline() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val stream = ScriptedStream(listOf(wire(PairingSetupFrame.Hello.encode())))
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, timeoutMillis = 5_000, dispatcher = dispatcher)
        try {
            assertEquals(0, stream.sentBytes.size)
            assertFailsWith<IllegalStateException> { channel.transcript }
            val waitJob = async { channel.awaitTranscript() }
            advanceTimeBy(600)
            runCurrent()
            assertFalse(waitJob.isCompleted)
            stream.push(wire(PairingSetupFrame.Transcript(transcript).encode()))
            runCurrent()
            val result = waitJob.await()
            assertContentEquals(transcript.encode(), result.encode())
            assertEquals(1, countFramedMessages(stream.sentBytes))
            assertFails { channel.awaitTranscript() }
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun unknownHelloVersionAndOversizedHeaderRejectBeforeProposal() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        // Hello frame with version 2 (CBOR map {0: 0, 1: 2} or copy of hello with version byte modified).
        val v1Hello = PairingSetupFrame.Hello.encode()
        val v2Hello = v1Hello.copyOf().also { it[it.lastIndex] = 2 }
        run {
            val stream = ScriptedStream(listOf(wire(v2Hello)))
            val parent = SupervisorJob()
            assertFails {
                PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            }
            assertEquals(0, stream.sentBytes.size)
            parent.cancelAndJoin()
        }
        // Oversized 4-byte length header: 132_257.
        run {
            val size = 132_257
            val header = byteArrayOf((size ushr 24).toByte(), (size ushr 16).toByte(), (size ushr 8).toByte(), size.toByte())
            val stream = ScriptedStream(listOf(header))
            val parent = SupervisorJob()
            assertFails {
                PairingSetupChannel.connect(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            }
            assertEquals(0, stream.sentBytes.size)
            parent.cancelAndJoin()
        }
    }

    @Test fun v2SendsOneProofAndChecksTranscript() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val exporter = ByteArray(32) { 17 }
        val stream = ScriptedV2Stream(
            initial = listOf(
                wire(PairingSetupPreludeV2.Challenge(challenge).encode()),
                wire(PairingSetupFrame.Transcript(transcript).encode()),
            ),
            exporterBytes = exporter,
        )
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            assertEquals(0, stream.sentBytes.size)
            var checkpointCalled = false
            val received = channel.awaitTranscriptV2(credentials) {
                assertEquals(0, stream.sentBytes.size)
                checkpointCalled = true
            }
            assertTrue(checkpointCalled)
            assertContentEquals(transcript.encode(), received.encode())
            val decoded = assertIs<PairingSetupPreludeV2.Proposal>(
                PairingSetupPreludeV2.decode(firstFramedBody(stream.sentBytes))
            )
            assertContentEquals(proposal.encode(), decoded.value.encode())
            assertEquals(CborValue.Bytes(credentials.proof(proposal, challenge, exporter)), decoded.tag)
            val sentAfterFirst = stream.sentBytes.size
            assertFails { channel.awaitTranscriptV2(credentials) }
            assertEquals(sentAfterFirst, stream.sentBytes.size)
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun decisionProofProfileSendsBothVerifiedSignaturesAfterCheckpoint() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val receiptSig = signTranscript(authorityKey, transcript, PairingProofPurpose.MAC_COMMIT)
        val stream = ScriptedV2Stream(
            initial = listOf(
                wire(PairingSetupPreludeV2.Challenge(challenge).encode()),
                wire(PairingSetupFrame.Transcript(transcript).encode()),
                wire(PairingSetupFrame.Receipt(transcript.setupID.copyBytes(), transcript.digest(), receiptSig).encode()),
            ),
            requiresDecisionProof = true,
        )
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            assertTrue(channel.requiresDecisionProof)
            channel.awaitTranscriptV2(credentials)
            val afterProposal = stream.sentBytes.size
            val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
            val decSig = signTranscript(decisionKey, transcript, PairingProofPurpose.PHONE_DECISION)
            var checkpointCalled = false
            val receipt = channel.submitDualProof(transcript.digest(), bioSig, decSig) {
                assertEquals(afterProposal, stream.sentBytes.size)
                bioSig.fill(0)
                decSig.fill(0)
                checkpointCalled = true
            }
            assertTrue(checkpointCalled)
            assertTrue(transcript.verify(receipt, point(authorityKey), PairingProofPurpose.MAC_COMMIT))
            val sentAfterDual = stream.sentBytes.size
            val dualBytes = stream.sentBytes.copyOfRange(afterProposal, sentAfterDual)
            val frame = assertIs<PairingSetupFrame.DualProof>(PairingSetupFrame.decode(firstFramedBody(dualBytes)))
            assertTrue(transcript.verify(frame.biometricSignature.copyBytes(), point(biometricKey), PairingProofPurpose.PHONE_BIOMETRIC))
            assertTrue(transcript.verify(frame.decisionSignature.copyBytes(), point(decisionKey), PairingProofPurpose.PHONE_DECISION))
            assertFails { channel.submitDualProof(transcript.digest(), bioSig, decSig) }
            assertEquals(sentAfterDual, stream.sentBytes.size)
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun decisionProofProfileRejectsMissingOrWrongSignaturesBeforeCheckpoint() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
        for (mode in 0..2) {
            val stream = ScriptedV2Stream(
                initial = listOf(
                    wire(PairingSetupPreludeV2.Challenge(challenge).encode()),
                    wire(PairingSetupFrame.Transcript(transcript).encode()),
                ),
                requiresDecisionProof = true,
            )
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                channel.awaitTranscriptV2(credentials)
                val before = stream.sentBytes.size
                var checkpoints = 0
                assertFails {
                    when (mode) {
                        0 -> channel.submitProof(transcript.digest(), bioSig) { checkpoints++ }
                        1 -> channel.submitDualProof(transcript.digest(), bioSig, ByteArray(64)) { checkpoints++ }
                        else -> channel.submitDualProof(transcript.digest(), bioSig, bioSig) { checkpoints++ }
                    }
                }
                assertEquals(0, checkpoints)
                assertEquals(before, stream.sentBytes.size)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
    }

    @Test fun decisionProofFramesCannotBeSentOnLegacyV2Profile() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val stream = ScriptedV2Stream(
            initial = listOf(
                wire(PairingSetupPreludeV2.Challenge(challenge).encode()),
                wire(PairingSetupFrame.Transcript(transcript).encode()),
            ),
            requiresDecisionProof = false,
        )
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            assertFalse(channel.requiresDecisionProof)
            channel.awaitTranscriptV2(credentials)
            val before = stream.sentBytes.size
            val bioSig = signTranscript(biometricKey, transcript, PairingProofPurpose.PHONE_BIOMETRIC)
            val decSig = signTranscript(decisionKey, transcript, PairingProofPurpose.PHONE_DECISION)
            var checkpoints = 0
            assertFails { channel.submitDualProof(transcript.digest(), bioSig, decSig) { checkpoints++ } }
            assertEquals(0, checkpoints)
            assertEquals(before, stream.sentBytes.size)
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun v2RejectsLegacyProposalAndMissingExporterBeforeAnyWrite() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        // Legacy awaitTranscript on V2 stream.
        run {
            val stream = ScriptedV2Stream(
                initial = listOf(wire(PairingSetupPreludeV2.Challenge(challenge).encode())),
                exporterBytes = ByteArray(0),
            )
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                assertFails { channel.awaitTranscript() }
                assertEquals(0, stream.sentBytes.size)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
        // Empty exporter on awaitTranscriptV2.
        run {
            val stream = ScriptedV2Stream(
                initial = listOf(wire(PairingSetupPreludeV2.Challenge(challenge).encode())),
                exporterBytes = ByteArray(0),
            )
            val parent = SupervisorJob()
            val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
            try {
                assertFails { channel.awaitTranscriptV2(credentials) }
                assertEquals(0, stream.sentBytes.size)
            } finally {
                channel.closeAndJoin()
                parent.cancelAndJoin()
            }
        }
    }

    @Test fun v2CancellationAfterProofDoesNotRepeatSubmission() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val stream = ScriptedV2Stream(initial = listOf(wire(PairingSetupPreludeV2.Challenge(challenge).encode())))
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            assertFails {
                withTimeout(500) {
                    channel.awaitTranscriptV2(credentials)
                }
            }
            val written = stream.sentBytes.size
            assertTrue(written > 4)
            assertFails { channel.awaitTranscriptV2(credentials) }
            assertEquals(written, stream.sentBytes.size)
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    @Test fun v2RejectsTranscriptThatChangesTheProvedDecisionKey() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val challenge = ByteArray(32) { 16 }
        val tamperedTranscript = PairingTranscript(
            ByteArray(16) { 11 },
            ByteArray(32) { 12 },
            phoneOffer,
            macOffer,
            1u,
            1u,
            point(authorityKey),
            point(macTransportKey),
            proposal.transportKey,
            PairingKey(ByteArray(16) { 9 }, point(otherDecisionKey)),
            proposal.biometricKey,
            ByteArray(32) { 14 },
            null,
            ByteArray(16) { 15 },
            1_000u,
            2_000u,
        )
        // Confirm the substituted transcript still passes invitation.validateMacClaims.
        invitation.validateMacClaims(tamperedTranscript)
        val stream = ScriptedV2Stream(
            initial = listOf(
                wire(PairingSetupPreludeV2.Challenge(challenge).encode()),
                wire(PairingSetupFrame.Transcript(tamperedTranscript).encode()),
            ),
        )
        val parent = SupervisorJob()
        val channel = PairingSetupChannel.authenticate(CoroutineScope(parent), stream, invitation, proposal, dispatcher = dispatcher)
        try {
            assertFailsWith<IllegalArgumentException> { channel.awaitTranscriptV2(credentials) }
            assertEquals(1, countFramedMessages(stream.sentBytes))
            val decoded = assertIs<PairingSetupPreludeV2.Proposal>(
                PairingSetupPreludeV2.decode(firstFramedBody(stream.sentBytes))
            )
            assertContentEquals(proposal.encode(), decoded.value.encode())
            assertFailsWith<IllegalStateException> { channel.transcript }
        } finally {
            channel.closeAndJoin()
            parent.cancelAndJoin()
        }
    }

    companion object {
        private fun ecKey(): KeyPair = KeyPairGenerator.getInstance("EC")
            .apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()

        private fun point(pair: KeyPair): ByteArray {
            val w = (pair.public as ECPublicKey).w
            fun scalar(n: BigInteger): ByteArray = n.toByteArray().takeLast(32).toByteArray().let { ByteArray(32 - it.size) + it }
            return byteArrayOf(4) + scalar(w.affineX) + scalar(w.affineY)
        }

        private val authorityKey = ecKey()
        private val macTransportKey = ecKey()
        private val phoneTransportKey = ecKey()
        private val decisionKey = ecKey()
        private val otherDecisionKey = ecKey()
        private val biometricKey = ecKey()

        private val scope = ChannelScope(ByteArray(16) { 1 }, ByteArray(16) { 2 }, ByteArray(16) { 3 }, ByteArray(16) { 4 })
        private val invitation = PairingInvitation(
            ByteArray(16) { 1 },
            ByteArray(16) { 2 },
            "Fixture",
            point(authorityKey),
            point(macTransportKey),
            1u,
        )
        private val credentials = PairingInvitationV2(
            invitation,
            ByteArray(16) { 5 },
            ByteArray(32) { 6 },
            lifetimeMilliseconds = 60_000u,
        )
        private val phoneOffer = ChannelOffer(ChannelRole.PHONE, scope, ByteArray(32) { 7 }, setOf(1u), emptyList(), emptySet())
        private val macOffer = ChannelOffer(ChannelRole.MAC, scope, ByteArray(32) { 13 }, setOf(1u), emptyList(), emptySet())
        private val proposal = PairingPhoneProposal(
            phoneOffer,
            PairingKey(ByteArray(16) { 8 }, point(phoneTransportKey)),
            PairingKey(ByteArray(16) { 9 }, point(decisionKey)),
            PairingKey(ByteArray(16) { 10 }, point(biometricKey)),
        )
        private val transcript = PairingTranscript(
            ByteArray(16) { 11 },
            ByteArray(32) { 12 },
            phoneOffer,
            macOffer,
            1u,
            1u,
            point(authorityKey),
            point(macTransportKey),
            proposal.transportKey,
            proposal.decisionKey,
            proposal.biometricKey,
            ByteArray(32) { 14 },
            null,
            ByteArray(16) { 15 },
            1_000u,
            2_000u,
        )
    }
}
