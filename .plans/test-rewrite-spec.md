# Fin-style Test Rewrite Experiment Specification

## Environment Scope

This experiment ran on a Linux x86_64 capsule without Swift, Xcode/macOS, or Android SDK `android-37.0`:

- **Not runnable here (untouched):**
  - `macos/core/Tests/RemozioCoreTests/*` (`MachCommandCallerReceiverTests.swift`, `AdministrativeSetupLifecycleTests.swift`, `SetupOrphanRecoveryOperationsTests.swift`, `SetupMaintenanceRecoverySupervisorTests.swift`) — require macOS/Xcode toolchain. Recorded CI weights in `.github/macos-core-test-weights.json`: total 6,288.1 s across 566 classes (`MachCommandCallerReceiverTests`: 214.17 s, `SetupOrphanRecoveryOperationsTests`: 194.03 s).
  - `phone/core/src/test/kotlin/dev/remozio/phone/crypto/TLSInteropTest.kt` — excluded from `:phone-core:test`; requires macOS native `.build/approval-flow/TLSPeer`.
  - `:android-app:testDebugUnitTest` — fails to resolve target `android-37.0` (installed SDKs are `android-34`, `android-35`, `android-36`).
- **Runnable baseline measured (6 Gradle JVM modules, 856 tests, 43.343 s total JUnit execution time):**
  - `phone/core`: 23.671 s (502 tests)
  - `phone/ui`: 7.895 s (27 tests; dominated by first-test Compose/Skiko init in `AddComputerScreenTest`)
  - `protocol/kotlin`: 5.917 s (245 tests)
  - `phone/pairing`: 3.860 s (56 tests)
  - `tools/dev-invitation`: 1.030 s (5 tests)
  - `phone/enrollment`: 0.970 s (21 tests)

## Selected Slowest Non-E2E Target Files (12.710 s baseline, 59 tests, 29.3% of suite)

None of the test names below are externally pinned in build scripts, Gradle filters, or CI workflows.

| File | Baseline | Tests | Primary Cost Drivers |
| --- | ---: | ---: | --- |
| `phone/core/src/test/kotlin/dev/remozio/phone/transport/DirectFirstTLSIntegrationTest.kt` | 2.695 s | 3 | Repeated ECDSA-256 cert generation across modes/tests; real TLS loopback pairs |
| `phone/core/src/test/kotlin/dev/remozio/phone/transport/PhoneRelayConnectorTest.kt` | 2.654 s | 7 | ~20 fresh RSA-2048 `HeldCertificate` generations and fresh `MockWebServer` instances per refusal |
| `phone/pairing/src/jvmTest/kotlin/dev/remozio/pairing/PairingSetupChannelTest.kt` | 2.509 s | 14 | Real `runBlocking` + `delay(600)` + `500 ms` timeout waits; 5 fresh EC keypairs per fixture |
| `phone/core/src/test/kotlin/dev/remozio/phone/transport/RelayConnectorTest.kt` | 2.200 s | 10 | ~11 fresh RSA-2048 `HeldCertificate` generations; `timeoutMillis = 1_000` real socket wait |
| `phone/core/src/test/kotlin/dev/remozio/phone/transport/PhoneAuditSyncConnectionTest.kt` | 1.350 s | 17 | `Dispatchers.Unconfined` caused real wall-clock waits (`1.006 s` + `0.129 s`); repeated EC/AES keygen per fixture |
| `phone/core/src/test/kotlin/dev/remozio/phone/transport/DirectTCPConnectorTest.kt` | 1.302 s | 8 | `timeoutMillis = 1_000` stalled-connect wait (`1.008 s`); repeated ECDSA certgen |

## Production Test Seam Added

- `phone/pairing/src/commonMain/kotlin/dev/remozio/pairing/PairingSetupChannel.kt`: added default-valued `dispatcher: CoroutineDispatcher = Dispatchers.IO` parameter to the two existing `internal` factory functions `authenticate(...)` and `connect(...)`. Public API and runtime defaults are unchanged.

## Optimization Strategy for Rewritten Tests

