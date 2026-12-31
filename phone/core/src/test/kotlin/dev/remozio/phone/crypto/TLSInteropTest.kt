package dev.remozio.phone.crypto

import dev.remozio.phone.audit.*
import dev.remozio.phone.enrollment.*
import dev.remozio.phone.requests.*
import dev.remozio.phone.transport.*
import dev.remozio.protocol.*
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.security.KeyPair
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.security.interfaces.ECPublicKey
import java.time.Instant
import java.util.Base64
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlin.test.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.serialization.json.*
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.After
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TestName

class TLSInteropTest {
    @get:Rule val testName = TestName()
    private val ownedKeyManagers = mutableListOf<ClientTLSKeyManager>()

    @After
    fun releaseClientKeys() {
        ownedKeyManagers.forEach { it.close() }
    }

    @Test
    fun mutualTLS13PreservesPayloadThroughFragmentingOpaqueRelay() {
        peer().use { native ->
            for (payload in listOf(ByteArray(0), largePayload())) {
                TcpRelay(native.port).use { relay ->
                    socket(relay.port).use { tls ->
                        tls.startHandshake()
                        assertEquals("TLSv1.3", tls.session.protocol)
                        assertEquals(EXPERIMENT_ALPN, tls.applicationProtocol)
                        assertContentEquals(payload, exchange(tls, payload))
                    }
                    assertOpaque(relay.capture(), payload.size)
                }
            }
        }
    }

    @Test
    fun wrongServerPinFailsBeforeApplicationData() {
        peer().use { native ->
            socket(native.port, server = phone).use { tls ->
                assertFailsWith<SSLException> { tls.startHandshake() }
            }
        }
    }

    @Test
    fun wrongOrMissingClientIdentityCannotReceiveAnEcho() {
        peer().use { native ->
            for (identity in listOf(mac, null)) {
                noEcho { socket(native.port, identity).use { exchange(it, MARKER) } }
            }
        }
    }

    @Test
    fun expiredAndFutureClientCertificatesCannotReceiveAnEcho() {
        val now = Instant.now().toEpochMilli()
        val expired = certificate("expired", now - 7_200_000, now - 3_600_000)
        val future = certificate("future", now + 3_600_000, now + 7_200_000)
        assertFailsWith<java.security.cert.CertificateExpiredException> {
            expired.certificate.checkValidity()
        }
        assertFailsWith<java.security.cert.CertificateNotYetValidException> {
            future.certificate.checkValidity()
        }
        for (identity in listOf(expired, future)) {
            peer(identity).use { native ->
                noEcho { socket(native.port, identity).use { exchange(it, MARKER) } }
            }
        }
    }

    @Test
    fun downgradeAndWrongApplicationProtocolFail() {
        peer().use { native ->
            socket(native.port, version = "TLSv1.2").use { tls ->
                val error = assertFailsWith<IOException> { tls.startHandshake() }
                assertFalse(error is SocketTimeoutException)
            }
            noEcho { socket(native.port, alpn = WRONG_ALPN).use { exchange(it, MARKER) } }
        }
    }

    @Test
    fun relayTamperingCannotProduceApplicationReply() {
        peer().use { native ->
            TcpRelay(native.port).use { relay ->
                socket(relay.port).use { tls ->
                    tls.startHandshake()
                    relay.tamper.set(true)
                    noEcho { exchange(tls, MARKER) }
                    assertTrue(relay.changed.get(), "Relay did not mutate the client record")
                }
            }
        }
    }

    @Test
    fun oversizedFrameIsRejectedWithoutAnEcho() {
        peer().use { native ->
            socket(native.port).use { tls ->
                tls.startHandshake()
                noEcho {
                    DataOutputStream(tls.outputStream).apply {
                        writeInt(65_537)
                        flush()
                    }
                    if (tls.inputStream.read() == -1) null else byteArrayOf(1)
                }
            }
        }
    }

    @Test
    fun controllerPipeClosureStopsTheNativeListener() {
        peer().use { it.stop() }
    }

    @Test
    fun innerTLSCrossesAnIndependentlyAuthenticatedWebSocketCarrier() {
        peer().use { native ->
            WebSocketTLSRelay(native.port).use { relay ->
                socket(relay.port).use { tls ->
                    tls.startHandshake()
                    assertEquals("TLSv1.3", tls.session.protocol)
                    assertEquals(EXPERIMENT_ALPN, tls.applicationProtocol)
                    assertContentEquals(largePayload(), exchange(tls, largePayload()))
                }
                assertTrue(relay.outerAuthenticated.get())
                assertOpaque(relay.capture(), largePayload().size)
            }
        }
    }

    @Test
    fun validOuterTLSDoesNotOverrideTheInnerMacPin() {
        peer().use { native ->
            WebSocketTLSRelay(native.port).use { relay ->
                socket(relay.port, server = phone).use { tls ->
                    assertFailsWith<SSLException> { tls.startHandshake() }
                }
                assertTrue(relay.outerAuthenticated.get())
            }
        }
    }

    @Test
    fun outerCarrierTrustFailureDoesNotReachTheInnerPeer() {
        peer().use { native ->
            WebSocketTLSRelay(native.port, trustOuter = false).use { relay ->
                socket(relay.port).use { tls ->
                    val error = assertFailsWith<IOException> { tls.startHandshake() }
                    assertFalse(error is SocketTimeoutException)
                }
                assertFalse(relay.outerAuthenticated.get())
                assertContentEquals(ByteArray(0), relay.capture())
            }
        }
    }

    @Test
    fun authenticatedWebSocketRelayCannotAlterInnerTraffic() {
        peer().use { native ->
            WebSocketTLSRelay(native.port).use { relay ->
                socket(relay.port).use { tls ->
                    tls.startHandshake()
                    assertTrue(relay.outerAuthenticated.get())
                    relay.tamper.set(true)
                    noEcho { exchange(tls, MARKER) }
                    assertTrue(relay.changed.get())
                }
            }
        }
    }

    @Test
    fun engineExchangesFragmentedRecordsWithTheNativePeer() {
        peer().use { native ->
            for (readLimit in listOf(1, CHUNK_BYTES)) {
                TcpRelay(native.port).use { relay ->
                    Socket(loopback, relay.port).bounded().use { raw ->
                        engine().use { tls ->
                            val driver = EngineSocket(raw, tls, readLimit)
                            driver.handshake()
                            assertEquals(TLSClientState.OPEN, tls.state())
                            assertContentEquals(largePayload(), driver.exchange(largePayload()))
                        }
                    }
                    assertOpaque(relay.capture(), largePayload().size)
                }
            }
        }
    }

    @Test
    fun engineRejectsWrongPinClientIdentityAndApplicationProtocol() {
        peer().use { native ->
            val rejectedEngines =
                listOf(
                    engine(server = phone),
                    engine(alpn = WRONG_ALPN),
                    engine(identity = mac),
                )
            rejectedEngines.forEach { tls ->
                tls.use {
                    Socket(loopback, native.port).bounded().use { raw ->
                        val driver = EngineSocket(raw, tls, CHUNK_BYTES)
                        assertFailsWith<SSLException> {
                            driver.handshake()
                            // TLS 1.3 can finish locally before the server considers the client
                            // certificate.
                            driver.exchange(MARKER)
                        }
                        assertEquals(TLSClientState.FAILED, tls.state())
                        assertEquals(0, driver.plaintext.size())
                    }
                }
            }
        }
    }

    @Test
    fun engineLimitsAndAbortReleaseTheChannel() {
        engine(handshakeBudget = 1).use { tls ->
            assertFailsWith<SSLException> { tls.start() }
            assertEquals(TLSClientState.FAILED, tls.state())
        }
        engine().use { tls ->
            assertFailsWith<IllegalStateException> { tls.send(MARKER) }
            val start = tls.start()
            assertEquals(TLSClientState.HANDSHAKING, start.state)
            assertEquals(0, start.consumedPlaintextBytes)
            assertTrue(start.plaintext.isEmpty())
            assertTrue(start.encrypted.isNotEmpty())
            assertFailsWith<SSLException> { tls.receive(ByteArray(CHUNK_BYTES + 1)) }
            assertEquals(TLSClientState.FAILED, tls.state())
        }
        engine().use { tls ->
            tls.start()
            assertFailsWith<SSLException> { tls.endOfInput() }
            assertEquals(TLSClientState.FAILED, tls.state())
            tls.close()
            assertEquals(TLSClientState.CLOSED, tls.state())
            assertFailsWith<IllegalStateException> { tls.receive(byteArrayOf(1)) }
        }
    }

    @Test
    fun sessionOwnsAFragmentedNativeTlsExchange() = nativeTest {
        peer().use { native ->
            TcpRelay(native.port).use { relay ->
                val raw = Socket()
                val tls = engine()
                val carrier = DirectTCPConnector {
                    raw
                }
                    .connect(this, endpoint(relay.port), maximumMessageBytes = 311)
                TLSRecordSession(this, tls, carrier, IO_WAIT).joined { session ->
                    session.awaitOpen()
                    assertContentEquals(largePayload(), session.exchange(largePayload()))
                }
                assertTrue(raw.isClosed)
                assertEquals(TLSClientState.CLOSED, tls.state())
            }
        }
    }

    @Test
    fun sessionRejectsWrongPinAndReleasesTheNativeConnection() = nativeTest {
        peer().use { native ->
            val raw = Socket()
            val tls = engine(server = phone)
            val carrier = DirectTCPConnector { raw }.connect(this, endpoint(native.port))
            TLSRecordSession(this, tls, carrier, IO_WAIT).joined { session ->
                assertFailsWith<IOException> { session.awaitOpen() }
            }
            assertTrue(raw.isClosed)
            assertEquals(TLSClientState.CLOSED, tls.state())
        }
    }

