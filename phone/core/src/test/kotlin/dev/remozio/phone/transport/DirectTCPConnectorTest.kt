package dev.remozio.phone.transport

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DirectTCPConnectorTest {
    private class BlockingSocket(
        private val blockConnect: Boolean = false,
        private val blockWrite: Boolean = false,
    ) : Socket() {
        val closed = AtomicBoolean(false)
        val enteredConnect = AtomicBoolean(false)
        val connectStarted = CompletableDeferred<Unit>()
        val writeStarted = CompletableDeferred<Unit>()
        private val closeLatch = CountDownLatch(1)

        override fun connect(endpoint: SocketAddress?, timeout: Int) {
            enteredConnect.set(true)
            connectStarted.complete(Unit)
            if (blockConnect) {
                closeLatch.await(5, TimeUnit.SECONDS)
                throw IOException("Closed while connecting")
            }
        }

        override fun getInputStream(): InputStream = object : InputStream() {
            override fun read(): Int {
                closeLatch.await(5, TimeUnit.SECONDS)
                throw IOException("Closed while reading")
            }
        }

        override fun getOutputStream(): OutputStream = object : OutputStream() {
            override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
            override fun write(b: ByteArray, off: Int, len: Int) {
                if (blockWrite) {
                    writeStarted.complete(Unit)
                    closeLatch.await(5, TimeUnit.SECONDS)
                    throw IOException("Closed while writing")
                }
            }
        }

        override fun close() {
            closed.set(true)
            closeLatch.countDown()
        }

        override fun isClosed(): Boolean = closed.get()
    }

    @Test fun preservesByteStreamWithBoundedReadChunks(): Unit = runBlocking {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { listener ->
            listener.soTimeout = 5_000
            val payload = ByteArray(65_537) { (it * 37 + 13).toByte() }
            val peer = async(Dispatchers.IO) {
                listener.accept().use { socket ->
                    socket.soTimeout = 5_000
                    val exact = socket.inputStream.readNBytes(payload.size)
                    assertContentEquals(payload, exact)
                    socket.outputStream.write(exact)
                    socket.outputStream.flush()
                    socket.shutdownOutput()
                }
            }
            val carrier = DirectTCPConnector().connect(
                this,
                InetSocketAddress(listener.inetAddress, listener.localPort),
                timeoutMillis = 5_000,
                maximumMessageBytes = 127,
            )
            try {
                val sender = launch {
                    var offset = 0
                    while (offset < payload.size) {
                        val end = minOf(offset + 127, payload.size)
                        carrier.send(payload.copyOfRange(offset, end))
                        offset = end
                    }
                }
                val received = ByteArrayOutputStream()
                while (true) {
                    val chunk = carrier.receive() ?: break
                    assertTrue(chunk.size in 1..127)
                    received.write(chunk)
                }
                sender.join()
                assertContentEquals(payload, received.toByteArray())
            } finally {
                carrier.close()
                carrier.awaitClosed()
            }
            withTimeout(5_000) { peer.await() }
        }
    }

    @Test fun parentCancellationClosesIdleSocketAndRejectsFurtherIo(): Unit = runBlocking {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { listener ->
            listener.soTimeout = 5_000
            val peerSawEof = async(Dispatchers.IO) {
                listener.accept().use { socket ->
                    socket.soTimeout = 5_000
                    socket.inputStream.read()
                }
            }
            val parent = SupervisorJob()
            val carrier = DirectTCPConnector().connect(
                CoroutineScope(parent),
                InetSocketAddress(listener.inetAddress, listener.localPort),
            )
            parent.cancelAndJoin()
            withTimeout(5_000) { carrier.awaitClosed() }
            assertEquals(-1, withTimeout(5_000) { peerSawEof.await() })
            assertFailsWith<IOException> { carrier.receive() }
            assertFailsWith<IOException> { carrier.send(byteArrayOf(1)) }
        }
    }

    @Test fun cancellingAReceiveClosesTheConnection(): Unit = runBlocking {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { listener ->
            listener.soTimeout = 5_000
            val peerSawEof = async(Dispatchers.IO) {
                listener.accept().use { socket ->
                    socket.soTimeout = 5_000
                    socket.inputStream.read()
                }
            }
            val carrier = DirectTCPConnector().connect(
                this,
                InetSocketAddress(listener.inetAddress, listener.localPort),
            )
            val receiveJob = launch(start = CoroutineStart.UNDISPATCHED) { carrier.receive() }
            receiveJob.cancelAndJoin()
            withTimeout(5_000) { carrier.awaitClosed() }
            assertEquals(-1, withTimeout(5_000) { peerSawEof.await() })
        }
    }

    @Test fun stalledConnectReleasedByDeadlineCallerCancellationAndParentCancellation(): Unit = runBlocking {
        val address = InetSocketAddress(InetAddress.getLoopbackAddress(), 9)
        // Mode 0: tight deadline.
        run {
            val socket = BlockingSocket(blockConnect = true)
            assertFailsWith<IOException> {
                DirectTCPConnector { socket }.connect(this, address, timeoutMillis = 50)
            }
            assertTrue(socket.closed.get())
        }
        // Mode 1: caller cancellation.
        run {
            val socket = BlockingSocket(blockConnect = true)
            val attempt = async { DirectTCPConnector { socket }.connect(this@runBlocking, address, timeoutMillis = 5_000) }
            withTimeout(5_000) { socket.connectStarted.await() }
            attempt.cancelAndJoin()
            assertTrue(socket.closed.get())
        }
        // Mode 2: parent cancellation.
        run {
            val socket = BlockingSocket(blockConnect = true)
            val parent = SupervisorJob()
            val attempt = async {
                kotlin.runCatching {
                    DirectTCPConnector { socket }.connect(CoroutineScope(parent), address, timeoutMillis = 5_000)
                }
            }
            withTimeout(5_000) { socket.connectStarted.await() }
            parent.cancelAndJoin()
            val failure = attempt.await().exceptionOrNull()
            assertTrue(failure is CancellationException || failure is IOException, "Unexpected failure: $failure")
            assertTrue(socket.closed.get())
        }
    }

    @Test fun parentCancellationBeforeSetupStartsStillReleasesSocket(): Unit = runBlocking {
        val address = InetSocketAddress(InetAddress.getLoopbackAddress(), 9)
        val parent = SupervisorJob()
        val socket = BlockingSocket(blockConnect = true)
        assertFailsWith<CancellationException> {
            DirectTCPConnector {
                parent.cancel()
                socket
            }.connect(CoroutineScope(parent), address, timeoutMillis = 5_000)
        }
        assertTrue(socket.closed.get())
        assertFalse(socket.enteredConnect.get())
    }

    @Test fun cancellationReleasesABlockedNativeWrite(): Unit = runBlocking {
        val address = InetSocketAddress(InetAddress.getLoopbackAddress(), 9)
        val socket = BlockingSocket(blockConnect = false, blockWrite = true)
        val carrier = DirectTCPConnector { socket }.connect(this, address, timeoutMillis = 5_000)
        val writeJob = launch { carrier.send(ByteArray(32_768) { 7 }) }
        withTimeout(5_000) { socket.writeStarted.await() }
        writeJob.cancelAndJoin()
        withTimeout(5_000) { carrier.awaitClosed() }
        assertTrue(socket.closed.get())
    }

    @Test fun rejectsInvalidAddressesLimitsAndCancelledParentBeforeOpeningSocket(): Unit = runBlocking {
        val factoryCalls = AtomicInteger(0)
        val connector = DirectTCPConnector {
            factoryCalls.incrementAndGet()
            Socket()
        }
        val loopback = InetSocketAddress(InetAddress.getLoopbackAddress(), 8080)
        assertFailsWith<IllegalArgumentException> {
            connector.connect(this, InetSocketAddress.createUnresolved("invalid.local", 8080))
        }
        assertFailsWith<IllegalArgumentException> {
            connector.connect(this, InetSocketAddress("0.0.0.0", 8080))
        }
        assertFailsWith<IllegalArgumentException> {
            connector.connect(this, InetSocketAddress("224.0.0.1", 8080))
        }
        assertFailsWith<IllegalArgumentException> {
            connector.connect(this, loopback, maximumMessageBytes = 32_769)
        }
        assertFailsWith<IllegalArgumentException> {
            connector.connect(this, loopback, queueCapacity = 65)
        }
        val cancelled = SupervisorJob().apply { cancel() }
        assertFailsWith<CancellationException> {
            connector.connect(CoroutineScope(cancelled), loopback)
        }
        assertEquals(0, factoryCalls.get())
    }

    @Test fun pinnedTlsAuthenticatesDirectPeerAndRejectsWrongPin(): Unit = runBlocking {
        val server = serverCertificates.sslContext().serverSocketFactory
            .createServerSocket(0, 2, InetAddress.getLoopbackAddress()) as SSLServerSocket
        server.soTimeout = 5_000
        server.needClientAuth = true
        server.enabledProtocols = arrayOf("TLSv1.3")
        server.sslParameters = server.sslParameters.apply { applicationProtocols = arrayOf("remozio/1") }
        try {
            // (a) Matching server public key pin.
            val peerAccepted = async(Dispatchers.IO) {
                (server.accept() as SSLSocket).use { socket ->
                    socket.soTimeout = 5_000
                    socket.startHandshake()
                    assertEquals("remozio/1", socket.applicationProtocol)
                    val got = socket.inputStream.readNBytes(3)
                    assertContentEquals(byteArrayOf(10, 20, 30), got)
                    socket.outputStream.write(byteArrayOf(40, 50))
                    socket.outputStream.flush()
                    runCatching { socket.inputStream.read() }
                }
            }
            val address = InetSocketAddress(server.inetAddress, server.localPort)
            val goodCarrier = DirectTCPConnector().connect(this, address)
            val goodEngine = PinnedTLSClient(phoneKeys, macCert.keyPair.public.encoded, "remozio/1", 1_048_576)
            val goodSession = TLSRecordSession(this, goodEngine, goodCarrier)
            try {
                withTimeout(5_000) { goodSession.awaitOpen() }
                goodSession.send(byteArrayOf(10, 20, 30))
                assertContentEquals(byteArrayOf(40, 50), withTimeout(5_000) { goodSession.receive() })
            } finally {
                goodSession.closeAndJoin()
            }
            withTimeout(5_000) { peerAccepted.await() }

            // (b) Wrong pin (phone's own key).
            val peerRejected = async(Dispatchers.IO) {
                runCatching {
                    (server.accept() as SSLSocket).use { socket ->
                        socket.soTimeout = 5_000
                        socket.startHandshake()
                    }
                }
            }
            val badCarrier = DirectTCPConnector().connect(this, address)
            val badEngine = PinnedTLSClient(phoneKeys, phoneCert.keyPair.public.encoded, "remozio/1", 1_048_576)
            val badSession = TLSRecordSession(this, badEngine, badCarrier)
            try {
                assertFailsWith<IOException> { withTimeout(5_000) { badSession.awaitOpen() } }
            } finally {
                badSession.closeAndJoin()
            }
            withTimeout(5_000) { peerRejected.await() }
        } finally {
            server.close()
        }
    }

    companion object {
        private val phoneCert = HeldCertificate.Builder().ecdsa256().commonName("direct-phone").build()
        private val macCert = HeldCertificate.Builder().ecdsa256().commonName("direct-mac").build()
        private val phoneKeys: Array<KeyManager> =
            arrayOf(HandshakeCertificates.Builder().heldCertificate(phoneCert).build().keyManager)
        private val serverCertificates = HandshakeCertificates.Builder()
            .heldCertificate(macCert)
            .addTrustedCertificate(phoneCert.certificate)
            .build()
    }
}