- Share immutable synthetic crypto identities/certificates (prefer ECDSA-256 over RSA-2048) in companion/object scope per test class, never weakening key/certificate/pin verification.
- Reuse a single TLS `MockWebServer` across sequential HTTP refusal cases where isolation is preserved via queued responses and `requestCount` deltas (keep a second server where redirect isolation is tested).
- Use `runTest` + `StandardTestDispatcher(testScheduler)` / `UnconfinedTestDispatcher(testScheduler)` and `advanceTimeBy(...)` instead of real `delay(...)` / `withTimeout(...)` sleeps whenever production accepts a dispatcher (`PairingSetupChannel`, `PhoneAuditSyncConnection`).
- Keep real TLS/socket/IPC boundary tests genuinely exercised with tight safe timeouts (e.g., `timeoutMillis = 50`..`100` where `require(timeoutMillis in 1..60_000)` permits, while preserving exact assertions such as `elapsedMillis in 90..5_000` when testing a `100 ms` budget).
- Avoid busy polling loops; coordinate via `CompletableDeferred` / `runCurrent()`.

---

## Tested Behaviors Specification

### 1. `phone/core/src/test/kotlin/dev/remozio/phone/transport/PhoneRelayConnectorTest.kt`

Package: `dev.remozio.phone.transport`

1. **Opens relay path with protocol secret and Mac headers:** Connecting with `PhoneRelayAccess` over HTTPS WebSocket upgrades `/v1/relay/phone` with `Sec-WebSocket-Protocol: remozio.ciphertext.v1`, sends base64url-unpadded `Remozio-Mac`, `Remozio-Phone`, and `Remozio-Secret`, forwards configured Mac headers (e.g., `CF-Access-Client-Id`, `CF-Access-Client-Secret`), and round-trips binary payloads (`[1, 2, 3]`). Closes carrier cleanly and joins.
2. **Writes only protocol and Mac headers:** Calling `WebSocketUpgrade.exchange` on an empty input stream fails with `IOException` and emits strictly `GET /v1/relay/phone HTTP/1.1`, `Host: relay.example.org:8443`, `Upgrade`, `Connection`, `Sec-WebSocket-Version`, `Sec-WebSocket-Key`, `Sec-WebSocket-Protocol`, `Remozio-Mac`, `Remozio-Phone`, `Remozio-Secret`, and any configured Mac headers (e.g., `Authorization`), terminated by `\r\n\r\n`. Default port HTTPS URL authority omits port (`relay.example.org`).
3. **Maps each relay refusal error code to its `PhoneRelayRefusal.Reason`:**
   - `503 {"error":"mac_offline"}` -> `MAC_OFFLINE` (including chunked body delivery, chunk size 5)
   - `504 {"error":"mac_did_not_answer"}` -> `MAC_DID_NOT_ANSWER`
   - `403 {"error":"phone_not_allowed"}` -> `PHONE_NOT_ALLOWED`
   - `409 {"error":"replaced"}` -> `UNAVAILABLE`
   - `429 {"error":"too_many_connections"}` -> `UNAVAILABLE`
   - `403 {"error":"access_required"}` -> `UNAVAILABLE` (not `HEADERS_REFUSED`)
   - `403 {"error":"an_error_of_a_newer_relay"}` -> `UNAVAILABLE` (not `HEADERS_REFUSED`)
   - `429` with `Retry-After: 3600` and `{ "error": "daily_limit" }` -> `DAILY_LIMIT` with `retryAfterSeconds == 3600`
4. **Non-relay responses never yield a relay-specific reason:**
   - `403` HTML body (>5 KB), `401 {"error":"mac_offline","more":1}`, chunked `403` HTML body, empty `403`, and `403` with >5 KB `Content-Security-Policy` header + `{"error":"mac_offline"}` all produce `HEADERS_REFUSED`.
   - Statuses `404`, `429`, `500`, `502`, `530` with HTML body produce `UNAVAILABLE`.
   - `PhoneRelayRefusal.of(429, null, retryAfter).retryAfterSeconds` is `null` for `"-1"`, `"soon"`, `"99999999999999999999"`, `""`, and clamps `"999999999"` to `86_400`.
5. **Never follows redirects or leaks secret to redirect target:** A `302` response pointing to a second TLS server fails with `PhoneRelayRefusal.Reason.HEADERS_REFUSED` and sends `0` requests to the redirect target.
6. **Redacts secrets and host details in strings and errors:** `PhoneRelayAccess.toString()`, `endpoint.toString()`, `PhoneRelayRefusal.toString()`, and `refusal.stackTraceToString()` (even when a `403` body echoes back secret values) must not contain the header secret, header client ID, base64url secret, base64url phone ID, or hostname (`example.org`).
7. **Rejects invalid secret lengths:** `PhoneRelayAccess` rejects secrets of length `0`, `31`, and `33` with `IllegalArgumentException`.