    @Test
    fun ownedSessionCrossesThePlatformHttpsRelayConnector() = nativeTest {
        peer().use { native ->
            platformRelay(native).use { relay ->
                val carrier = relay.connect(this)
                assertEquals(311, carrier.maximumMessageBytes)
                val tls = engine()
                TLSRecordSession(this, tls, carrier, IO_WAIT).joined { session ->
                    session.awaitOpen()
                    assertContentEquals(largePayload(), session.exchange(largePayload()))
                }
                assertEquals(TLSClientState.CLOSED, tls.state())
                relay.assertAccessHeaders()
                assertOpaque(relay.capture(), largePayload().size)
            }
        }
    }

    @Test
    fun engineUsesWebSocketDirectlyWithoutAClientSocketBridge() {
        peer().use { native ->
            WebSocketTLSRelay(native.port, bridgeClient = false).use { relay ->
                engine().use { tls ->
                    EngineWebSocketFixture(relay, tls).use { driver ->
                        driver.handshake()
                        assertContentEquals(largePayload(), driver.exchange(largePayload()))
                    }
                }
                assertTrue(relay.outerAuthenticated.get())
                assertOpaque(relay.capture(), largePayload().size)
            }
        }
    }

    @Test
    fun directWebSocketCannotOverrideTheEnginePin() {
        peer().use { native ->
            WebSocketTLSRelay(native.port, bridgeClient = false).use { relay ->
                engine(server = phone).use { tls ->
                    EngineWebSocketFixture(relay, tls).use { driver ->
                        assertFailsWith<SSLException> { driver.handshake() }
                        assertEquals(TLSClientState.FAILED, tls.state())
                    }
                }
                assertTrue(relay.outerAuthenticated.get())
            }
        }
    }

    @Test
    fun directWebSocketRejectsOuterTrustFailureBeforeInnerBytes() {
        peer().use { native ->
            WebSocketTLSRelay(native.port, trustOuter = false, bridgeClient = false).use { relay ->
                engine().use { tls ->
                    EngineWebSocketFixture(relay, tls).use { driver ->
                        assertFailsWith<IOException> { driver.handshake() }
                        assertEquals(TLSClientState.NEW, tls.state())
                    }
                }
                assertFalse(relay.outerAuthenticated.get())
                assertContentEquals(ByteArray(0), relay.capture())
            }
        }
    }

    @Test
    fun directWebSocketTamperingCannotProduceAnEngineReply() {
        peer().use { native ->
            WebSocketTLSRelay(native.port, bridgeClient = false).use { relay ->
                engine().use { tls ->
                    EngineWebSocketFixture(relay, tls).use { driver ->
                        driver.handshake()
                        assertTrue(relay.outerAuthenticated.get())
                        relay.tamper.set(true)
                        val error = assertFailsWith<IOException> { driver.exchange(MARKER) }
                        assertFalse(error.message.orEmpty().contains("timed out"))
                        assertTrue(relay.changed.get())
                    }
                }
            }
        }
    }

    @Test
    fun negotiatedHostsExchangeSessionBoundMessagesThroughTheHttpsRelay() = nativeTest {
        negotiatedPeer().use { native ->
            platformRelay(native).use { relay ->
                openChannel(native, relay = relay).joined { channel ->
                    assertEnrollment(channel, EnrolledChannelPurpose.APPROVALS)
                    for (payload in
                        listOf(largePayload(), "second negotiated message".toByteArray())) {
                        channel.send(payload)
                        assertContentEquals(payload, channel.receive())
                    }
                }
                assertOpaque(relay.capture(), largePayload().size)
            }
        }
    }

    @Test
    fun pendingSnapshotPurposeCrossesNativeTlsDirectlyAndThroughTheRelay() = nativeTest {
        negotiatedPeer("commandMessages" to JsonPrimitive(true)).use { native ->
            val purpose = EnrolledChannelPurpose.PENDING_SNAPSHOT
            val requests = listOf(ChannelRequestCapability(0u, 1u, 1u, emptySet()))
            val query =
                PendingRequestSnapshotFrame.Query(id(16, 32), 8u, 32_768u, listOf(id(9))).encode()
            for (throughRelay in listOf(false, true)) {
                val relay = if (throughRelay) platformRelay(native) else null
                relay.use {
                    openChannel(native, purpose, relay = relay, requests = requests).joined {
                        channel ->
                        assertEnrollment(channel, purpose)
                        assertEquals(requests, channel.localRequests)
                        channel.send(query)
                        assertContentEquals(query, channel.receive())
                    }
                    relay?.let {
                        assertOpaque(
                            it.capture(),
                            marker = "dev.remozio.pending.snapshot".toByteArray(),
                        )
                    }
                }
            }
        }
    }

    @Test
    fun pendingSnapshotPurposeRejectsWrongScopeBeforeApplicationData() = nativeTest {
        negotiatedPeer("commandMessages" to JsonPrimitive(true)).use { native ->
            rejectWrongEnrollment(
                native,
                EnrolledChannelPurpose.PENDING_SNAPSHOT,
                requests = listOf(ChannelRequestCapability(0u, 1u, 1u, emptySet())),
            )
        }
    }

    @Test
    fun recoveryPurposeCarriesPreflightAndMaximumTokenOverNativeTlsAndOpaqueRelay() = nativeTest {
        val purpose = EnrolledChannelPurpose.PUSH_RECOVERY
        negotiatedPeer(
                "pushRecovery" to JsonPrimitive(true),
                "maximumPayloadBytes" to JsonPrimitive(1024),
            )
            .use { native ->
                for (throughRelay in listOf(false, true)) {
                    val relay = if (throughRelay) platformRelay(native) else null
                    relay.use {
                        openChannel(
                                native,
                                purpose,
                                relay = relay,
                                maximumPayload = PhonePushRecoveryFrame.MAXIMUM_BYTES,
                            )
                            .joined { channel ->
                                assertEnrollment(channel, purpose)
                                assertNoApprovalCapabilities(channel)
                                val probe = PhonePushRecoveryFrame.Probe(id(21))
                                channel.send(probe.encode())
                                val ready =
                                    assertIs<PhonePushRecoveryFrame.Ready>(
                                        PhonePushRecoveryFrame.decode(
                                            assertNotNull(channel.receive()),
                                        ),
                                    )
                                assertEquals(probe.correlationID, ready.correlationID)
                                val offer = maximumToken()
                                val resume = PhonePushRecoveryFrame.Resume(id(22), offer)
                                assertTrue(resume.encode().size > 1024)
                                channel.send(resume.encode())
                                val reply =
                                    assertIs<PhonePushRecoveryFrame.State>(
                                        PhonePushRecoveryFrame.decode(
                                            assertNotNull(channel.receive()),
                                        ),
                                    )
                                assertEquals(resume.correlationID, reply.correlationID)
                                assertEquals(enrolledScope(), reply.state.metadata.scope)
                                assertContentEquals(
                                    MessageDigest.getInstance("SHA-256")
                                        .digest(offer.token.toByteArray()),
                                    reply.state.metadata.tokenDigest,
                                )
                                assertEquals(
                                    PhonePushRecoveryPhase.MAPPING_OBSERVED,
                                    reply.state.phase,
                                )
                                assertEquals(4uL, reply.state.observationAgeMilliseconds)
                            }
                        relay?.let {
                            assertOpaque(it.capture(), marker = TOKEN_MARKER.toByteArray())
                        }
                    }
                }
            }
    }

    @Test
    fun recoveryPurposeRefusalPrecedesAnyTokenOverNativeTls() = nativeTest {
        negotiatedPeer(
                "pushRecovery" to JsonPrimitive(true),
                "recoverySupported" to JsonPrimitive(false),
            )
            .use { native ->
                val purpose = EnrolledChannelPurpose.PUSH_RECOVERY
                openChannel(native, purpose, maximumPayload = PhonePushRecoveryFrame.MAXIMUM_BYTES)
                    .joined { channel ->
                        assertEnrollment(channel, purpose)
                        val probe = PhonePushRecoveryFrame.Probe(id(24))
                        channel.send(probe.encode())
                        val outcome =
                            assertIs<PhonePushRecoveryFrame.Outcome>(
                                PhonePushRecoveryFrame.decode(assertNotNull(channel.receive())),
                            )
                        assertEquals(probe.correlationID, outcome.correlationID)
                        assertEquals(PhonePushRecoveryFailure.INCOMPATIBLE, outcome.failure)
                    }
            }
    }

    @Test
    fun registrationPurposeCarriesMaximumTokenDirectlyAndThroughTheRelayWithItsOwnBudget() =
        nativeTest {
            val purpose = EnrolledChannelPurpose.PUSH_REGISTRATION
            negotiatedPeer(
                    "pushRegistration" to JsonPrimitive(true),
                    "maximumPayloadBytes" to JsonPrimitive(1024),
                )
                .use { native ->
                    for (throughRelay in listOf(false, true)) {
                        val relay = if (throughRelay) platformRelay(native) else null
                        relay.use {
                            openChannel(
                                    native,
                                    purpose,
                                    relay = relay,
                                    maximumPayload = PhonePushRegistrationFrame.MAXIMUM_BYTES,
                                )
                                .joined { channel ->
                                    assertEnrollment(channel, purpose)
                                    assertNoApprovalCapabilities(channel)
                                    val offer =
                                        PhonePushRegistrationFrame.Offer(id(25), maximumToken())
                                    val encoded = offer.encode()
                                    assertTrue(encoded.size > 1024)
                                    channel.send(encoded)
                                    val reply =
                                        assertIs<PhonePushRegistrationFrame.Outcome>(
                                            PhonePushRegistrationFrame.decode(
                                                assertNotNull(channel.receive()),
                                            ),
                                        )
                                    assertEquals(offer.correlationID, reply.correlationID)
                                    assertEquals(
                                        PhonePushRegistrationOutcome.INCOMPATIBLE,
                                        reply.outcome,
                                    )
                                }
                            relay?.let {
                                assertOpaque(it.capture(), marker = TOKEN_MARKER.toByteArray())
                            }
                        }
                    }
                }
        }

