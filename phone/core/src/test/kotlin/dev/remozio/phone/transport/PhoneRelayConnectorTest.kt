package dev.remozio.phone.transport

import dev.remozio.protocol.PhoneRelayHeader
import dev.remozio.protocol.PhoneRelayRoute
import dev.remozio.protocol.PhoneRelayState
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetAddress
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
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
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PhoneRelayConnectorTest {
    private val mac = ByteArray(32) { (it + 1).toByte() }
    private val phone = ByteArray(32) { (it + 41).toByte() }
    private val secret = ByteArray(32) { (it + 81).toByte() }
    private val encoder = Base64.getUrlEncoder().withoutPadding()

    private fun route(
        port: Int,
        headers: List<PhoneRelayHeader> = listOf(
            PhoneRelayHeader("CF-Access-Client-Id", "synthetic-client-id"),
            PhoneRelayHeader("CF-Access-Client-Secret", "synthetic-header-secret"),
        ),
    ) = PhoneRelayRoute("https://127.0.0.1:$port", mac, phone, headers, PhoneRelayState.READY)

    private fun access(
        port: Int,
        headers: List<PhoneRelayHeader> = listOf(
            PhoneRelayHeader("CF-Access-Client-Id", "synthetic-client-id"),
            PhoneRelayHeader("CF-Access-Client-Secret", "synthetic-header-secret"),
        ),
    ) = PhoneRelayAccess(route(port, headers), secret)

    @Test fun opensRelayPathWithProtocolSecretAndMacHeaders(): Unit = runBlocking {
        val received = CompletableFuture<ByteArray>()
        val opened = CompletableDeferred<Unit>()
        val listener = object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                opened.complete(Unit)
            }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                received.complete(bytes.toByteArray())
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
        val carrier = connector.connect(this, access(server.port))
        try {
            withTimeout(5_000) { opened.await() }
            val payload = byteArrayOf(1, 2, 3)
            carrier.send(payload)
            assertContentEquals(payload, received.get(5, TimeUnit.SECONDS))
            assertContentEquals(payload, withTimeout(5_000) { carrier.receive() })
        } finally {
            carrier.close()
            carrier.awaitClosed()
        }
        val request = server.takeRequest(5, TimeUnit.SECONDS)!!
        assertEquals(before + 1, server.requestCount)
        assertEquals("/v1/relay/phone", request.target)
        assertEquals(WebSocketUpgrade.PROTOCOL, request.headers["Sec-WebSocket-Protocol"])
        assertEquals(encoder.encodeToString(mac), request.headers["Remozio-Mac"])
        assertEquals(encoder.encodeToString(phone), request.headers["Remozio-Phone"])
        assertEquals(encoder.encodeToString(secret), request.headers["Remozio-Secret"])
        assertEquals("synthetic-client-id", request.headers["CF-Access-Client-Id"])
        assertEquals("synthetic-header-secret", request.headers["CF-Access-Client-Secret"])
    }

    @Test fun writesOnlyProtocolAndMacHeaders() {
        val headers = listOf(PhoneRelayHeader("Authorization", "Bearer synthetic-bearer"))
        val withPort = PhoneRelayAccess(
            PhoneRelayRoute("https://relay.example.org:8443", mac, phone, headers, PhoneRelayState.READY),
            secret,
        )
        val output = ByteArrayOutputStream()
        assertFailsWith<IOException> {
            WebSocketUpgrade.exchange(ByteArrayInputStream(byteArrayOf()), output, withPort.endpoint, withPort.headers)
        }
        val raw = output.toString(Charsets.US_ASCII.name())
        assertTrue(raw.endsWith("\r\n\r\n"))
        val lines = raw.removeSuffix("\r\n\r\n").split("\r\n")
        assertEquals("GET /v1/relay/phone HTTP/1.1", lines.first())
        val names = lines.drop(1).map { it.substringBefore(": ") }
        assertEquals(
            listOf(
                "Host",
                "Upgrade",
                "Connection",
                "Sec-WebSocket-Version",
                "Sec-WebSocket-Key",
                "Sec-WebSocket-Protocol",
                "Remozio-Mac",
                "Remozio-Phone",
                "Remozio-Secret",
                "Authorization",
            ),
            names,
        )
        assertEquals("Host: relay.example.org:8443", lines[1])

        val defaultPort = PhoneRelayAccess(
            PhoneRelayRoute("https://relay.example.org", mac, phone, emptyList(), PhoneRelayState.READY),
            secret,
        )
        val defaultOut = ByteArrayOutputStream()
        assertFailsWith<IOException> {
            WebSocketUpgrade.exchange(ByteArrayInputStream(byteArrayOf()), defaultOut, defaultPort.endpoint, defaultPort.headers)
        }
        val defaultLines = defaultOut.toString(Charsets.US_ASCII.name()).removeSuffix("\r\n\r\n").split("\r\n")
        assertEquals("Host: relay.example.org", defaultLines[1])
    }

    @Test fun mapsEachRelayRefusalErrorCodeToItsReason(): Unit = runBlocking {
        data class Case(
            val response: MockResponse,
            val expected: PhoneRelayRefusal.Reason,
            val retryAfterSeconds: Long? = null,
        )
        val cases = listOf(
            Case(MockResponse.Builder().code(503).body("""{"error":"mac_offline"}""").build(), PhoneRelayRefusal.Reason.MAC_OFFLINE),
            Case(MockResponse.Builder().code(503).chunkedBody("""{"error":"mac_offline"}""", 5).build(), PhoneRelayRefusal.Reason.MAC_OFFLINE),
            Case(MockResponse.Builder().code(504).body("""{"error":"mac_did_not_answer"}""").build(), PhoneRelayRefusal.Reason.MAC_DID_NOT_ANSWER),
            Case(MockResponse.Builder().code(403).body("""{"error":"phone_not_allowed"}""").build(), PhoneRelayRefusal.Reason.PHONE_NOT_ALLOWED),
            Case(MockResponse.Builder().code(409).body("""{"error":"replaced"}""").build(), PhoneRelayRefusal.Reason.UNAVAILABLE),
            Case(MockResponse.Builder().code(429).body("""{"error":"too_many_connections"}""").build(), PhoneRelayRefusal.Reason.UNAVAILABLE),
            Case(MockResponse.Builder().code(403).body("""{"error":"access_required"}""").build(), PhoneRelayRefusal.Reason.UNAVAILABLE),
            Case(MockResponse.Builder().code(403).body("""{"error":"an_error_of_a_newer_relay"}""").build(), PhoneRelayRefusal.Reason.UNAVAILABLE),
            Case(
                MockResponse.Builder().code(429).addHeader("Retry-After", "3600").body("""{ "error": "daily_limit" }""").build(),
                PhoneRelayRefusal.Reason.DAILY_LIMIT,
                retryAfterSeconds = 3600L,
            ),
        )
        var expectedCount = server.requestCount
        for (case in cases) {
            server.enqueue(case.response)
            val failure = assertFailsWith<PhoneRelayRefusal> {
                connector.connect(this, access(server.port))
            }
            expectedCount += 1
            assertEquals(expectedCount, server.requestCount)
            assertEquals(case.expected, failure.reason)
            assertEquals(case.retryAfterSeconds, failure.retryAfterSeconds)
            server.takeRequest(5, TimeUnit.SECONDS)
        }
    }

    @Test fun nonRelayResponsesNeverYieldARelaySpecificReason(): Unit = runBlocking {
        val largeHtml = "<html>${"x".repeat(5_500)}</html>"
        val largeCsp = "default-src 'self'; ${"a".repeat(5_500)}"
        val refused = listOf(
            MockResponse.Builder().code(403).body(largeHtml).build(),
            MockResponse.Builder().code(401).body("""{"error":"mac_offline","more":1}""").build(),
            MockResponse.Builder().code(403).chunkedBody(largeHtml, 512).build(),
            MockResponse.Builder().code(403).body("").build(),
            MockResponse.Builder().code(403).addHeader("Content-Security-Policy", largeCsp).body("""{"error":"mac_offline"}""").build(),
        )
        var expectedCount = server.requestCount
        for (response in refused) {
            server.enqueue(response)
            val failure = assertFailsWith<PhoneRelayRefusal> { connector.connect(this, access(server.port)) }
            expectedCount += 1
            assertEquals(expectedCount, server.requestCount)
            assertEquals(PhoneRelayRefusal.Reason.HEADERS_REFUSED, failure.reason)
            server.takeRequest(5, TimeUnit.SECONDS)
        }
        for (status in listOf(404, 429, 500, 502, 530)) {
            server.enqueue(MockResponse.Builder().code(status).body("<html>error $status</html>").build())
            val failure = assertFailsWith<PhoneRelayRefusal> { connector.connect(this, access(server.port)) }
            expectedCount += 1
            assertEquals(expectedCount, server.requestCount)
            assertEquals(PhoneRelayRefusal.Reason.UNAVAILABLE, failure.reason)
            server.takeRequest(5, TimeUnit.SECONDS)
        }
        for (retryAfter in listOf("-1", "soon", "99999999999999999999", "")) {
            assertNull(PhoneRelayRefusal.of(429, null, retryAfter).retryAfterSeconds, "Unexpected retryAfter for '$retryAfter'")
        }
        assertEquals(86_400L, PhoneRelayRefusal.of(429, null, "999999999").retryAfterSeconds)
    }

    @Test fun neverFollowsRedirectsOrLeaksSecretToRedirectTarget(): Unit = runBlocking {
        val target = MockWebServer()
        target.useHttps(serverCertificates.sslSocketFactory())
        target.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val before = server.requestCount
            server.enqueue(
                MockResponse.Builder()
                    .code(302)
                    .addHeader("Location", "https://127.0.0.1:${target.port}/v1/relay/phone")
                    .build()
            )
            val failure = assertFailsWith<PhoneRelayRefusal> { connector.connect(this, access(server.port)) }
            assertEquals(PhoneRelayRefusal.Reason.HEADERS_REFUSED, failure.reason)
            assertEquals(before + 1, server.requestCount)
            assertEquals(0, target.requestCount)
            server.takeRequest(5, TimeUnit.SECONDS)
        } finally {
            target.close()
        }
    }

    @Test fun redactsSecretsAndHostDetailsInStringsAndErrors(): Unit = runBlocking {
        val headerSecret = "top-secret-header-value"
        val headerClientId = "top-secret-client-id"
        val encodedSecret = encoder.encodeToString(secret)
        val encodedPhone = encoder.encodeToString(phone)
        val redactedRoute = PhoneRelayRoute(
            "https://relay.example.org:8443",
            mac,
            phone,
            listOf(
                PhoneRelayHeader("CF-Access-Client-Id", headerClientId),
                PhoneRelayHeader("CF-Access-Client-Secret", headerSecret),
            ),
            PhoneRelayState.READY,
        )
        val redactedAccess = PhoneRelayAccess(redactedRoute, secret)
        val hostAccess = access(
            server.port,
            listOf(
                PhoneRelayHeader("CF-Access-Client-Id", headerClientId),
                PhoneRelayHeader("CF-Access-Client-Secret", headerSecret),
            ),
        )
        server.enqueue(
            MockResponse.Builder()
                .code(403)
                .body("echo $headerSecret $headerClientId $encodedSecret $encodedPhone example.org")
                .build()
        )
        val refusal = assertFailsWith<PhoneRelayRefusal> { connector.connect(this, hostAccess) }
        server.takeRequest(5, TimeUnit.SECONDS)
        val rendered = listOf(
            redactedAccess.toString(),
            redactedAccess.endpoint.toString(),
            refusal.toString(),
            refusal.stackTraceToString(),
        )
        val forbidden = listOf(headerSecret, headerClientId, encodedSecret, encodedPhone, "example.org")
        for (text in rendered) {
            for (value in forbidden) {
                assertFalse(value in text, "Leaked sensitive value in output")
            }
        }
    }

    @Test fun rejectsInvalidSecretLengths() {
        val valid = route(8443)
        for (length in listOf(0, 31, 33)) {
            assertFailsWith<IllegalArgumentException> { PhoneRelayAccess(valid, ByteArray(length) { 1 }) }
        }
    }

    companion object {
        private val certificate = HeldCertificate.Builder()
            .ecdsa256()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        private val serverCertificates = HandshakeCertificates.Builder().heldCertificate(certificate).build()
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