### 2. `phone/core/src/test/kotlin/dev/remozio/phone/transport/RelayConnectorTest.kt`

Package: `dev.remozio.phone.transport`

1. **Authenticates then sends scoped credentials and binary records:** Over HTTPS WebSocket upgrade on `/remozio/approval`, sends `CF-Access-Client-Id`, `CF-Access-Client-Secret`, and `Sec-WebSocket-Protocol: remozio.ciphertext.v1`, and echoes a full `32_768`-byte binary record. Cleanly closes and joins.
2. **Changed predecessor stops upgrade before credential headers:** `connectRecovery` invokes `requireCurrent`; if it throws `IOException`, `connectRecovery` fails with `IOException` and `0` HTTP requests reach the server.
3. **Revocation after authorization closes socket before upgrade writes:** When `PairingRecoveryRelayLease.close()` runs while `requireCurrent` is suspended (after authorization began), resuming `requireCurrent` fails `connectRecovery` with `IOException` and `0` HTTP requests reach the server.
4. **Revocation during recovery lookup closes open relay and yields no reply:** After `PairingRecoveryChannel.exchange` sends a length-prefixed `PairingRecoveryFrame.Lookup` over an open recovery relay and suspends reading, closing `PairingRecoveryRelayLease` closes the peer socket, causes `exchange` to fail with `IOException` (caller catches as `null`) without calling the challenge handler, joins carrier closure, and leaves the parent `SupervisorJob` active.
5. **Drains queued records before normal peer close:** When the peer sends `[1, 2, 3]`, `[4, 5]`, and WebSocket close code `1000`, `receive()` returns `[1, 2, 3]`, `[4, 5]`, then `null`.
6. **Rejects untrusted certificate and wrong hostname before HTTP:** Connecting to a server with an untrusted certificate or a SAN mismatch (`other.example` vs `localhost`) fails with `IOException` and sends `0` HTTP requests.
7. **Rejects redirect without sending credentials to another endpoint:** A `302` response pointing to a second server fails with `IOException`, sending `1` request to the first server and `0` to the target.
8. **Parent cancellation releases an idle connection:** Cancelling the parent `SupervisorJob` closes and joins the idle carrier; subsequent `receive()` fails with `IOException`.
9. **Oversized first WebSocket frame rejected before body arrives:** A raw TLS peer completing WebSocket `101` upgrade and writing only a binary frame header declaring `32_769` bytes (with no body) causes `receive()` to fail with `IOException`.
10. **Upgrade deadline and caller cancellation close native socket:** Against a raw TLS peer that reads the HTTPS request headers and never responds: (a) expiring `timeoutMillis` (use a tight positive timeout such as `50`–`100` ms) fails with `IOException` and closes TCP so the peer sees EOF (`-1`) or `SocketException`; (b) cancelling the caller coroutine after the request arrives also closes TCP so the peer sees EOF or `SocketException`.

### 3. `phone/core/src/test/kotlin/dev/remozio/phone/transport/DirectTCPConnectorTest.kt`

Package: `dev.remozio.phone.transport`