    @Test
    fun registrationPurposeRejectsTheWrongEnrollmentBeforeApplicationData() = nativeTest {
        negotiatedPeer("pushRegistration" to JsonPrimitive(true)).use { native ->
            rejectWrongEnrollment(native, EnrolledChannelPurpose.PUSH_REGISTRATION)
        }
    }

    @Test
    fun receiptPurposeCrossesNativeTlsDirectlyAndThroughTheRelay() = nativeTest {
        val purpose = EnrolledChannelPurpose.PAIRING_RECEIPT
        negotiatedPeer("receiptRecovery" to JsonPrimitive(true)).use { native ->
            for (throughRelay in listOf(false, true)) {
                val relay = if (throughRelay) platformRelay(native) else null
                relay.use {
                    openChannel(
                            native,
                            purpose,
                            relay = relay,
                            maximumPayload = PairingReceiptFrame.MAXIMUM_BYTES,
                        )
                        .joined { channel ->
                            assertEnrollment(channel, purpose)
                            val query = PairingReceiptFrame.Query(id(26))
                            channel.send(query.encode())
                            val reply =
                                assertIs<PairingReceiptFrame.Response>(
                                    PairingReceiptFrame.decode(assertNotNull(channel.receive())),
                                )
                            assertEquals(query.setupID, reply.setupID)
                            assertContentEquals(id(8, 64), reply.signature?.copyBytes())
                        }
                }
            }
        }
    }

    @Test
    fun signedMessagesReachTheInboxAfterACaptureRefusalThroughTheNegotiatedHttpsRelay(): Unit =
        negotiatedPeer("commandMessages" to JsonPrimitive(true)).use { f ->
            val limits = CborLimits(32768, 32, 4096)
            val key = certificate("command-authority").keyPair
            fun id(value: Int, count: Int = 16) = ByteArray(count) { value.toByte() }
            val authority = point(key)
            val capture = commandCapture()
            val captures = CommandCaptureBudgetFixture(capture, limits)
            fun request(requestID: Int, bytes: ByteArray) =
                IssuedRequestPayload(
                    RequestContract(RequestKind.COMMAND, 1u, 1u),
                    id(1),
                    id(2),
                    id(requestID),
                    id(9, 32),
                    emptySet(),
                    1000u,
                    61000u,
                    bytes,
                    listOf(CapturedAction(ActionChoice.EXECUTE, ActionScope.CurrentRequest)),
                    limits,
                    limits,
                )
            fun message(
                body: ByteArray,
                type: ApprovalMessageType,
                purpose: SigningPurpose,
            ): ByteArray {
                val signature =
                    sign(key, SigningInput.make(1u, type, purpose, body, limits, limits))
                return ApprovalMessage(1u, type, purpose, body, signature).encode(limits.maxBytes)
            }
            fun issued(request: IssuedRequestPayload) =
                message(
                    request.encode(limits),
                    ApprovalMessageType.REQUEST,
                    SigningPurpose.ISSUED_REQUEST,
                )
            fun terminal(request: IssuedRequestPayload) =
                message(
                    RequestStatusPayload(
                            id(1),
                            id(2),
                            request.requestID,
                            request.requestDigest(limits, limits),
                            request.challenge,
                            2u,
                            RequestPhase.EXPIRED,
                            RequestStatusReason.AUTHORIZATION_EXPIRED,
                            id(10),
                            60000u,
                            null,
                            null,
                            false,
                            60000u,
                            null,
                        )
                        .encode(limits),
                    ApprovalMessageType.STATUS,
                    SigningPurpose.STATUS,
                )
            val refused = request(7, captures.longCapture)
            CommandRequestInbox(1, 4).use { inbox ->
                val enrollment = inbox.add(id(1), id(2), authority, captures.receiverLimits)
                runBlocking {
                    repeat(2) { attempt ->
                        WebSocketTLSRelay(f.port, bridgeClient = false, connectorMode = true).use {
                            relay ->
                            withTimeout(10_000) {
                                val next = request(8 + attempt, captures.shortCapture)
                                val carrier =
                                    relay.connector.connect(
                                        this,
                                        relay.endpoint,
                                        RelayAccessCredential(
                                            relay.endpoint,
                                            "synthetic-id",
                                            "synthetic-secret",
                                        ),
                                        maximumMessageBytes = 311,
                                    )
                                val session =
                                    TLSRecordSession(
                                        this,
                                        engine(
                                            alpn =
                                                EnrolledChannelPurpose.APPROVALS
                                                    .applicationProtocol,
                                        ),
                                        carrier,
                                        handshakeTimeoutMillis = 4_000,
                                    )
                                try {
                                    val channel =
                                        NegotiatedTLSChannel.connect(
                                            session,
                                            ChannelScope(id(1), id(2), id(3), id(4)),
                                            listOf(
                                                ChannelRequestCapability(0u, 1u, 1u, emptySet()),
                                            ),
                                            emptySet(),
                                            65536,
                                            timeoutMillis = 4_000,
                                        )
                                    try {
                                        val receiver =
                                            CommandRequestReceiver.bind(
                                                enrollment,
                                                channel,
                                                id(3),
                                                id(4),
                                                queryRetainedOnStart = false,
                                            ) {
                                                ElapsedInstant(0, 100u)
                                            }
                                        val receiving = async { receiver.run() }
                                        try {
                                            channel.send(issued(refused))
                                            channel.send(terminal(refused))
                                            channel.send(issued(next))
                                            val id = CborValue.Bytes(next.requestID)
                                            val owner =
                                                enrollment.requestSessions
                                                    .first { rows ->
                                                        rows.any { it.identity.requestID == id }
                                                    }
                                                    .single { it.identity.requestID == id }
                                            assertNotNull(
                                                owner.snapshot(ElapsedInstant(0, 100u)).capture,
                                            )
                                            channel.send(terminal(next))
                                            owner.revisions.first { it == 2uL }
                                            assertNull(
                                                owner.snapshot(ElapsedInstant(0, 100u)).capture,
                                            )
                                            assertEquals(
                                                RequestPhase.EXPIRED,
                                                owner
                                                    .snapshot(ElapsedInstant(0, 100u))
                                                    .status!!
                                                    .status
                                                    .phase,
                                            )
                                            assertTrue(receiver.captureOmitted)
                                            assertTrue(receiving.isActive)
                                            assertEquals(attempt + 1, enrollment.sessions().size)
                                        } finally {
                                            receiver.close()
                                            receiving.await()
                                        }
                                    } finally {
                                        channel.closeAndJoin()
                                    }
                                } finally {
                                    session.closeAndJoin()
                                }
                            }
                        }
                    }
                }
            }
        }

    @Test
    fun phoneRepairNoticeIsAcceptedBySwiftAndVisibleInSetupV4() =
        commandPeer(repairNotices = true).use { fixture ->
            fun id(byte: Byte) = ByteArray(16) { byte }
            val scope = ChannelScope(id(1), id(2), id(3), id(4))
            val bounds = CborLimits(16_000, 12, 1024)
            val limits = RequestLimits(bounds, bounds, bounds, bounds)
            val requests =
                listOf(
                    ChannelRequestCapability(0u, 1u, 1u, setOf(PhoneRepairNoticeFrame.CAPABILITY)),
                )
            val connector =
                ApprovalChannelConnector(
                    enrollmentKeys(phone),
                    mac.certificate.publicKey.encoded,
                    scope,
                    requests,
                    emptySet(),
                    16_384,
                )
            val started = System.nanoTime()
            fun clock() = ElapsedInstant(0, ((System.nanoTime() - started) / 1_000_000).toULong())
            CommandRequestInbox(1, 2).use { inbox ->
                val enrollment =
                    inbox.add(id(1), id(2), requireNotNull(fixture.authorityPublicKey), limits)
                runBlocking {
                    withTimeout(15_000) {
                        val channel =
                            connector.connect(
                                this,
                                flowOf(
                                    ApprovalCarrierRoute { owner ->
                                        DirectTCPConnector()
                                            .connect(
                                                owner,
                                                InetSocketAddress("127.0.0.1", fixture.port),
                                            )
                                    },
                                ),
                                null,
                            )
                        val receiver =
                            CommandRequestReceiver.bind(
                                enrollment,
                                channel,
                                id(3),
                                id(4),
                                queryRetainedOnStart = false,
                                clock = ::clock,
                            )
                        val reading = async { receiver.run() }
                        try {
                            assertTrue(receiver.supportsPhoneRepairNotices)
                            val empty = fixture.controllerResponse("phone-repair-snapshot")
                            assertEquals(4, empty.getValue("version").jsonPrimitive.int)
                            assertEquals(1, empty.getValue("active").jsonPrimitive.int)
                            assertEquals(0, empty.getValue("reason").jsonPrimitive.int)
                            val session =
                                enrollment.requestSessions.first { it.isNotEmpty() }.single()
                            val initial = session.revisions.first { it > 0uL }
                            val decision = decision.private
                            fun notice(
                                reason: PhoneRepairNoticeFrame.Reason,
                            ): PhoneRepairNoticeFrame {
                                val signature =
                                    Signature.getInstance("SHA256withECDSA").run {
                                        initSign(decision)
                                        update(PhoneRepairNoticeFrame.signingInput(scope, reason))
                                        P256SignatureEncoding.fromDer(sign())
                                    }
                                return PhoneRepairNoticeFrame(scope, reason, signature)
                            }
                            receiver.sendPhoneRepairNotice(
                                notice(PhoneRepairNoticeFrame.Reason.BIOMETRIC_CHANGED),
                            )
                            receiver.sendPhoneRepairNotice(
                                notice(PhoneRepairNoticeFrame.Reason.LEGACY_POLICY),
                            )
                            // A following query proves that Swift has consumed both earlier frames.
                            channel.send(
                                RequestStatusQuery(session.identity.requestID.copyBytes()).encode(),
                            )
                            session.revisions.first { it > initial }
                            val listed = fixture.controllerResponse("phone-repair-snapshot")
                            assertEquals(4, listed.getValue("version").jsonPrimitive.int)
                            assertEquals(1, listed.getValue("active").jsonPrimitive.int)
                            assertEquals(2, listed.getValue("reason").jsonPrimitive.int)
                            val command = fixture.controllerResponse("command-snapshot")
                            assertEquals(0, command.getValue("consumed").jsonPrimitive.int)
                            assertEquals(0, command.getValue("dispatched").jsonPrimitive.int)
                        } finally {
                            receiver.close()
                            reading.cancelAndJoin()
                            channel.closeAndJoin()
                        }
                    }
                }
            }
        }

