package dev.remozio.phone.transport

import dev.remozio.protocol.ChannelNegotiation
import dev.remozio.protocol.ChannelOffer
import dev.remozio.protocol.ChannelRole
import dev.remozio.protocol.ChannelScope
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.CopyOnWriteArrayList
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DirectFirstTLSIntegrationTest {
    private val validScope = ChannelScope(ByteArray(16) { 1 }, ByteArray(16) { 2 }, ByteArray(16) { 3 }, ByteArray(16) { 4 })
    private val wrongScope = ChannelScope(ByteArray(16) { 9 }, ByteArray(16) { 2 }, ByteArray(16) { 3 }, ByteArray(16) { 4 })

    private class LoopbackPeer(
        serverCertificates: HandshakeCertificates,
        private val alpn: String,
        private val scope: ChannelScope,
        private val stall: Boolean = false,
    ) : AutoCloseable {
        val listener = serverCertificates.sslContext().serverSocketFactory
            .createServerSocket(0, 2, InetAddress.getLoopbackAddress()) as SSLServerSocket
        init {
            listener.soTimeout = 5_000
            listener.needClientAuth = true
            listener.enabledProtocols = arrayOf("TLSv1.3")
            listener.sslParameters = listener.sslParameters.apply { applicationProtocols = arrayOf(alpn) }
        }
        val address = InetSocketAddress(listener.inetAddress, listener.localPort)
        val accepted = CompletableDeferred<Unit>()
        val offerReceived = CompletableDeferred<Unit>()

        suspend fun serveOnce() {
            val socket = runCatching { listener.accept() as SSLSocket }.getOrNull() ?: return
            accepted.complete(Unit)
            socket.use { tls ->
                tls.soTimeout = 5_000
                runCatching { tls.startHandshake() }.onFailure { return }
                if (stall) {
                    runCatching {
                        if (tls.inputStream.read() >= 0) {
                            offerReceived.complete(Unit)
                            while (tls.inputStream.read() >= 0) {
                                // Drain until the client closes.
                            }
                        }
                    }
                    return
                }
                val input = DataInputStream(tls.inputStream)
                val output = DataOutputStream(tls.outputStream)
                fun readFrame(): ByteArray {
                    val length = input.readInt()
                    return ByteArray(length).also(input::readFully)
                }
                fun writeFrame(bytes: ByteArray) {
                    output.writeInt(bytes.size)
                    output.write(bytes)
                    output.flush()
                }
                val macOffer = ChannelOffer(ChannelRole.MAC, scope, ByteArray(32) { 21 }, setOf(1uL), emptyList(), emptySet())
                val negotiation = ChannelNegotiation(macOffer, 1uL)
                try {
                    val localOffer = negotiation.offer()
                    negotiation.receiveOffer(readFrame())
                    writeFrame(localOffer)
                    negotiation.receiveConfirmation(readFrame())
                    writeFrame(negotiation.confirmation())
                    // Keep the peer open until the client closes the session.
                    runCatching { tls.inputStream.read() }
                } catch (_: Exception) {
                    // Expected on rejected scope/pin.
                } finally {
                    negotiation.close()
                }
            }
        }

        override fun close() {
            listener.close()
        }
    }

    private fun connector(
        purpose: EnrolledChannelPurpose = EnrolledChannelPurpose.APPROVALS,
        failures: MutableList<ChannelConnectFailure> = CopyOnWriteArrayList(),
    ) = ApprovalChannelConnector(
        localKeys = phoneKeys,
        peerPublicKey = macCert.keyPair.public.encoded,
        scope = validScope,
        requests = emptyList(),
        auditVersions = emptySet(),
        maximumPayloadBytes = 4_096,
        purpose = purpose,
        onRouteFailure = { failures += it },
    )

    private fun route(
        address: InetSocketAddress,
        onClose: (() -> Unit)? = null,
        cleanupGate: CompletableDeferred<Unit>? = null,
    ) = ApprovalCarrierRoute { parent ->
        val inner = DirectTCPConnector().connect(parent, address)
        if (onClose == null && cleanupGate == null) inner else object : EncryptedRecordTransport by inner {
            override fun close() {
                onClose?.invoke()
                inner.close()
            }
            override suspend fun awaitClosed() {
                cleanupGate?.await()
                inner.awaitClosed()
            }
        }
    }

    @Test fun authenticatesDirectOrFallsBackAfterPinScopeAndTimeoutRejection(): Unit = runBlocking {
        // Mode 0: valid direct peer authenticates without opening relay.
        LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { direct ->
            val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
            val connected = mutableListOf<Boolean>()
            var relayOpened = false
            val serverJob = launch(Dispatchers.IO) { direct.serveOnce() }
            val channel = connector(failures = failures).connect(
                this,
                flowOf(route(direct.address)),
                ApprovalCarrierRoute { relayOpened = true; error("Relay must not open") },
                onConnected = { connected += it },
            )
            channel.closeAndJoin()
            withTimeout(5_000) { serverJob.join() }
            assertFalse(relayOpened)
            assertEquals(listOf(false), connected)
            assertTrue(failures.isEmpty())
        }

        // Mode 1: wrong certificate on direct falls back to relay after closing direct.
        LoopbackPeer(otherServerCertificates, "remozio/1", validScope).use { direct ->
            LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { relay ->
                val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
                val connected = mutableListOf<Boolean>()
                val directClosed = java.util.concurrent.atomic.AtomicBoolean(false)
                val directJob = launch(Dispatchers.IO) { direct.serveOnce() }
                val relayJob = launch(Dispatchers.IO) { relay.serveOnce() }
                val channel = connector(failures = failures).connect(
                    this,
                    flowOf(route(direct.address, onClose = { directClosed.set(true) })),
                    ApprovalCarrierRoute { parent ->
                        assertTrue(directClosed.get())
                        DirectTCPConnector().connect(parent, relay.address)
                    },
                    onConnected = { connected += it },
                )
                channel.closeAndJoin()
                withTimeout(5_000) { directJob.join(); relayJob.join() }
                assertEquals(listOf(true), connected)
                assertEquals(1, failures.size)
                assertFalse(failures.single().relay)
                assertEquals(ChannelConnectStage.AUTHENTICATION, failures.single().stage)
            }
        }

        // Mode 2: wrong ChannelScope on direct falls back to relay after closing direct.
        LoopbackPeer(macServerCertificates, "remozio/1", wrongScope).use { direct ->
            LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { relay ->
                val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
                val connected = mutableListOf<Boolean>()
                val directClosed = java.util.concurrent.atomic.AtomicBoolean(false)
                val directJob = launch(Dispatchers.IO) { direct.serveOnce() }
                val relayJob = launch(Dispatchers.IO) { relay.serveOnce() }
                val channel = connector(failures = failures).connect(
                    this,
                    flowOf(route(direct.address, onClose = { directClosed.set(true) })),
                    ApprovalCarrierRoute { parent ->
                        assertTrue(directClosed.get())
                        DirectTCPConnector().connect(parent, relay.address)
                    },
                    onConnected = { connected += it },
                )
                channel.closeAndJoin()
                withTimeout(5_000) { directJob.join(); relayJob.join() }
                assertEquals(listOf(true), connected)
                assertEquals(1, failures.size)
                assertFalse(failures.single().relay)
                assertEquals(ChannelConnectStage.AUTHENTICATION, failures.single().stage)
            }
        }

        // Mode 3: stalled direct peer times out at 100 ms with delayed awaitClosed() gate.
        LoopbackPeer(macServerCertificates, "remozio/1", validScope, stall = true).use { direct ->
            LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { relay ->
                val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
                val connected = mutableListOf<Boolean>()
                val directClosed = CompletableDeferred<Unit>()
                val allowCleanup = CompletableDeferred<Unit>()
                var relaySawCleanupStillBlocked = false
                val directJob = launch(Dispatchers.IO) { direct.serveOnce() }
                val relayJob = launch(Dispatchers.IO) { relay.serveOnce() }
                val channel = connector(failures = failures).connect(
                    this,
                    flowOf(route(direct.address, onClose = { directClosed.complete(Unit) }, cleanupGate = allowCleanup)),
                    ApprovalCarrierRoute { parent ->
                        assertTrue(directClosed.isCompleted)
                        relaySawCleanupStillBlocked = !allowCleanup.isCompleted
                        DirectTCPConnector().connect(parent, relay.address)
                    },
                    directTimeoutMillis = 100,
                    onConnected = { connected += it },
                )
                assertTrue(relaySawCleanupStillBlocked)
                allowCleanup.complete(Unit)
                channel.closeAndJoin()
                withTimeout(5_000) { directJob.join(); relayJob.join() }
                assertEquals(listOf(true), connected)
                assertEquals(1, failures.size)
                val failure = failures.single()
                assertFalse(failure.relay)
                assertEquals(ChannelConnectStage.AUTHENTICATION, failure.stage)
                assertTrue(failure.elapsedMillis in 90..5_000, "Unexpected elapsedMillis=${failure.elapsedMillis}")
                assertEquals(
                    "APPROVALS direct route failed at AUTHENTICATION after ${failure.elapsedMillis} ms: Timeout",
                    failure.toString(),
                )
            }
        }
    }

    @Test fun relayCanComeFirstWithTheSamePin(): Unit = runBlocking {
        // (a) Valid relay connects over relay without opening direct.
        LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { relay ->
            val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
            val connected = mutableListOf<Boolean>()
            var directOpened = false
            val relayJob = launch(Dispatchers.IO) { relay.serveOnce() }
            val channel = connector(failures = failures).connect(
                this,
                flowOf(ApprovalCarrierRoute { directOpened = true; error("Direct must not open") }),
                route(relay.address),
                relayFirst = true,
                onConnected = { connected += it },
            )
            channel.closeAndJoin()
            withTimeout(5_000) { relayJob.join() }
            assertFalse(directOpened)
            assertEquals(listOf(true), connected)
            assertTrue(failures.isEmpty())
        }

        // (b) Relay with wrong certificate falls back to direct.
        LoopbackPeer(otherServerCertificates, "remozio/1", validScope).use { relay ->
            LoopbackPeer(macServerCertificates, "remozio/1", validScope).use { direct ->
                val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
                val connected = mutableListOf<Boolean>()
                val relayJob = launch(Dispatchers.IO) { relay.serveOnce() }
                val directJob = launch(Dispatchers.IO) { direct.serveOnce() }
                val channel = connector(failures = failures).connect(
                    this,
                    flowOf(route(direct.address)),
                    route(relay.address),
                    relayFirst = true,
                    onConnected = { connected += it },
                )
                channel.closeAndJoin()
                withTimeout(5_000) { relayJob.join(); directJob.join() }
                assertEquals(listOf(false), connected)
                assertEquals(1, failures.size)
                assertTrue(failures.single().relay)
            }
        }
    }

    @Test fun reportsARouteThatTheCallerCancels(): Unit = runBlocking {
        val purpose = EnrolledChannelPurpose.PUSH_REGISTRATION
        for (relayed in listOf(false, true)) {
            LoopbackPeer(macServerCertificates, purpose.applicationProtocol, validScope, stall = true).use { peer ->
                val failures = CopyOnWriteArrayList<ChannelConnectFailure>()
                val peerJob = launch(Dispatchers.IO) { peer.serveOnce() }
                val attempt = async {
                    connector(purpose = purpose, failures = failures).connect(
                        parent = this@runBlocking,
                        direct = if (relayed) emptyFlow() else flowOf(route(peer.address)),
                        relay = if (relayed) route(peer.address) else null,
                        directTimeoutMillis = 5_000,
                        relayFirst = relayed,
                    )
                }
                withTimeout(5_000) { peer.offerReceived.await() }
                attempt.cancelAndJoin()
                withTimeout(5_000) { peerJob.join() }
                assertEquals(1, failures.size)
                val failure = failures.single()
                assertEquals("Cancelled", failure.error)
                assertEquals(relayed, failure.relay)
                assertEquals(ChannelConnectStage.AUTHENTICATION, failure.stage)
            }
        }
    }

    companion object {
        private val phoneCert = HeldCertificate.Builder().ecdsa256().commonName("integration-phone").build()
        private val macCert = HeldCertificate.Builder().ecdsa256().commonName("integration-mac").build()
        private val otherCert = HeldCertificate.Builder().ecdsa256().commonName("integration-other").build()
        private val phoneKeys: Array<KeyManager> =
            arrayOf(HandshakeCertificates.Builder().heldCertificate(phoneCert).build().keyManager)
        private val macServerCertificates = HandshakeCertificates.Builder()
            .heldCertificate(macCert)
            .addTrustedCertificate(phoneCert.certificate)
            .build()
        private val otherServerCertificates = HandshakeCertificates.Builder()
            .heldCertificate(otherCert)
            .addTrustedCertificate(phoneCert.certificate)
            .build()
    }
}