1. **Preserves byte stream with bounded read chunks:** Sends `65_537` deterministic bytes in `127`-byte chunks over loopback TCP with `maximumMessageBytes = 127`; peer reads exact bytes and echoes them back; every received chunk has size in `1..127` and concatenates to the exact payload.
2. **Parent cancellation closes idle socket and rejects further I/O:** Cancelling parent `SupervisorJob` closes/joins carrier and peer receives EOF (`-1`); subsequent `receive()` and `send(...)` fail with `IOException`.
3. **Cancelling a receive closes the connection:** Launching `receive()` with `CoroutineStart.UNDISPATCHED` and calling `cancelAndJoin()` closes/joins carrier and peer receives EOF (`-1`).
4. **Stalled connect released by deadline, caller cancellation, and parent cancellation:** With a blocking socket factory (`blockConnect = true`), verify all three release modes close the socket: (0) tight `timeoutMillis` (e.g. `50` ms) throws `IOException`; (1) caller cancellation closes socket; (2) parent cancellation closes socket.
5. **Parent cancellation before setup starts still releases socket:** If the socket factory cancels `owner` while returning a blocking socket, `connect` throws `CancellationException`, marks the socket closed, and never enters `connect(...)`.
6. **Cancellation releases a blocked native write:** With a blocking socket whose `OutputStream.write` blocks, cancelling `send(ByteArray(32_768))` closes and joins the carrier and marks the socket closed.
7. **Rejects invalid addresses, limits, and cancelled parent before opening socket:** Unresolved host, wildcard address (`0.0.0.0`), multicast address (`224.0.0.1`), `maximumMessageBytes = 32769`, and `queueCapacity = 65` throw `IllegalArgumentException`; cancelled parent throws `CancellationException`; socket factory invocation count remains `0`.
8. **Pinned TLS authenticates direct peer and rejects wrong pin:** With real loopback TLS 1.3 + mutual auth + ALPN `remozio/1` and `PinnedTLSClient` + `TLSRecordSession`: (a) matching server public key pin completes handshake, sends `[10, 20, 30]`, and receives `[40, 50]`; (b) wrong pin (phone's key) fails `awaitOpen()` with `IOException`.

### 4. `phone/core/src/test/kotlin/dev/remozio/phone/transport/DirectFirstTLSIntegrationTest.kt`

Package: `dev.remozio.phone.transport`

1. **Authenticates direct or falls back after pin, scope, and timeout rejection:** Across 4 modes with real loopback TLS peers and `ApprovalChannelConnector`:
   - Mode 0: valid direct peer authenticates without opening relay; `onConnected` receives `[false]`; no route failures recorded.
   - Mode 1: direct peer presents wrong certificate (different key than pin); falls back to relay after closing direct; `onConnected` receives `[true]`; one failure `(relay = false, stage = AUTHENTICATION)`.
   - Mode 2: direct peer presents wrong `ChannelScope`; falls back to relay after closing direct; `onConnected` receives `[true]`; one failure `(relay = false, stage = AUTHENTICATION)`.
   - Mode 3: direct peer stalls (never answers) with `directTimeoutMillis = 100` and delayed `awaitClosed()` gate; verifies relay opens once `directClosed` is completed even before `allowCleanup` completes; `onConnected` receives `[true]`; single failure has `relay = false`, `stage = AUTHENTICATION`, `elapsedMillis in 90..5_000`, and `toString() == "APPROVALS direct route failed at AUTHENTICATION after ${failure.elapsedMillis} ms: Timeout"`.
2. **Relay can come first with the same pin:** With `relayFirst = true`: (a) valid relay connects over relay (`onConnected == [true]`, no failures); (b) relay with wrong certificate falls back to direct (`onConnected == [false]`, single failure with `relay == true`).
3. **Reports a route that the caller cancels:** For both direct (`relayed = false`) and relay (`relayed = true`) stalled routes using `EnrolledChannelPurpose.PUSH_REGISTRATION`, cancelling the `connect` attempt while suspended in `receive()` records exactly one failure with `error == "Cancelled"`, `relay == relayed`, and `stage == AUTHENTICATION`.

### 5. `phone/pairing/src/jvmTest/kotlin/dev/remozio/pairing/PairingSetupChannelTest.kt`

Package: `dev.remozio.pairing`

Note: Use the new default-valued `dispatcher = StandardTestDispatcher(testScheduler)` / `UnconfinedTestDispatcher(testScheduler)` seam on `PairingSetupChannel.authenticate(...)` and `PairingSetupChannel.connect(...)` inside `runTest` so timeout/expiry/human-wait behaviors execute instantaneously on virtual time with zero real sleeps.

1. **Fragmented and coalesced frames produce one verified receipt:** For both fragment size `1` and `32768`, `connect` returns matching transcript, `submitProof` returns a signature verifying under authority key for `MAC_COMMIT`, `proofSubmissions == 1`, a second `submitProof` fails, and closing calls `stream.close()` once.
2. **Lost or invalid receipt closes without repeating submission:** Both a lost reply (`IOException` on proof send) and a wrong-purpose receipt signature fail `submitProof`; a second `submitProof` fails; `proofSubmissions == 1`.
3. **Failed `beforeProof` callback sends zero proof bytes:** When `beforeProof` throws `IOException`, it is invoked once, zero bytes are sent, `proofSubmissions == 0`, and a subsequent `submitProof` also fails sending zero additional bytes.
4. **Invalid confirmation digest or proof signature sends nothing:** Wrong transcript digest or zeroed 64-byte proof signature both fail `submitProof` with `proofSubmissions == 0`.
5. **Expiry and parent cancellation close a suspended exchange:** With a stream that omits the transcript: (a) expiry closes the stream once and fails `connect` (advance virtual time past `timeoutMillis` instead of real sleep); (b) cancelling the parent `SupervisorJob` closes the stream once and fails `connect`.
6. **Authenticated route sends no proposal and human transcript wait uses the longer deadline:** `authenticate` completes with `proposalSubmissions == 0` and accessing `channel.transcript` fails; launching `awaitTranscript()` suspends waiting for the transcript and stays incomplete after advancing virtual time by `600 ms`; delivering the transcript completes it with matching bytes, increments `proposalSubmissions` to `1`, and a second `awaitTranscript()` fails.
7. **Unknown hello version and oversized header reject before proposal:** Both a Hello frame with version `2` and a 4-byte length header of `132257` fail `connect` with `0` bytes sent on the stream.
8. **V2 sends one proof and checks transcript:** On a `PairingV2ByteStream`, `authenticate` sends `0` bytes; `awaitTranscriptV2` invokes `beforeProposal` before writing, returns the matching transcript, writes a length-prefixed `PairingSetupPreludeV2.Proposal` matching the proposal and `credentials.proof(proposal, challenge, exporter)`, and a second `awaitTranscriptV2` fails without writing more bytes.
9. **Decision-proof profile sends both verified signatures after checkpoint:** With `requiresDecisionProof = true`, `submitDualProof` invokes checkpoint before writing, tolerates the caller zeroing the passed signature arrays during the checkpoint, sends a `PairingSetupFrame.DualProof` with valid biometric and decision signatures, returns the verified receipt, and rejects a second `submitDualProof` without sending more bytes.
10. **Decision-proof profile rejects missing or wrong signatures before checkpoint:** On a `requiresDecisionProof = true` stream, calling `submitProof` (missing decision proof), `submitDualProof` with zeroed decision signature, or `submitDualProof` with biometric signature passed as decision signature all fail with `checkpoints == 0` and zero bytes sent.
11. **Decision-proof frames cannot be sent on legacy V2 profile:** When `requiresDecisionProof == false`, `submitDualProof` fails with `checkpoints == 0` and zero bytes sent.
12. **V2 rejects legacy proposal and missing exporter before any write:** With empty exporter material (`ByteArray(0)`), both `awaitTranscript()` and `awaitTranscriptV2(credentials)` fail with `0` bytes written.
13. **V2 cancellation after proof does not repeat submission:** When the V2 stream never replies with a transcript, cancelling `awaitTranscriptV2` (via virtual-time `withTimeout` inside `runTest` or job cancellation) leaves the proof written (`size > 4`), and a subsequent `awaitTranscriptV2` fails without writing any additional bytes.
14. **V2 rejects transcript that changes the proved decision key:** A transcript with a substituted `decisionKey` that still passes `invitation.validateMacClaims` fails `awaitTranscriptV2` with `IllegalArgumentException`, having written only the original proposal proof, and leaves `channel.transcript` inaccessible.

### 6. `phone/core/src/test/kotlin/dev/remozio/phone/transport/PhoneAuditSyncConnectionTest.kt`

Package: `dev.remozio.phone.transport`

Note: Inject `StandardTestDispatcher(testScheduler)` or `UnconfinedTestDispatcher(testScheduler)` into `PhoneAuditSyncConnection` inside `runTest` instead of `Dispatchers.Unconfined` so `withTimeout(limits.timeoutMillis)` executes on virtual time with zero real wall-clock delay! Also reuse immutable EC/AES key fixtures where safe (preserving distinct `root` vs `wrong` signing keys and distinct `phone` enrollment identities).

1. **Settings captured once and shared by every query until next round:** Mutating `roundLimits` mid-round does not affect remaining queries in that round; next `refresh()` reads the new limits, retains prior proofs, and leaves storage open.
2. **Explicit continuation uses new limits without dropping paused evidence or reopening cache:** Pausing at `budget = 1`, changing limits to `AuditRoundLimits(2, 5000)`, and calling `resume()` completes with observed timeouts `[1000L, 5000L]`, budgets `[1, 2]`, retains the paused proof, keeps storage open, and writes twice.
3. **Saving a longer timeout cannot extend an inflight round or read settings from busy calls:** Start `refresh()` with `timeout = 1000`; once peer waits, mutate limits to `60_000`; concurrent `refresh()` and `resume()` return `false` without reading settings again (`reads == 1`); advance virtual time by `1000 ms` + `runCurrent()` -> `refresh()` returns `false`, peer is joined once, `lastCompletedAt == null`, `failure == AuditSyncFailure.TRANSPORT`.
4. **Completes signed history and page with one joined stream per query:** `refresh()` returns `true`, `phase == COMPLETE`, 2 proofs, 2 storage writes, 2 peers each with `queries == 1 && joins == 1`, `lastCompletedAt != null`, storage remains open until `closeAndJoin()`, after which storage is closed and `phase == CLOSED`.
5. **Response budget pauses and explicit resume keeps original round:** With `budget = 1`, `refresh()` pauses (`PAUSED`, 1 write, `lastCompletedAt == null`); repeated `refresh()` returns `false` without opening another peer; `resume()` completes (`COMPLETE`, 2 peers, 2 writes).
6. **Revocation after reply cannot write or publish success:** If `current` turns `false` after the peer replies, `refresh()` returns `false`, `storage.writes == 0`, `lastCompletedAt == null`, `phase == FAILED`, peer joined once.
7. **Absent or wrong current enrollment cannot open first stream:** When gate returns `false` or passes another phone's enrollment, `refresh()` returns `false` with zero peers opened. Constructing `PhoneAuditSyncConnection` with mismatched enrollment/session throws `IllegalArgumentException`.
8. **Busy refresh does not queue and cancellation joins without closing cache:** While a query is waiting, concurrent `refresh()`/`resume()` return `false` (1 peer). Cancelling the active `refresh()` joins the peer, sets `phase == CANCELLED`, keeps storage open, and allows a later `refresh()` to succeed.
9. **Retirement waits for actual stream join before closing cache:** Holding `awaitClosed()` on a gate while calling `closeAndJoin()` keeps `retiring` incomplete, `storage.closed == false`, and `storage.writes == 0` until the join gate completes, after which storage closes and `phase == CLOSED`.
10. **Retirement under enrollment mutex cancels waiting acceptance without deadlock:** Holding the mutex used by `withCurrent` after the peer replied, `closeAndJoin()` completes promptly (without deadlock), `storage.writes == 0`, `storage.closed == true`, `lastCompletedAt == null`.
11. **Timeout closes query and allows only a fresh round:** With `timeout = 100`, an unanswered query times out (via virtual time or tight timeout), writes `0`, joins peer once, sets `failure == TRANSPORT`; a fresh `refresh()` succeeds (`peers.size == 3`).
12. **Wrong signature and storage failure cannot advance completion:** (a) Reply signed by a wrong key fails with `INVALID_RESPONSE`, `writes == 0`, `lastCompletedAt == null`; (b) storage write failure fails with `STORAGE`, `lastCompletedAt == null`, empty proofs, and a subsequent `refresh()` returns `false` without opening a second peer.
13. **Unsettled cleanup keeps cache owned and blocks new operations:** If `closeAndJoin()` on the wire throws `IOException`, `refresh()` returns `false`, `storage.closed == false`, retained proof count is `1`, further `refresh()` throws `IllegalStateException`, retrying `closeAndJoin()` throws `IOException`; once wire cleanup succeeds, `closeAndJoin()` closes storage.
14. **Late opening transport is joined before retirement releases cache:** If `open` runs under `NonCancellable` and completes after `closeAndJoin()` starts, retirement waits until `open` releases and joins the late stream (`joins == 1`, `writes == 0`, `storage.closed == true`).
15. **Result for another query cannot reach cache:** Returning a signed `AuditExchange` result obtained for another session's query causes `refresh()` to return `false`, `writes == 0`, `lastCompletedAt == null`.
16. **Operation cannot retire itself or deadlock its parent job:** Calling `owner.closeAndJoin()` from inside `open` causes `refresh()` to return `false`, `writes == 0`, `storage.closed == false`; external `owner.closeAndJoin()` then closes storage.
17. **Failed cache closure cannot be mistaken for a released owner on retry:** If `storage.close()` throws `IOException` during `closeAndJoin()`, `storage.closed` stays `false`; clearing `failClose` and retrying `closeAndJoin()` throws `IllegalStateException` and keeps `storage.closed == false`.