    @Test
    fun phoneBuiltDeclineReachesTheNativeRequestExchange() =
        nativeCommandDecision(ActionChoice.DECLINE, RequestPhase.DECLINED)

    @Test
    fun phoneBuiltExecuteAuthorizesWithoutDispatchInTheNativeRequestExchange() =
        nativeCommandDecision(ActionChoice.EXECUTE, RequestPhase.AUTHORIZED)

    @Test
    fun nativeRequestExchangeRejectsADecisionFromAnUnenrolledKey() =
        nativeCommandDecision(ActionChoice.DECLINE, expectedPhase = null)

    private fun nativeCommandDecision(choice: ActionChoice, expectedPhase: RequestPhase?): Unit =
        commandPeer().use { fixture ->
            fun id(byte: Byte) = ByteArray(16) { byte }
            val scope = ChannelScope(id(1), id(2), id(3), id(4))
            val bodyLimits = CborLimits(16_000, 12, 1024)
            val limits = RequestLimits(bodyLimits, bodyLimits, bodyLimits, bodyLimits)
            val connector =
                ApprovalChannelConnector(
                    enrollmentKeys(phone),
                    mac.certificate.publicKey.encoded,
                    scope,
                    listOf(ChannelRequestCapability(0u, 1u, 1u, emptySet())),
                    emptySet(),
                    16_384,
                )
            val started = System.nanoTime()
            fun clock() = ElapsedInstant(0, ((System.nanoTime() - started) / 1_000_000).toULong())
            CommandRequestInbox(1, 2).use { inbox ->
                val enrollment =
                    inbox.add(id(1), id(2), requireNotNull(fixture.authorityPublicKey), limits)
                runBlocking {
                    withTimeout(15_000) {
                        val channel =
                            connector.connect(
                                this,
                                flowOf(
                                    ApprovalCarrierRoute { owner ->
                                        DirectTCPConnector()
                                            .connect(
                                                owner,
                                                InetSocketAddress("127.0.0.1", fixture.port),
                                            )
                                    },
                                ),
                                null,
                            )
                        try {
                            val receiver =
                                CommandRequestReceiver.bind(
                                    enrollment,
                                    channel,
                                    id(3),
                                    id(4),
                                    queryRetainedOnStart = false,
                                    clock = ::clock,
                                )
                            val receiving = async {
                                try {
                                    receiver.run()
                                } catch (failure: IOException) {
                                    if (expectedPhase != null) throw failure
                                }
                            }
                            try {
                                val session =
                                    enrollment.requestSessions.first { it.isNotEmpty() }.single()
                                val initialRevision = session.revisions.first { it > 0uL }
                                val requestID = session.identity.requestID.copyBytes()
                                channel.send(RequestStatusQuery(requestID).encode())
                                val queryRevision = session.revisions.first { it > initialRevision }
                                val pending =
                                    requireNotNull(session.snapshot(clock()).status).status
                                assertTrue(
                                    pending.phase in
                                        setOf(RequestPhase.QUEUED, RequestPhase.PRESENTED),
                                )

                                val execute = choice == ActionChoice.EXECUTE
                                val keyID: Byte = if (execute) 7 else 6
                                val purpose =
                                    if (execute) SigningPurpose.BIOMETRIC_AUTHORIZATION
                                    else SigningPurpose.CANCELLATION
                                val enrolledKey = if (execute) biometric else decision
                                val signingKey =
                                    if (expectedPhase != null) enrolledKey.private
                                    else certificate("unregistered-decision").keyPair.private
                                val action = CapturedAction(choice, ActionScope.CurrentRequest)
                                val message =
                                    session.withPendingDecision(
                                        clock(),
                                        id(3),
                                        id(keyID),
                                        action,
                                    ) { decision ->
                                        val body = decision.encode(limits.body)
                                        val signature =
                                            Signature.getInstance("SHA256withECDSA").run {
                                                initSign(signingKey)
                                                update(
                                                    SigningInput.make(
                                                        1u,
                                                        ApprovalMessageType.DECISION,
                                                        purpose,
                                                        body,
                                                        limits.body,
                                                        limits.signing,
                                                    ),
                                                )
                                                P256SignatureEncoding.fromDer(sign())
                                            }
                                        ApprovalMessage(
                                            1u,
                                            ApprovalMessageType.DECISION,
                                            purpose,
                                            body,
                                            signature,
                                        )
                                    }
                                receiver.sendDecision(message.encode(limits.body.maxBytes))

                                if (expectedPhase == null) {
                                    receiving.await()
                                    assertEquals(queryRevision, session.revisions.value)
                                } else {
                                    session.revisions.first { it > queryRevision }
                                    val observed =
                                        requireNotNull(session.snapshot(clock()).status).status
                                    assertEquals(expectedPhase, observed.phase)
                                    assertContentEquals(requestID, observed.requestID)
                                    assertContentEquals(id(3), observed.decisionPhoneID)
                                }
                                val snapshot = fixture.controllerResponse("command-snapshot")
                                val consumed = if (expectedPhase == null) 0 else 1
                                assertEquals(
                                    consumed,
                                    snapshot.getValue("receipt").jsonPrimitive.int,
                                )
                                assertEquals(
                                    consumed,
                                    snapshot.getValue("consumed").jsonPrimitive.int,
                                )
                                assertEquals(0, snapshot.getValue("dispatched").jsonPrimitive.int)
                            } finally {
                                receiver.close()
                                receiving.await()
                            }
                        } finally {
                            channel.closeAndJoin()
                        }
                    }
                }
            }
        }

    @Test
    fun negotiatedNativeHostRejectsWrongEnrollmentScope() = nativeTest {
        negotiatedPeer().use { native ->
            val raw = Socket()
            val carrier = DirectTCPConnector { raw }.connect(this, endpoint(native.port))
            val tls = engine(alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol)
            TLSRecordSession(this, tls, carrier, IO_WAIT).joined { session ->
                session.awaitOpen()
                val wrongScope = ChannelScope(id(0), id(0), id(0), id(0))
                assertFailsWith<IOException> {
                    NegotiatedTLSChannel.connect(
                        session,
                        wrongScope,
                        emptyList(),
                        emptySet(),
                        65_536,
                        timeoutMillis = IO_WAIT,
                    )
                }
            }
            assertTrue(raw.isClosed)
        }
    }

    @Test
    fun nativeListenerBindsEachTransportIdentityToItsOwnScope() = nativeTest {
        negotiatedPeer(
                "secondPeerPublicKey" to
                    JsonPrimitive(encode(otherPhone.certificate.publicKey.encoded)),
            )
            .use { native ->
                for ((identity, ownPhone, otherID) in
                    listOf(Triple(phone, 3, 5), Triple(otherPhone, 5, 3))) {
                    openChannel(native, identity = identity, scope = enrolledScope(ownPhone))
                        .joined { channel ->
                            assertEquals(enrolledScope(ownPhone), channel.negotiated.peer.scope)
                            channel.send(MARKER)
                            assertContentEquals(MARKER, channel.receive())
                        }
                    assertFailsWith<IOException> {
                        openChannel(native, identity = identity, scope = enrolledScope(otherID))
                    }
                }
            }
    }

    @Test
    fun nativeListenerRejectsExcessConnectionsBeforeStartingHandshake() {
        negotiatedPeer("maximumConnections" to JsonPrimitive(1)).use { native ->
            socket(native.port, alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol).use {
                first ->
                first.startHandshake()
                assertEquals("TLSv1.3", first.session.protocol)
                val failure =
                    assertFailsWith<IOException> {
                        socket(
                                native.port,
                                alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol,
                            )
                            .use { excess ->
                                excess.soTimeout = 1_000
                                excess.startHandshake()
                            }
                    }
                assertFalse(failure is SocketTimeoutException)
            }
        }
    }

    @Test
    fun nativeListenerCloseAbortsAnExistingHandshakeAndStopsAccepting() {
        negotiatedPeer().use { native ->
            socket(native.port, alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol).use {
                active ->
                active.startHandshake()
                active.soTimeout = 1_000
                native.closeListener()
                noEcho { if (active.inputStream.read() == -1) null else byteArrayOf(1) }
                val failure =
                    assertFailsWith<IOException> {
                        socket(
                                native.port,
                                alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol,
                            )
                            .use { stopped ->
                                stopped.soTimeout = 1_000
                                stopped.startHandshake()
                            }
                    }
                assertFalse(failure is SocketTimeoutException)
            }
        }
    }

    @Test
    fun nativeListenerRejectsUnknownIdentityAndWrongProtocol() {
        negotiatedPeer().use { native ->
            val alpn = EnrolledChannelPurpose.APPROVALS.applicationProtocol
            noEcho { socket(native.port, identity = mac, alpn = alpn).use { exchange(it, MARKER) } }
            noEcho { socket(native.port, alpn = WRONG_ALPN).use { exchange(it, MARKER) } }
            noEcho {
                socket(native.port, version = "TLSv1.2", alpn = alpn).use { exchange(it, MARKER) }
            }
        }
    }

