package dev.remozio.phone.transport

import dev.remozio.protocol.ChannelOffer
import dev.remozio.protocol.ChannelRole
import dev.remozio.protocol.ChannelScope
import dev.remozio.protocol.PairingRecoveryFrame
import dev.remozio.protocol.PairingRecoveryQuery
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.SocketException
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.junit.AfterClass
import org.junit.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RelayConnectorTest {
    private fun endpoint(host: String = "localhost", port: Int = server.port) = RelayEndpoint(host, port, "/remozio/approval")
    private fun credential(endpoint: RelayEndpoint = endpoint()) =
        RelayAccessCredential(endpoint, "synthetic-client-id", "synthetic-client-secret")

    @Test fun authenticatesThenSendsScopedCredentialsAndBinaryRecords(): Unit = runBlocking {
        val echoed = ByteArray(32_768) { (it * 31).toByte() }
        val opened = CompletableDeferred<Unit>()
        val serverReceived = CompletableFuture<ByteArray>()
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                opened.complete(Unit)
            }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                serverReceived.complete(bytes.toByteArray())
                webSocket.send(bytes)
            }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(code, reason)
            }
        }
        val before = server.requestCount
        server.enqueue(
            MockResponse.Builder()
                .webSocketUpgrade(listener)
                .addHeader("Sec-WebSocket-Protocol", WebSocketUpgrade.PROTOCOL)
                .build()
        )
        val carrier = connector.connect(this, credential())
        try {
            withTimeout(5_000) { opened.await() }
            carrier.send(echoed)
            assertContentEquals(echoed, serverReceived.get(5, TimeUnit.SECONDS))
            assertContentEquals(echoed, withTimeout(5_000) { carrier.receive() })
        } finally {
            carrier.close()
            carrier.awaitClosed()
        }
        val request = server.takeRequest(5, TimeUnit.SECONDS)!!
        assertEquals(before + 1, server.requestCount)
        assertEquals("/remozio/approval", request.target)
        assertEquals(WebSocketUpgrade.PROTOCOL, request.headers["Sec-WebSocket-Protocol"])
        assertEquals("synthetic-client-id", request.headers["CF-Access-Client-Id"])
        assertEquals("synthetic-client-secret", request.headers["CF-Access-Client-Secret"])
    }

    @Test fun changedPredecessorStopsUpgradeBeforeCredentialHeaders(): Unit = runBlocking {
        val before = server.requestCount
        val lease = PairingRecoveryRelayLease()
        var checked = false
        assertFailsWith<IOException> {
            connector.connectRecovery(this, credential(), lease) {
                checked = true
                throw IOException("Predecessor changed")
            }
        }
        assertTrue(checked)
        assertEquals(before, server.requestCount)
    }

    @Test fun revocationAfterAuthorizationClosesSocketBeforeUpgradeWrites(): Unit = runBlocking {
        val before = server.requestCount
        val lease = PairingRecoveryRelayLease()
        val authorized = CompletableDeferred<Unit>()
        val proceed = CompletableDeferred<Unit>()
        val attempt = async {
            assertFailsWith<IOException> {
                connector.connectRecovery(this, credential(), lease) {
                    authorized.complete(Unit)
                    proceed.await()
                }
            }
        }
        withTimeout(5_000) { authorized.await() }
        lease.close()
        proceed.complete(Unit)
        withTimeout(5_000) { attempt.await() }
        assertEquals(before, server.requestCount)
    }

    @Test fun revocationDuringRecoveryLookupClosesOpenRelayAndYieldsNoReply(): Unit = runBlocking {
        val parent = SupervisorJob()
        val scope = CoroutineScope(parent)
        val lease = PairingRecoveryRelayLease()
        val peerReadLookup = CompletableDeferred<Unit>()
        val peerSawEof = CompletableDeferred<Unit>()
        val listener = object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                peerReadLookup.complete(Unit)
            }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                peerSawEof.complete(Unit)
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                peerSawEof.complete(Unit)
            }
        }
        val before = server.requestCount
        server.enqueue(
            MockResponse.Builder()
                .webSocketUpgrade(listener)
                .addHeader("Sec-WebSocket-Protocol", WebSocketUpgrade.PROTOCOL)
                .build()
        )
        val carrier = connector.connectRecovery(scope, credential(), lease) {}
        val channelScope = ChannelScope(ByteArray(16) { 1 }, ByteArray(16) { 2 }, ByteArray(16) { 3 }, ByteArray(16) { 4 })
        val query = PairingRecoveryQuery(
            ByteArray(16) { 6 },
            ByteArray(32) { 7 },
            channelScope,
        )
        var signCalled = false
        val exchangeJob = async {
            try {
                PairingRecoveryChannel.exchange(
                    query = query,
                    exporter = ByteArray(32) { 10 },
                    send = carrier::send,
                    receive = carrier::receive,
                    sign = { _, _, _ -> signCalled = true; ByteArray(64) },
                    requireCurrent = { if (!lease.isCurrent()) throw IOException("Lease revoked") },
                )
            } catch (_: IOException) {
                null
            }
        }
        withTimeout(5_000) { peerReadLookup.await() }
        lease.close()
        assertNull(withTimeout(5_000) { exchangeJob.await() })
        withTimeout(5_000) { peerSawEof.await() }
        carrier.close()
        carrier.awaitClosed()
        assertEquals(false, signCalled)
        assertTrue(parent.isActive)
        assertEquals(before + 1, server.requestCount)
        server.takeRequest(5, TimeUnit.SECONDS)
        parent.cancelAndJoin()
    }

    @Test fun drainsQueuedRecordsBeforeNormalPeerClose(): Unit = runBlocking {
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                webSocket.send(byteArrayOf(1, 2, 3).toByteString())
                webSocket.send(byteArrayOf(4, 5).toByteString())
                webSocket.close(1000, "done")
            }
        }
        val before = server.requestCount
        server.enqueue(
            MockResponse.Builder()
                .webSocketUpgrade(listener)
                .addHeader("Sec-WebSocket-Protocol", WebSocketUpgrade.PROTOCOL)
                .build()
        )
        val carrier = connector.connect(this, credential())
        try {
            assertContentEquals(byteArrayOf(1, 2, 3), withTimeout(5_000) { carrier.receive() })
            assertContentEquals(byteArrayOf(4, 5), withTimeout(5_000) { carrier.receive() })
            assertNull(withTimeout(5_000) { carrier.receive() })
        } finally {
            carrier.close()
            carrier.awaitClosed()
        }
        assertEquals(before + 1, server.requestCount)
        server.takeRequest(5, TimeUnit.SECONDS)
    }

    @Test fun rejectsUntrustedCertificateAndWrongHostnameBeforeHttp(): Unit = runBlocking {
        val untrustedServer = MockWebServer().apply {
            useHttps(untrustedServerCertificates.sslSocketFactory())
            start(InetAddress.getByName("127.0.0.1"), 0)
        }
        val wrongHostServer = MockWebServer().apply {
            useHttps(wrongHostServerCertificates.sslSocketFactory())
            start(InetAddress.getByName("127.0.0.1"), 0)
        }
        val wrongHostClient = RelayConnector(
            HandshakeCertificates.Builder().addTrustedCertificate(wrongHostCertificate.certificate).build().sslSocketFactory()
        )
        try {
            assertFailsWith<IOException> {
                connector.connect(this, credential(endpoint("localhost", untrustedServer.port)))
            }
            assertEquals(0, untrustedServer.requestCount)

            assertFailsWith<IOException> {
                wrongHostClient.connect(this, credential(endpoint("localhost", wrongHostServer.port)))
            }
            assertEquals(0, wrongHostServer.requestCount)
        } finally {
            untrustedServer.close()
            wrongHostServer.close()
        }
    }

    @Test fun rejectsRedirectWithoutSendingCredentialsToAnotherEndpoint(): Unit = runBlocking {
        val target = MockWebServer().apply {
            useHttps(serverCertificates.sslSocketFactory())
            start(InetAddress.getByName("127.0.0.1"), 0)
        }
        try {
            val before = server.requestCount
            server.enqueue(
                MockResponse.Builder()
                    .code(302)
                    .addHeader("Location", "https://localhost:${target.port}/remozio/approval")
                    .build()
            )
            assertFailsWith<IOException> { connector.connect(this, credential()) }
            assertEquals(before + 1, server.requestCount)
            assertEquals(0, target.requestCount)
            server.takeRequest(5, TimeUnit.SECONDS)
        } finally {
            target.close()
        }
    }

    @Test fun parentCancellationReleasesAnIdleConnection(): Unit = runBlocking {
        val opened = CompletableDeferred<Unit>()
        val before = server.requestCount
        server.enqueue(
            MockResponse.Builder()
                .webSocketUpgrade(object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        opened.complete(Unit)
                    }
                })
                .addHeader("Sec-WebSocket-Protocol", WebSocketUpgrade.PROTOCOL)
                .build()
        )
        val parent = SupervisorJob()
        val carrier = connector.connect(CoroutineScope(parent), credential())
        withTimeout(5_000) { opened.await() }
        parent.cancelAndJoin()
        withTimeout(5_000) { carrier.awaitClosed() }
        assertFailsWith<IOException> { carrier.receive() }
        assertEquals(before + 1, server.requestCount)
        server.takeRequest(5, TimeUnit.SECONDS)
    }

    @Test fun oversizedFirstWebSocketFrameRejectedBeforeBodyArrives(): Unit = runBlocking {
        val listenerSocket = serverCertificates.sslContext().serverSocketFactory
            .createServerSocket(0, 1, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
        listenerSocket.soTimeout = 5_000
        try {
            val peer = async(Dispatchers.IO) {
                (listenerSocket.accept() as SSLSocket).use { socket ->
                    socket.soTimeout = 5_000
                    val key = readUpgradeKey(socket)
                    val accept = acceptValue(key)
                    val response = (
                        "HTTP/1.1 101 Switching Protocols\r\n" +
                            "Upgrade: websocket\r\n" +
                            "Connection: Upgrade\r\n" +
                            "Sec-WebSocket-Accept: $accept\r\n" +
                            "Sec-WebSocket-Protocol: ${WebSocketUpgrade.PROTOCOL}\r\n\r\n"
                        ).toByteArray(Charsets.US_ASCII)
                    socket.outputStream.write(response)
                    // FIN + binary opcode (0x82), 16-bit extended length (126), length = 32_769 (0x8001), no body.
                    socket.outputStream.write(byteArrayOf(0x82.toByte(), 126, 0x80.toByte(), 0x01))
                    socket.outputStream.flush()
                    runCatching { socket.inputStream.read() }
                }
            }
            val carrier = connector.connect(this, credential(endpoint("localhost", listenerSocket.localPort)))
            try {
                assertFailsWith<IOException> { withTimeout(5_000) { carrier.receive() } }
            } finally {
                carrier.close()
                carrier.awaitClosed()
            }
            withTimeout(5_000) { peer.await() }
        } finally {
            listenerSocket.close()
        }
    }

    @Test fun upgradeDeadlineAndCallerCancellationCloseNativeSocket(): Unit = runBlocking {
        // (a) Upgrade deadline expires and closes TCP.
        run {
            val listenerSocket = serverCertificates.sslContext().serverSocketFactory
                .createServerSocket(0, 1, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
            listenerSocket.soTimeout = 5_000
            try {
                val peerSawClose = async(Dispatchers.IO) {
                    (listenerSocket.accept() as SSLSocket).use { socket ->
                        socket.soTimeout = 5_000
                        try {
                            readUpgradeKey(socket)
                            socket.inputStream.read() == -1
                        } catch (_: SocketException) {
                            true
                        } catch (_: java.io.EOFException) {
                            true
                        }
                    }
                }
                assertFailsWith<IOException> {
                    connector.connect(this, endpoint("localhost", listenerSocket.localPort), credential(endpoint("localhost", listenerSocket.localPort)), timeoutMillis = 100)
                }
                assertTrue(withTimeout(5_000) { peerSawClose.await() })
            } finally {
                listenerSocket.close()
            }
        }
        // (b) Caller cancellation after request arrives closes TCP.
        run {
            val listenerSocket = serverCertificates.sslContext().serverSocketFactory
                .createServerSocket(0, 1, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
            listenerSocket.soTimeout = 5_000
            val requestArrived = CompletableDeferred<Unit>()
            try {
                val peerSawClose = async(Dispatchers.IO) {
                    (listenerSocket.accept() as SSLSocket).use { socket ->
                        socket.soTimeout = 5_000
                        readUpgradeKey(socket)
                        requestArrived.complete(Unit)
                        try {
                            socket.inputStream.read() == -1
                        } catch (_: SocketException) {
                            true
                        }
                    }
                }
                val ep = endpoint("localhost", listenerSocket.localPort)
                val attempt = async { connector.connect(this, ep, credential(ep), timeoutMillis = 5_000) }
                withTimeout(5_000) { requestArrived.await() }
                attempt.cancelAndJoin()
                assertTrue(withTimeout(5_000) { peerSawClose.await() })
            } finally {
                listenerSocket.close()
            }
        }
    }

    private fun readUpgradeKey(socket: SSLSocket): String {
        val reader = BufferedReader(InputStreamReader(socket.inputStream, Charsets.US_ASCII))
        var key: String? = null
        while (true) {
            val line = reader.readLine() ?: break
            if (line.isEmpty()) break
            if (line.startsWith("Sec-WebSocket-Key:", ignoreCase = true)) {
                key = line.substringAfter(':').trim()
            }
        }
        return requireNotNull(key)
    }

    private fun acceptValue(key: String): String {
        val guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        val digest = MessageDigest.getInstance("SHA-1").digest((key + guid).toByteArray(Charsets.US_ASCII))
        return Base64.getEncoder().encodeToString(digest)
    }

    companion object {
        private val certificate = HeldCertificate.Builder()
            .ecdsa256()
            .commonName("localhost")
            .addSubjectAlternativeName("localhost")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        private val untrustedCertificate = HeldCertificate.Builder()
            .ecdsa256()
            .commonName("localhost")
            .addSubjectAlternativeName("localhost")
            .build()
        private val wrongHostCertificate = HeldCertificate.Builder()
            .ecdsa256()
            .commonName("other.example")
            .addSubjectAlternativeName("other.example")
            .build()
        private val serverCertificates = HandshakeCertificates.Builder().heldCertificate(certificate).build()
        private val untrustedServerCertificates = HandshakeCertificates.Builder().heldCertificate(untrustedCertificate).build()
        private val wrongHostServerCertificates = HandshakeCertificates.Builder().heldCertificate(wrongHostCertificate).build()
        private val clientCertificates = HandshakeCertificates.Builder().addTrustedCertificate(certificate.certificate).build()
        private val connector = RelayConnector(clientCertificates.sslSocketFactory())
        private val server = MockWebServer().apply {
            useHttps(serverCertificates.sslSocketFactory())
            start(InetAddress.getByName("127.0.0.1"), 0)
        }

        @JvmStatic @AfterClass fun tearDown() {
            server.close()
        }
    }
}