    private suspend fun CoroutineScope.rejectWrongEnrollment(
        native: NativePeer,
        purpose: EnrolledChannelPurpose,
        requests: List<ChannelRequestCapability> = emptyList(),
    ) {
        assertFailsWith<IOException> {
            openChannel(native, purpose, scope = enrolledScope(5), requests = requests)
        }
        val cancelled = CancellationException("Synthetic caller cancellation")
        val connector =
            ApprovalChannelConnector(
                enrollmentKeys(phone),
                mac.certificate.publicKey.encoded,
                enrolledScope(),
                requests,
                emptySet(),
                65_536,
                purpose = purpose,
            )
        val propagated =
            assertFailsWith<CancellationException> {
                connector.connect(
                    this,
                    kotlinx.coroutines.flow.flow { throw cancelled },
                    relay = null,
                )
            }
        assertEquals(cancelled.message, propagated.message)
    }

    private suspend fun CoroutineScope.openChannel(
        native: NativePeer,
        purpose: EnrolledChannelPurpose = EnrolledChannelPurpose.APPROVALS,
        identity: HeldCertificate = phone,
        scope: ChannelScope = enrolledScope(),
        relay: WebSocketTLSRelay? = null,
        requests: List<ChannelRequestCapability> = emptyList(),
        auditVersions: Set<ULong> = emptySet(),
        maximumPayload: Int = 65_536,
    ): NegotiatedTLSChannel {
        var routeTimedOut = false
        val connector =
            ApprovalChannelConnector(
                enrollmentKeys(identity),
                mac.certificate.publicKey.encoded,
                scope,
                requests,
                auditVersions,
                maximumPayload,
                purpose = purpose,
                onRouteFailure = { failure ->
                    if (failure.error.contains("timeout", ignoreCase = true)) routeTimedOut = true
                },
            )
        val direct = ApprovalCarrierRoute { owner ->
            DirectTCPConnector().connect(owner, endpoint(native.port), timeoutMillis = IO_WAIT)
        }
        return try {
            connector.connect(
                this,
                if (relay == null) flowOf(direct) else emptyFlow(),
                relay?.let { ApprovalCarrierRoute { owner -> it.connect(owner) } },
            )
        } catch (failure: IOException) {
            assertFalse(routeTimedOut, "Enrollment exchange reached the route deadline")
            throw failure
        }
    }

    private suspend fun <T> NegotiatedTLSChannel.joined(
        block: suspend (NegotiatedTLSChannel) -> T,
    ): T =
        try {
            withTimeout(IO_WAIT) { block(this@joined) }
        } finally {
            withContext(NonCancellable) { withTimeout(IO_WAIT) { closeAndJoin() } }
        }

    private fun assertEnrollment(channel: NegotiatedTLSChannel, purpose: EnrolledChannelPurpose) {
        assertEquals(purpose, channel.purpose)
        assertEquals(1uL, channel.negotiated.envelopeVersion)
        assertEquals(ChannelRole.MAC, channel.negotiated.peer.role)
        assertEquals(enrolledScope(), channel.negotiated.peer.scope)
    }

    private fun assertNoApprovalCapabilities(channel: NegotiatedTLSChannel) {
        assertTrue(channel.localRequests.isEmpty())
        assertTrue(channel.localAuditVersions.isEmpty())
        assertTrue(channel.negotiated.peer.requests.isEmpty())
        assertTrue(channel.negotiated.peer.auditVersions.isEmpty())
    }

    @Test
    fun routingStatusUsesNativeTlsRootSignaturesAndAnOpaqueRelay() = nativeTest {
        journalPeer().use { native ->
            val record = enrollment(native)
            var elapsedNanos = 1_000_000L
            val clock = { elapsedNanos }
            fun assertFreshStatus(result: PhoneRoutingResult.Verified) {
                assertRouting(result, RoutingStatusOutcome.STATUS, RoutingStatusMode.PRESENT, 1u)
                assertEquals(RoutingStatusReason.MANUAL_PRESENT, result.response.state.reason)
                elapsedNanos += 999_000_000L
                assertEquals(999L, result.ageMilliseconds())
                assertTrue(result.isFresh(1_000))
                elapsedNanos += 1_000_000L
                assertFalse(result.isFresh(1_000))
            }
            assertFreshStatus(assertIs(routing(native, record, clock = clock) { status() }))
            platformRelay(native).use { relay ->
                assertFreshStatus(assertIs(routing(native, record, relay, clock) { status() }))
                relay.assertAccessHeaders()
                assertOpaque(relay.capture(), marker = "dev.remozio.phone.routing".toByteArray())
            }
            assertEquals(1, native.control().routingEvents)
        }
    }

    @Test
    fun routingAwayAndHistoricalReceiptUseTheDurableRootJournal() = nativeTest {
        journalPeer().use { native ->
            val record = enrollment(native)
            val challenge = signedChallenge(native, record)
            val away =
                assertIs<PhoneRoutingResult.Verified>(
                    routing(native, record) { apply(challenge.first, challenge.second) },
                )
            assertRouting(
                away,
                RoutingStatusOutcome.APPLIED,
                RoutingStatusMode.AWAY,
                2u,
                applied = 2u,
            )
            val present = native.control("present")
            assertEquals(3uL, present.revision)
            val repeat =
                assertIs<PhoneRoutingResult.Verified>(
                    routing(native, record) { apply(challenge.first, challenge.second) },
                )
            assertRouting(
                repeat,
                RoutingStatusOutcome.APPLIED,
                RoutingStatusMode.PRESENT,
                3u,
                applied = 2u,
            )
            val after = native.control()
            assertEquals(present, after)
            assertEquals(3, after.routingEvents)
        }
    }

    @Test
    fun routingStaleControlReturnsSignedConflictWithoutAnotherAuditWrite() = nativeTest {
        journalPeer().use { native ->
            val record = enrollment(native)
            val first = signedChallenge(native, record)
            val second = signedChallenge(native, record)
            assertFalse(first.first.bytes(record).contentEquals(second.first.bytes(record)))
            val applied =
                assertIs<PhoneRoutingResult.Verified>(
                    routing(native, record) { apply(first.first, first.second) },
                )
            assertRouting(
                applied,
                RoutingStatusOutcome.APPLIED,
                RoutingStatusMode.AWAY,
                2u,
                applied = 2u,
            )
            val conflict =
                assertIs<PhoneRoutingResult.Verified>(
                    routing(native, record) { apply(second.first, second.second) },
                )
            assertRouting(conflict, RoutingStatusOutcome.CONFLICT, RoutingStatusMode.AWAY, 2u)
            assertEquals(2, native.control().routingEvents)
        }
    }

    @Test
    fun routingExpiredRootChallengeCannotChangeMode() = nativeTest {
        journalPeer().use { native ->
            val record = enrollment(native)
            val challenge = signedChallenge(native, record)
            val before = native.control("expire")
            assertFailsWith<IOException> {
                routing(native, record) { apply(challenge.first, challenge.second) }
            }
            val after = native.control()
            assertEquals(1uL, after.revision)
            assertEquals(1, after.routingEvents)
            assertEquals(before, after)
        }
    }

    @Test
    fun routingRequiresBothRootSupportAndTheEnrolledAuthorityPin() = nativeTest {
        journalPeer().use { native ->
            val wrongRoot = enrollment(native, authority = point(otherPhone.keyPair))
            assertFailsWith<IOException> { routing(native, wrongRoot) { status() } }
            assertEquals(1, native.control().routingEvents)
        }
        journalPeer(supported = false).use { native ->
            openChannel(native).joined { assertEnrollment(it, EnrolledChannelPurpose.APPROVALS) }
            assertFailsWith<IOException> { routing(native, enrollment(native)) { status() } }
            assertEquals(1, native.control().routingEvents)
        }
    }

    @Test
    fun routingControllerClosureJoinsTheNativeTransportWithoutAnApplicationReply() = nativeTest {
        journalPeer().use { native ->
            routing(native, enrollment(native)) {
                native.stop()
                assertFailsWith<IOException> { status() }
            }
        }
    }

    @Test
    fun auditNativeJournalSyncsBoundedPagesDirectlyAndThroughAnOpaqueRelay() = nativeTest {
        journalPeer(audit = true).use { native ->
            val seeded = native.control("audit-seed")
            assertTrue(seeded.head > 8u)
            val record = enrollment(native)
            for (throughRelay in listOf(false, true)) {
                AuditRound(record).use { round ->
                    val queries = drainAudit(native, round, throughRelay)
                    val state = round.sync.state.value
                    assertEquals(AuditSyncPhase.COMPLETE, state.phase)
                    assertEquals(round.clock(), state.lastCompletedAt)
                    val epoch = state.history.epochs.single()
                    assertEquals((1uL..seeded.head).toList(), epoch.records.map { it.sequence })
                    assertTrue(epoch.gaps.isEmpty())
                    assertEquals(seeded.head, epoch.highestObservedHead)
                    assertTrue(round.storage.writes > 2)
                    assertTrue(assertNotNull(round.storage.ciphertext).isNotEmpty())
                    assertEquals(round.storage.writes, queries)
                }
                assertEquals(seeded, native.control())
            }
        }
    }

    @Test
    fun auditFullyPrunedNativeJournalPreservesItsExplicitRetentionGap() = nativeTest {
        journalPeer(audit = true).use { native ->
            val seeded = native.control("audit-seed")
            val pruned = native.control("audit-prune")
            assertEquals(seeded.head, pruned.head)
            AuditRound(enrollment(native)).use { round ->
                drainAudit(native, round)
                val state = round.sync.state.value
                assertEquals(AuditSyncPhase.COMPLETE, state.phase)
                assertNotNull(state.lastCompletedAt)
                val epoch = state.history.epochs.single()
                assertEquals(seeded.head, epoch.highestRetainedAfter)
                assertTrue(epoch.records.isEmpty())
                assertEquals(
                    listOf(AuditHistoryGap(0u, seeded.head, belowRetentionBoundary = true)),
                    epoch.gaps,
                )
            }
        }
    }

    @Test
    fun auditWrongEnrolledRootCannotWriteEvidenceFromAValidNativeTlsPeer() = nativeTest {
        journalPeer(audit = true).use { native ->
            AuditRound(enrollment(native, authority = point(otherPhone.keyPair))).use { round ->
                val query = assertIs<AuditHistoryQuery>(round.sync.next())
                val reply =
                    audit(native, round) { assertIs<PhoneAuditResult.Unverified>(exchange(query)) }
                val rejection =
                    assertFailsWith<AuditPageException> {
                        reply.acceptInto(round.sync, round.record)
                    }
                assertEquals(AuditPageRejection.INVALID_SIGNATURE, rejection.reason)
                assertEquals(AuditSyncFailure.INVALID_RESPONSE, round.sync.state.value.failure)
                assertNoAuditEvidence(round)
            }
        }
    }

    @Test
    fun auditUnsupportedRootCannotCompleteOrReplaceEvidence() = nativeTest {
        journalPeer(audit = true, supported = false).use { native ->
            openChannel(native).joined { assertEnrollment(it, EnrolledChannelPurpose.APPROVALS) }
            AuditRound(enrollment(native)).use { round ->
                val query = assertIs<AuditHistoryQuery>(round.sync.next())
                assertFailsWith<IOException> { audit(native, round) { exchange(query) } }
                round.sync.transportFailed(query)
                assertEquals(AuditSyncFailure.TRANSPORT, round.sync.state.value.failure)
                assertNoAuditEvidence(round)
            }
        }
    }

    @Test
    fun auditRevokedEnrollmentCannotFetchTheNextPageOrEraseEarlierEvidence() = nativeTest {
        journalPeer(audit = true).use { native ->
            native.control("audit-seed")
            AuditRound(enrollment(native)).use { round ->
                val discovery = assertIs<AuditHistoryQuery>(round.sync.next())
                val reply =
                    audit(native, round) {
                        assertIs<PhoneAuditResult.Unverified>(exchange(discovery))
                    }
                reply.acceptInto(round.sync, round.record)
                val before = round.sync.state.value.history.proofs.single()
                assertEquals(1, round.storage.writes)
                assertEquals(AuditEvidenceKind.HISTORY_STATUS, before.kind)
                val page = assertIs<AuditPageQuery>(round.sync.next())
                native.control("audit-revoke")
                assertFailsWith<IOException> { audit(native, round) { exchange(page) } }
                round.sync.transportFailed(page)
                val state = round.sync.state.value
                assertEquals(AuditSyncPhase.FAILED, state.phase)
                assertEquals(AuditSyncFailure.TRANSPORT, state.failure)
                assertEquals(1, round.storage.writes)
                val after = state.history.proofs.single()
                assertEquals(before.canonicalBody, after.canonicalBody)
                assertEquals(before.signature, after.signature)
                assertNull(state.lastCompletedAt)
            }
        }
    }

    @Test
    fun auditQueryExpiryAfterNativeReplyCannotAdvanceTheCache() = nativeTest {
        journalPeer(audit = true).use { native ->
            AuditRound(enrollment(native)).use { round ->
                val query = assertIs<AuditHistoryQuery>(round.sync.next())
                val reply =
                    audit(native, round) { assertIs<PhoneAuditResult.Unverified>(exchange(query)) }
                round.now += 5_000u
                val rejection =
                    assertFailsWith<AuditPageException> {
                        reply.acceptInto(round.sync, round.record)
                    }
                assertEquals(AuditPageRejection.EXPIRED_QUERY, rejection.reason)
                assertNoAuditEvidence(round)
            }
        }
    }

    @Test
    fun auditControllerClosureJoinsTheNativeTransportWithoutAHistoryReply() = nativeTest {
        journalPeer(audit = true).use { native ->
            AuditRound(enrollment(native)).use { round ->
                val query = assertIs<AuditHistoryQuery>(round.sync.next())
                audit(native, round) {
                    native.stop()
                    assertFailsWith<IOException> { exchange(query) }
                }
                round.sync.transportFailed(query)
                assertEquals(AuditSyncFailure.TRANSPORT, round.sync.state.value.failure)
                assertNoAuditEvidence(round)
            }
        }
    }

    private fun journalPeer(audit: Boolean = false, supported: Boolean = true) =
        peer(
            phone,
            (if (audit) "audit" else "routing") to JsonPrimitive(true),
            (if (audit) "auditSupported" else "routingSupported") to JsonPrimitive(supported),
            "maximumPayloadBytes" to JsonPrimitive(1024),
            "decisionPublicKey" to JsonPrimitive(encode(point(decision))),
            "biometricPublicKey" to JsonPrimitive(encode(point(biometric))),
        )

    private fun enrollment(
        native: NativePeer,
        authority: ByteArray = checkNotNull(native.authorityPublicKey),
    ): StoredPhoneEnrollment {
        fun reference(role: EnrollmentKeyRole, value: Int, bytes: ByteArray) =
            EnrollmentKeyReference(
                role,
                id(value),
                "remozio.${role.aliasPart}.v1.${"%02x".format(value).repeat(16)}",
                bytes,
            )
        return StoredPhoneEnrollment(
            PhoneEnrollment(
                id(18),
                id(1),
                id(2),
                id(3),
                id(4),
                "Native TLS fixture",
                authority,
                mac.certificate.publicKey.encoded,
                reference(EnrollmentKeyRole.TRANSPORT, 5, phone.certificate.publicKey.encoded),
                reference(EnrollmentKeyRole.DECISION, 6, point(decision)),
                reference(EnrollmentKeyRole.BIOMETRIC, 7, point(biometric)),
                id(5, 32),
                null,
            ),
            EnrollmentPhase.ACTIVE,
        )
    }

    private fun assertRouting(
        result: PhoneRoutingResult.Verified,
        outcome: RoutingStatusOutcome,
        mode: RoutingStatusMode,
        revision: ULong,
        applied: ULong? = null,
    ) {
        assertEquals(enrolledScope(), result.response.scope)
        assertEquals(outcome, result.response.outcome)
        assertEquals(mode, result.response.state.mode)
        assertEquals(revision, result.response.state.revision)
        assertEquals(applied, result.response.appliedRevision)
    }

    private suspend fun CoroutineScope.signedChallenge(
        native: NativePeer,
        record: StoredPhoneEnrollment,
    ): Pair<PhoneRoutingChallenge, ByteArray> {
        val result =
            assertIs<PhoneRoutingResult.Verified>(routing(native, record) { challenge(1u) })
        assertRouting(result, RoutingStatusOutcome.CHALLENGE, RoutingStatusMode.PRESENT, 1u)
        val challenge = assertNotNull(result.challenge)
        return challenge to challenge.sign(record.enrollment) { sign(decision, it) }
    }

    private suspend fun <T> CoroutineScope.routing(
        native: NativePeer,
        record: StoredPhoneEnrollment,
        relay: WebSocketTLSRelay? = null,
        clock: () -> Long = { 1_000_000L },
        block: suspend PhoneRoutingChannel.() -> T,
    ): T =
        openChannel(
                native,
                EnrolledChannelPurpose.ROUTING,
                relay = relay,
                maximumPayload = PhoneRoutingFrame.MAXIMUM_BYTES,
            )
            .joined { channel ->
                val wire =
                    PhoneRoutingChannel.bind(
                        record,
                        channel,
                        clock,
                        timeoutMillis = IO_WAIT,
                    )
                try {
                    wire.block()
                } finally {
                    withContext(NonCancellable) { withTimeout(IO_WAIT) { wire.closeAndJoin() } }
                }
            }

    private suspend fun <T> CoroutineScope.audit(
        native: NativePeer,
        round: AuditRound,
        relay: WebSocketTLSRelay? = null,
        block: suspend PhoneAuditChannel.() -> T,
    ): T =
        openChannel(
                native,
                EnrolledChannelPurpose.AUDIT,
                relay = relay,
                auditVersions = setOf(1uL),
                maximumPayload = PhoneAuditFrame.MAXIMUM_BYTES,
            )
            .joined { channel ->
                assertEquals(setOf(1uL), channel.localAuditVersions)
                val wire =
                    PhoneAuditChannel.bind(
                        round.record,
                        channel,
                        round::clock,
                        timeoutMillis = IO_WAIT,
                    )
                try {
                    wire.block()
                } finally {
                    withContext(NonCancellable) { withTimeout(IO_WAIT) { wire.closeAndJoin() } }
                }
            }

    private suspend fun CoroutineScope.drainAudit(
        native: NativePeer,
        round: AuditRound,
        throughRelay: Boolean = false,
    ): Int {
        var count = 0
        while (true) {
            if (round.sync.state.value.phase == AuditSyncPhase.PAUSED) round.sync.resume()
            val query = round.sync.next() ?: return count
            val relay = if (throughRelay) platformRelay(native) else null
            relay.use {
                val reply =
                    audit(native, round, relay) {
                        assertIs<PhoneAuditResult.Unverified>(exchange(query))
                    }
                assertSame(query, reply.query)
                reply.acceptInto(round.sync, round.record)
                if (relay != null) {
                    relay.assertAccessHeaders()
                    val capture = relay.capture()
                    assertOpaque(capture, marker = "dev.remozio.phone.audit".toByteArray())
                    assertOpaque(capture, marker = "dev.remozio.audit".toByteArray())
                }
                count++
            }
        }
    }

    private fun assertNoAuditEvidence(round: AuditRound) {
        assertEquals(0, round.storage.writes)
        assertNull(round.storage.ciphertext)
        assertTrue(round.sync.state.value.history.proofs.isEmpty())
        assertNull(round.sync.state.value.lastCompletedAt)
    }

    private class AuditRound(val record: StoredPhoneEnrollment) : AutoCloseable {
        val storage = CiphertextStorage()
        var now = 100uL

        fun clock() = ElapsedInstant(1, now)

        private val bound = CborLimits(65_536, 16, 8192)
        private val key =
            javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        private val cache =
            EncryptedAuditCache.open(
                storage,
                AuditArchiveCipher(key, bound.maxBytes),
                AuditCacheBinding(id(1), id(2), record.enrollment.authorityPublicKey.copyBytes()),
                AuditPageLimits(bound, bound, bound, 8, bound, bound),
                AuditEvidenceLimits(64, 1_000_000, 128, 16),
                bound,
            )
        val sync =
            AuditSyncSession(cache, responseBudget = 2, queryLifetimeMs = 5_000u, clock = ::clock)
                .apply { start() }

        override fun close() = sync.close()
    }

    private class CiphertextStorage : AuditCiphertextStorage {
        var ciphertext: ByteArray? = null
            private set

        var writes = 0
            private set

        private var closed = false

        override fun read(maximumBytes: Int): ByteArray? =
            ciphertext?.copyOf()?.also { require(it.size <= maximumBytes) }

        override fun replace(ciphertext: ByteArray) {
            check(!closed)
            this.ciphertext = ciphertext.copyOf()
            writes++
        }

        override fun close() {
            closed = true
        }
    }

    private fun peer(
        identity: HeldCertificate = phone,
        vararg setup: Pair<String, JsonElement>,
    ): NativePeer {
        val evidenceProperty =
            when {
                testName.methodName.startsWith("routing") -> "remozio.test.routingEvidence"
                testName.methodName.startsWith("audit") -> "remozio.test.auditTransportEvidence"
                else -> null
            }
        return NativePeer(
            mac,
            identity,
            setup.toList(),
            evidenceProperty?.let(System::getProperty),
            testName.methodName,
        )
    }

    private fun commandCapture(): ByteArray =
        Files.readAllBytes(Path.of(checkNotNull(System.getProperty("remozio.test.commandCapture"))))

    private fun commandPeer(repairNotices: Boolean = false) =
        negotiatedPeer(
            "commandCapture" to JsonPrimitive(encode(commandCapture())),
            "decisionPublicKey" to JsonPrimitive(encode(point(decision))),
            "biometricPublicKey" to JsonPrimitive(encode(point(biometric))),
            "repairNotices" to JsonPrimitive(repairNotices),
        )

    private fun negotiatedPeer(vararg setup: Pair<String, JsonElement>) =
        peer(phone, "negotiate" to JsonPrimitive(true), *setup)

    private fun engine(
        identity: HeldCertificate = phone,
        server: HeldCertificate = mac,
        alpn: String = EXPERIMENT_ALPN,
        handshakeBudget: Int = 65_536,
    ) =
        PinnedTLSClient(
            enrollmentKeys(identity),
            server.certificate.publicKey.encoded,
            alpn,
            handshakeBudget,
        )

    private fun enrollmentKeys(identity: HeldCertificate): Array<KeyManager> =
        arrayOf(
            ClientTLSKeyManager(identity.keyPair.private, arrayOf(identity.certificate))
                .also(ownedKeyManagers::add),
        )

    private fun socket(
        port: Int,
        identity: HeldCertificate? = phone,
        server: HeldCertificate = mac,
        version: String = "TLSv1.3",
        alpn: String = EXPERIMENT_ALPN,
    ): SSLSocket {
        val serverPin = server.certificate.encoded
        val trust =
            object : X509TrustManager {
                override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

                override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                    throw CertificateException("Client fixture trusts only servers")
                }

                override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                    if (
                        chain.isEmpty() || !MessageDigest.isEqual(serverPin, chain.first().encoded)
                    ) {
                        throw CertificateException("Unexpected Mac identity")
                    }
                    chain.first().checkValidity()
                }
            }
        val context = SSLContext.getInstance("TLS")
        context.init(identity?.let(::keys) ?: emptyArray(), arrayOf<TrustManager>(trust), null)
        return (context.socketFactory.createSocket(loopback, port) as SSLSocket).apply {
            bounded()
            enabledProtocols = arrayOf(version)
            sslParameters = sslParameters.apply { applicationProtocols = arrayOf(alpn) }
        }
    }

    private fun readFrame(socket: SSLSocket): ByteArray? {
        val input = DataInputStream(socket.inputStream)
        val first = input.read()
        if (first < 0) return null
        val size = (first shl 24) or (input.readUnsignedByte() shl 16) or input.readUnsignedShort()
        assertTrue(size in 0..65_536, "Unexpected echo size")
        return ByteArray(size).also(input::readFully)
    }

    private fun exchange(socket: SSLSocket, payload: ByteArray): ByteArray? {
        DataOutputStream(socket.outputStream).apply {
            writeInt(payload.size)
            write(payload)
            flush()
        }
        return readFrame(socket)
    }

    private fun noEcho(block: () -> ByteArray?) {
        try {
            assertNull(block())
        } catch (failure: IOException) {
            assertFalse(
                failure is SocketTimeoutException,
                "No reply arrived before the socket deadline",
            )
        }
    }

    private suspend fun TLSRecordSession.exchange(payload: ByteArray): ByteArray {
        val request = frame(payload)
        for (offset in request.indices step CHUNK_BYTES) {
            send(request.copyOfRange(offset, minOf(request.size, offset + CHUNK_BYTES)))
        }
        val reply = ByteArrayOutputStream()
        while (reply.size() < request.size) {
            reply.write(assertNotNull(receive(), "Native peer closed before completing the frame"))
            assertTrue(reply.size() <= request.size, "Native peer exceeded the expected frame")
        }
        return decodedFrame(reply.toByteArray(), payload.size)
    }

    private class EngineSocket(
        private val socket: Socket,
        private val tls: PinnedTLSClient,
        readLimit: Int,
    ) {
        private val buffer = ByteArray(readLimit)
        val plaintext = ByteArrayOutputStream()

        fun handshake() {
            deliver(tls.start(), expectPlaintext = false)
            while (tls.state() == TLSClientState.HANDSHAKING) read(expectPlaintext = false)
            if (tls.state() != TLSClientState.OPEN)
                throw SSLException("Native peer closed during handshake")
        }

        fun exchange(payload: ByteArray): ByteArray {
            val request = frame(payload)
            var sent = 0
            while (sent < request.size) {
                val batch =
                    tls.send(request.copyOfRange(sent, minOf(sent + CHUNK_BYTES, request.size)))
                sent += batch.consumedPlaintextBytes
                deliver(batch, expectPlaintext = true)
                if (batch.consumedPlaintextBytes == 0) read(expectPlaintext = true)
            }
            while (plaintext.size() < request.size) read(expectPlaintext = true)
            return decodedFrame(plaintext.toByteArray(), payload.size)
        }

        private fun read(expectPlaintext: Boolean) {
            val count =
                try {
                    socket.inputStream.read(buffer)
                } catch (failure: SocketTimeoutException) {
                    throw failure
                } catch (_: IOException) {
                    tls.endOfInput()
                    throw SSLException("Native peer terminated the TLS record stream")
                }
            if (count < 0) {
                tls.endOfInput()
                throw SSLException("Native peer terminated the TLS record stream")
            }
            deliver(tls.receive(buffer.copyOf(count)), expectPlaintext)
            if (tls.state() == TLSClientState.PEER_CLOSED && plaintext.size() == 0) {
                throw SSLException("Native peer closed without a reply")
            }
        }

        private fun deliver(batch: TLSClientProgress, expectPlaintext: Boolean) {
            if (!expectPlaintext)
                assertTrue(batch.plaintext.isEmpty(), "Handshake produced plaintext")
            socket.outputStream.apply {
                batch.encrypted.forEach { write(it.copyBytes()) }
                flush()
            }
            batch.plaintext.forEach { plaintext.write(it.copyBytes()) }
        }
    }

    private class TcpRelay(upstreamPort: Int) : AutoCloseable {
        private val listener = ServerSocket(0, 1, loopback)
        private val workers = Executors.newFixedThreadPool(2)
        private val sockets = CopyOnWriteArrayList<Socket>()
        private val capture = ByteArrayOutputStream()
        private val closing = AtomicBoolean(false)
        val port: Int
            get() = listener.localPort

        val tamper = AtomicBoolean(false)
        val changed = AtomicBoolean(false)

        init {
            workers.submit {
                try {
                    val client = listener.accept()
                    val upstream = Socket()
                    sockets += client
                    sockets += upstream
                    if (closing.get()) return@submit
                    upstream.connect(endpoint(upstreamPort), IO_WAIT.toInt())
                    workers.submit { forward(upstream, client, 127, mayTamper = false) }
                    forward(client, upstream, 97, mayTamper = true)
                } catch (_: IOException) {
                    sockets.forEach { runCatching { it.close() } }
                }
            }
        }

        private fun forward(
            source: Socket,
            target: Socket,
            fragmentBytes: Int,
            mayTamper: Boolean,
        ) {
            try {
                val buffer = ByteArray(4096)
                while (true) {
                    val size = source.inputStream.read(buffer)
                    if (size == -1) {
                        target.shutdownOutput()
                        break
                    }
                    if (mayTamper && tamper.compareAndSet(true, false)) {
                        buffer[size - 1] = (buffer[size - 1].toInt() xor 1).toByte()
                        changed.set(true)
                    }
                    synchronized(capture) {
                        check(capture.size() + size <= 1_048_576)
                        capture.write(buffer, 0, size)
                    }
                    for (offset in 0 until size step fragmentBytes) {
                        target.outputStream.write(
                            buffer,
                            offset,
                            minOf(fragmentBytes, size - offset),
                        )
                    }
                    target.outputStream.flush()
                }
            } catch (_: IOException) {
                sockets.forEach { runCatching { it.close() } }
            }
        }

        fun capture(): ByteArray = synchronized(capture) { capture.toByteArray() }

        override fun close() {
            closing.set(true)
            listener.close()
            sockets.forEach { runCatching { it.close() } }
            workers.shutdownNow()
            assertTrue(
                workers.awaitTermination(IO_WAIT, TimeUnit.MILLISECONDS),
                "TCP relay workers did not stop",
            )
            sockets.forEach { runCatching { it.close() } }
        }
    }

    private class NativePeer(
        mac: HeldCertificate,
        phone: HeldCertificate,
        setup: List<Pair<String, JsonElement>>,
        private val evidence: String?,
        private val name: String,
    ) : AutoCloseable {
        private val directory =
            Files.createTempDirectory("remozio-native-tls-", fileMode("rwx------"))
        private val log = directory.resolve("peer.log")
        private val reader = Executors.newSingleThreadExecutor()
        private var child: Process? = null
        private val process: Process
            get() = checkNotNull(child)

        private val controller
            get() = process.outputStream

        private lateinit var output: java.io.BufferedReader
        private var stopped = false
        val port: Int
        val authorityPublicKey: ByteArray?
        private val evidenceName = "$name-${directory.fileName}.log"

        init {
            try {
                val identity =
                    Files.createFile(directory.resolve("identity.p12"), fileMode("rw-------"))
                val password = "synthetic-only".toCharArray()
                val store =
                    KeyStore.getInstance("PKCS12").apply {
                        load(null, password)
                        setKeyEntry(
                            "fixture",
                            mac.keyPair.private,
                            password,
                            arrayOf(mac.certificate),
                        )
                    }
                Files.newOutputStream(identity).use { store.store(it, password) }
                child =
                    ProcessBuilder(
                            checkNotNull(System.getProperty("remozio.test.tlsPeer")),
                            identity.toString(),
                        )
                        .redirectError(log.toFile())
                        .start()
                output = process.inputStream.bufferedReader()
                write(
                    buildJsonObject {
                        put("peerPublicKey", encode(phone.certificate.publicKey.encoded))
                        setup.forEach { (key, value) -> put(key, value) }
                    },
                )
                val ready = read()
                port = ready.getValue("port").jsonPrimitive.int
                assertTrue(port in 1..65_535)
                authorityPublicKey =
                    ready["authorityPublicKey"]
                        ?.jsonPrimitive
                        ?.content
                        ?.let(Base64.getDecoder()::decode)
            } catch (failure: Throwable) {
                try {
                    close()
                } catch (cleanup: Throwable) {
                    failure.addSuppressed(cleanup)
                }
                throw failure
            }
        }

        private fun write(message: JsonObject) {
            controller.write((message.toString() + "\n").toByteArray())
            controller.flush()
        }

        private fun read(): JsonObject {
            val line =
                reader.submit<String?> { output.readLine() }.get(READY_WAIT, TimeUnit.MILLISECONDS)
            return Json.parseToJsonElement(
                    checkNotNull(line) { "Native peer closed its response pipe" },
                )
                .jsonObject
        }

        fun controllerResponse(command: String): JsonObject {
            write(buildJsonObject { put("command", command) })
            return read()
        }

        fun control(command: String = "snapshot"): JournalStatus {
            val response = controllerResponse(command)
            return JournalStatus(
                response.getValue("revision").jsonPrimitive.content.toULong(),
                response.getValue("routingEvents").jsonPrimitive.int,
                response.getValue("head").jsonPrimitive.content.toULong(),
            )
        }

        fun closeListener() {
            controller.write('s'.code)
            controller.flush()
        }

        fun stop() {
            if (stopped) return
            controller.close()
            val exited = process.waitFor(IO_WAIT, TimeUnit.MILLISECONDS)
            if (!exited) {
                process.destroyForcibly()
                process.waitFor(IO_WAIT, TimeUnit.MILLISECONDS)
            }
            stopped = true
            assertTrue(exited, "Native peer did not exit after controller EOF")
            assertEquals(0, process.exitValue(), "Native peer exit status")
        }

        override fun close() {
            try {
                if (child != null) stop()
            } finally {
                try {
                    if (child?.isAlive == true) {
                        process.destroyForcibly()
                        check(process.waitFor(IO_WAIT, TimeUnit.MILLISECONDS))
                    }
                    reader.shutdownNow()
                    if (::output.isInitialized) output.close()
                    check(reader.awaitTermination(IO_WAIT, TimeUnit.MILLISECONDS)) {
                        "Native controller reader did not stop"
                    }
                } finally {
                    try {
                        if (evidence != null && Files.exists(log)) {
                            val target =
                                Files.createDirectories(Path.of(evidence)).resolve(evidenceName)
                            val bytes =
                                Files.newInputStream(log).use {
                                    it.readNBytes(MAX_PEER_LOG_BYTES + 1)
                                }
                            check(bytes.size <= MAX_PEER_LOG_BYTES) {
                                "Native peer log exceeded its evidence limit"
                            }
                            Files.write(target, bytes)
                        }
                    } finally {
                        check(directory.toFile().deleteRecursively()) {
                            "Native fixture directory could not be removed"
                        }
                    }
                }
            }
        }
    }

    private data class JournalStatus(val revision: ULong, val routingEvents: Int, val head: ULong)

    private companion object {
        const val IO_WAIT = 5_000L
        const val READY_WAIT = 10_000L
        const val CHUNK_BYTES = 32_768
        const val MAX_PEER_LOG_BYTES = 1_048_576
        const val EXPERIMENT_ALPN = "remozio-experiment/1"
        const val WRONG_ALPN = "synthetic-unrelated/1"
        const val ACCESS_ID = "synthetic-client-id"
        const val ACCESS_SECRET = "synthetic-client-secret"
        val loopback: InetAddress = InetAddress.getByName("127.0.0.1")
        val phone: HeldCertificate by lazy { certificate("phone") }
        val mac: HeldCertificate by lazy { certificate("mac") }
        val decision: KeyPair by lazy { certificate("decision").keyPair }
        val biometric: KeyPair by lazy { certificate("biometric").keyPair }
        val otherPhone: HeldCertificate by lazy { certificate("second-phone") }
        const val TOKEN_MARKER = "synthetic-provider-token-opaque-marker"

        fun id(n: Int, bytes: Int = 16) = ByteArray(bytes) { n.toByte() }

        fun enrolledScope(phoneID: Int = 3) = ChannelScope(id(1), id(2), id(phoneID), id(4))

        fun maximumToken() =
            PhonePushTokenOffer(
                TOKEN_MARKER.padEnd(4096, 'z'),
                "synthetic",
                "123",
                "dev.remozio.fixture",
            )

        fun point(key: KeyPair): ByteArray {
            val point = (key.public as ECPublicKey).w
            fun scalar(n: java.math.BigInteger): ByteArray {
                val unsigned = n.toByteArray().takeLast(32).toByteArray()
                return ByteArray(32 - unsigned.size) + unsigned
            }
            return byteArrayOf(4) + scalar(point.affineX) + scalar(point.affineY)
        }

        fun sign(key: KeyPair, input: ByteArray): ByteArray =
            Signature.getInstance("SHA256withECDSAinP1363Format").run {
                initSign(key.private)
                update(input)
                sign()
            }

        val MARKER = "disposable native TLS payload marker".toByteArray()

        fun certificate(name: String, from: Long? = null, until: Long? = null): HeldCertificate =
            HeldCertificate.Builder()
                .ecdsa256()
                .commonName("remozio-synthetic-$name")
                .apply {
                    if (from != null && until != null) validityInterval(from, until)
                }
                .build()

        fun keys(identity: HeldCertificate): Array<KeyManager> =
            arrayOf(HandshakeCertificates.Builder().heldCertificate(identity).build().keyManager)

        fun endpoint(port: Int) = InetSocketAddress(loopback, port)

        fun <T : Socket> T.bounded(): T = apply {
            soTimeout = IO_WAIT.toInt()
            tcpNoDelay = true
        }

        fun fileMode(permissions: String) =
            PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString(permissions))

        fun encode(bytes: ByteArray): String = Base64.getEncoder().encodeToString(bytes)

        fun frame(payload: ByteArray): ByteArray =
            ByteBuffer.allocate(4 + payload.size).putInt(payload.size).put(payload).array()

        fun largePayload(): ByteArray =
            ByteArray(60_000) { (it % 239).toByte() }.apply { MARKER.copyInto(this, 200) }

        fun decodedFrame(bytes: ByteArray, expectedSize: Int): ByteArray {
            assertEquals(4 + expectedSize, bytes.size)
            val buffer = ByteBuffer.wrap(bytes)
            assertEquals(expectedSize, buffer.int)
            return ByteArray(expectedSize).also { buffer.get(it) }
        }

        fun assertOpaque(capture: ByteArray, minimum: Int = 0, marker: ByteArray = MARKER) {
            assertTrue(capture.size > minimum, "Relay captured too little ciphertext")
            assertFalse(
                capture
                    .toString(Charsets.ISO_8859_1)
                    .contains(marker.toString(Charsets.ISO_8859_1)),
                "Relay captured an end-to-end plaintext marker",
            )
        }

        fun nativeTest(block: suspend CoroutineScope.() -> Unit): Unit = runBlocking {
            withTimeout(20_000, block)
        }

        suspend fun <T> TLSRecordSession.joined(block: suspend (TLSRecordSession) -> T): T =
            try {
                block(this)
            } finally {
                withContext(NonCancellable) { withTimeout(IO_WAIT) { closeAndJoin() } }
            }

        fun platformRelay(native: NativePeer) =
            WebSocketTLSRelay(native.port, bridgeClient = false, connectorMode = true)

        suspend fun WebSocketTLSRelay.connect(parent: CoroutineScope): EncryptedRecordTransport =
            connector.connect(
                parent,
                endpoint,
                RelayAccessCredential(endpoint, ACCESS_ID, ACCESS_SECRET),
                timeoutMillis = IO_WAIT,
                maximumMessageBytes = 311,
            )

        fun WebSocketTLSRelay.assertAccessHeaders() {
            val headers = connectorRequest().headers
            assertEquals(ACCESS_ID, headers["CF-Access-Client-Id"])
            assertEquals(ACCESS_SECRET, headers["CF-Access-Client-Secret"])
            assertEquals(WebSocketUpgrade.PROTOCOL, headers["Sec-WebSocket-Protocol"])
        }
    }
}
