package app.fawen.clipnest

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.crypto.InMemoryKeyProvider
import app.fawen.clipnest.detection.ContentClassifier
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncChannelKind
import app.fawen.clipnest.model.SyncEnvelope
import app.fawen.clipnest.model.SyncSettings
import app.fawen.clipnest.storage.FileClipStore
import app.fawen.clipnest.storage.MediaFileStore
import app.fawen.clipnest.storage.UpsertOutcome
import app.fawen.clipnest.sync.EchoSuppressionCache
import app.fawen.clipnest.sync.IncomingRelayFrame
import app.fawen.clipnest.sync.LanFrameCodec
import app.fawen.clipnest.sync.LanFrameCodecException
import app.fawen.clipnest.sync.ReceiveSource
import app.fawen.clipnest.sync.RelayBlobClient
import app.fawen.clipnest.sync.RelayEndpoint
import app.fawen.clipnest.sync.RelayTransport
import app.fawen.clipnest.sync.SyncCoordinator
import app.fawen.clipnest.sync.SyncDiagnosticEvent
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okio.Buffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap

class RelayAndCoordinatorTests {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun copiedFileSuppressesTheSameBytesAcrossBufferBoundaries() {
        val data = ByteArray(131_073) { it.toByte() }
        val file = tempFolder.newFile("copied-media.bin").apply { writeBytes(data) }
        val cache = EchoSuppressionCache()
        cache.recordFile(file, "existing-id")
        assertTrue(cache.hasHash("existing-id"))
        assertTrue(cache.hasMedia(data))
        data[data.lastIndex] = 1
        assertFalse(cache.hasMedia(data))
    }

    @Test
    fun relayEndpointValidationMatchesSwift() {
        assertTrue(RelayEndpoint.isValid("wss://relay.example.test"))
        assertTrue(RelayEndpoint.isValid("https://relay.example.test"))
        assertTrue(RelayEndpoint.isValid("ws://localhost:8787"))
        assertTrue(RelayEndpoint.isValid("http://127.0.0.1:8787"))
        assertTrue(RelayEndpoint.isValid("ws://[::1]:8787"))

        assertFalse(RelayEndpoint.isValid("ws://example.com"))
        assertFalse(RelayEndpoint.isValid("http://example.com"))
        assertFalse(RelayEndpoint.isValid("wss://user:pass@example.com"))
        assertFalse(RelayEndpoint.isValid("ftp://example.com"))
        assertFalse(RelayEndpoint.isValid("not a url"))

        assertTrue(
            RelayEndpoint.allowsRedirect(
                "https://relay.example.test/recent",
                "https://relay.example.test/v2/recent"
            )
        )
        assertFalse(
            RelayEndpoint.allowsRedirect(
                "https://relay.example.test/recent",
                "https://evil.example.com/recent"
            )
        )
        assertFalse(
            RelayEndpoint.allowsRedirect(
                "https://localhost:443/recent",
                "http://localhost:80/recent"
            )
        )
    }

    @Test
    fun relayTransportParsingAndBackoff() {
        assertEquals(1_000L, RelayTransport.reconnectDelayMs(0))
        assertEquals(2_000L, RelayTransport.reconnectDelayMs(1))
        assertEquals(4_000L, RelayTransport.reconnectDelayMs(2))
        assertEquals(30_000L, RelayTransport.reconnectDelayMs(10))

        assertEquals(IncomingRelayFrame.Pong, RelayTransport.parseIncomingText("""{"type":"pong"}"""))
        assertEquals(IncomingRelayFrame.Ignored, RelayTransport.parseIncomingText("""{"type":"unknown"}"""))

        val crypto = E2EECrypto(InMemoryKeyProvider())
        val item = ClipItem(kind = ClipContentKind.TEXT, text = "hello", originDeviceID = "d1", originDeviceName = "Pixel")
        val env = crypto.seal(item, "d1")
        val json = ClipNestJson.json.encodeToString(env)
        val parsed = RelayTransport.parseIncomingText(json)
        assertTrue(parsed is IncomingRelayFrame.Envelope)
        assertEquals(env, (parsed as IncomingRelayFrame.Envelope).envelope)
    }

    @Test
    fun lanFrameCodecChunkedExtractionAndLimits() {
        val crypto = E2EECrypto(InMemoryKeyProvider())
        val env1 = crypto.seal(
            ClipItem(kind = ClipContentKind.TEXT, text = "first", originDeviceID = "d1", originDeviceName = "A"),
            "d1"
        )
        val env2 = crypto.seal(
            ClipItem(kind = ClipContentKind.TEXT, text = "second", originDeviceID = "d1", originDeviceName = "A"),
            "d1"
        )
        val f1 = LanFrameCodec.encode(env1)
        val f2 = LanFrameCodec.encode(env2)

        val stream = ByteArrayOutputStream()
        stream.write(f1, 0, 10)
        assertTrue(LanFrameCodec.extractFrames(stream).isEmpty())

        stream.write(f1, 10, f1.size - 10)
        stream.write(f2, 0, 6)
        val firstBatch = LanFrameCodec.extractFrames(stream)
        assertEquals(listOf(env1), firstBatch)

        stream.write(f2, 6, f2.size - 6)
        val secondBatch = LanFrameCodec.extractFrames(stream)
        assertEquals(listOf(env2), secondBatch)
        assertEquals(0, stream.size())

        try {
            LanFrameCodec.encodePayload(ByteArray(128), maxFrameSize = 64)
            fail("Expected FrameTooLarge")
        } catch (_: LanFrameCodecException.FrameTooLarge) {
            // expected
        }
    }

    @Test
    fun contentClassifierAndTrackingCleaner() {
        val url = "https://example.com/article?utm_source=x&id=42&spm=123&fbclid=abc#top"
        val res = ContentClassifier.classify(url)
        assertEquals(ClipContentKind.URL, res.kind)
        assertTrue("url" in res.tags)
        assertEquals("https://example.com/article?id=42#top", ContentClassifier.cleanTrackingParameters(url))

        val color = ContentClassifier.classify("#2563EB")
        assertEquals(ClipContentKind.COLOR, color.kind)

        val code = ContentClassifier.classify("482910")
        assertEquals(ClipContentKind.TEXT, code.kind)
        assertTrue("code" in code.tags)
    }

    @Test
    fun relayBlobClientAndCoordinatorEndToEndWithMockServer() = runTest {
        val blobs = ConcurrentHashMap<String, ByteArray>()
        val published = mutableListOf<String>()
        var lastAuthHeader: String? = null

        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                lastAuthHeader = request.getHeader(RelayBlobClient.ROOM_AUTH_HEADER)
                val path = request.path.orEmpty()
                return when {
                    path.startsWith("/blob/") && request.method == "PUT" -> {
                        blobs[path] = request.body.readByteArray()
                        MockResponse().setResponseCode(200).setBody("""{"ok":true}""")
                    }
                    path.startsWith("/blob/") && request.method == "GET" -> {
                        val data = blobs[path] ?: return MockResponse().setResponseCode(404)
                        MockResponse().setResponseCode(200).setBody(Buffer().write(data))
                    }
                    path.startsWith("/publish") && request.method == "POST" -> {
                        published.add(request.body.readUtf8())
                        MockResponse().setResponseCode(200).setBody("""{"ok":true}""")
                    }
                    path.startsWith("/recent") && request.method == "GET" -> {
                        val json = """{"ok":true,"envelopes":[${published.joinToString(",")}]}"""
                        MockResponse().setResponseCode(200).setBody(json)
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()

        try {
            val baseUrl = server.url("/").toString().trimEnd('/')
            val sharedKey = InMemoryKeyProvider()
            val cryptoA = E2EECrypto(sharedKey)
            val cryptoB = E2EECrypto(sharedKey)

            val storeA = FileClipStore(tempFolder.newFile("clips-a.json"))
            val mediaA = MediaFileStore(tempFolder.newFolder("media-a"))
            val storeB = FileClipStore(tempFolder.newFile("clips-b.json"))
            val mediaB = MediaFileStore(tempFolder.newFolder("media-b"))

            val coordA = SyncCoordinator("dev-a", "Phone A", storeA, mediaA, cryptoA)
            val coordB = SyncCoordinator("dev-b", "Phone B", storeB, mediaB, cryptoB)

            val settings = SyncSettings(
                isLanEnabled = false,
                isRelayEnabled = true,
                relayBaseUrl = baseUrl
            )
            coordA.start(settings)
            coordB.start(settings)

            // 1. Secret clipnest-key: text must be excluded
            val secretReport = coordA.captureLocalText("clipnest-key:SECRET123")
            assertNotNull(secretReport.skippedReason)
            assertTrue(storeA.list().isEmpty())

            // 2. Capture normal text -> publishes via HTTP /publish with X-ClipNest-Room-Auth
            val textReport = coordA.captureLocalText("Hello from Android!")
            assertTrue(textReport.sentViaRelay)
            assertEquals(cryptoA.deriveRoomAuthToken(), lastAuthHeader)

            // 3. Large media (>384 KiB) -> encrypted blob upload with AAD + envelope publish
            val largeBytes = ByteArray(400 * 1024) { (it % 251).toByte() }
            val mediaReport = coordA.captureLocalMedia(
                kind = ClipContentKind.IMAGE,
                data = largeBytes,
                fileName = "big.jpg",
                mimeType = "image/jpeg"
            )
            assertTrue(mediaReport.sentViaRelay)
            assertEquals(1, blobs.size)

            // 4. Device B pulls recent -> decrypts both text and large media blob + verifies hash
            val pulled = coordB.pullRecentFromRelay()
            assertEquals(2, pulled)
            val itemsB = storeB.list()
            assertEquals(2, itemsB.size)

            val remoteMedia = itemsB.first { it.kind == ClipContentKind.IMAGE }
            val downloadedFile = coordB.ensureLocalMediaFile(remoteMedia)
            assertNotNull(downloadedFile)
            assertArrayEquals(largeBytes, downloadedFile!!.readBytes())

            // 5. Wrong-key envelope must be rejected and trigger keyMismatchWarning
            val foreignCrypto = E2EECrypto(InMemoryKeyProvider())
            val foreignItem = ClipItem(kind = ClipContentKind.TEXT, text = "bad", originDeviceID = "dev-c", originDeviceName = "Evil")
            val forgedEnvelope = foreignCrypto.seal(foreignItem, "dev-c")
                .copy(roomID = cryptoB.deriveRoomID())
            assertNull(coordB.handleIncoming(forgedEnvelope, SyncChannelKind.RELAY))
            assertTrue(coordB.keyMismatchWarning.value)

            // 6. Media path traversal guard
            assertNull(mediaB.fileFor("../clips-b.json"))

            coordA.stop()
            coordB.stop()
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun lanV2HandshakeRejectsWrongPskAndTransfersTextAndImageWithoutRelay() = runTest {
        val sharedKey = ByteArray(32) { (it * 13 + 5).toByte() }
        val wrongKey = ByteArray(32) { (it * 7 + 1).toByte() }
        val cryptoA = E2EECrypto(InMemoryKeyProvider(sharedKey))
        val cryptoB = E2EECrypto(InMemoryKeyProvider(sharedKey))
        val wrongCrypto = E2EECrypto(InMemoryKeyProvider(wrongKey))

        // 1. Unit-level CNL2 handshake, authentication & tamper checks
        val psk = cryptoA.transportCredentials().lan.preSharedKey
        val badPsk = wrongCrypto.transportCredentials().lan.preSharedKey
        val clientHello = app.fawen.clipnest.sync.LanV2Protocol.makeClientHello(psk)
        assertEquals(app.fawen.clipnest.sync.LanV2Protocol.HELLO_BYTES, clientHello.wireMessage.size)

        var rejectedBadPsk = false
        try {
            app.fawen.clipnest.sync.LanV2Protocol.processClientHello(clientHello.wireMessage, badPsk)
        } catch (_: app.fawen.clipnest.sync.LanV2Exception) {
            rejectedBadPsk = true
        }
        assertTrue(rejectedBadPsk)

        val serverRes = app.fawen.clipnest.sync.LanV2Protocol.processClientHello(clientHello.wireMessage, psk)
        val clientSess = app.fawen.clipnest.sync.LanV2Protocol.finishClientHandshake(
            clientHello,
            serverRes.serverHelloWire,
            psk
        )
        val payload = "CNL2 Android direct payload".toByteArray(Charsets.UTF_8)
        val framed = clientSess.sealFramedRecord(payload)
        val body = framed.copyOfRange(4, framed.size)
        assertArrayEquals(payload, serverRes.session.openRecordBody(body))

        val tampered = body.copyOf()
        tampered[0] = (tampered[0].toInt() xor 0xFF).toByte()
        var rejectedTamper = false
        try {
            serverRes.session.openRecordBody(tampered)
        } catch (_: app.fawen.clipnest.sync.LanV2Exception) {
            rejectedTamper = true
        }
        assertTrue(rejectedTamper)

        // 2. End-to-end LAN-only (Relay OFF) sync between two Android SyncCoordinators over real loopback TCP
        val storeA = FileClipStore(tempFolder.newFile("lan-a.json"))
        val storeB = FileClipStore(tempFolder.newFile("lan-b.json"))
        val mediaA = MediaFileStore(tempFolder.newFolder("lan-media-a"))
        val mediaB = MediaFileStore(tempFolder.newFolder("lan-media-b"))

        val coordA = SyncCoordinator("android-lan-a", "Pixel A", storeA, mediaA, cryptoA)
        val coordB = SyncCoordinator("android-lan-b", "Pixel B", storeB, mediaB, cryptoB)
        try {
            val lanOnly = SyncSettings(isLanEnabled = true, isRelayEnabled = false)
            coordA.start(lanOnly)
            coordB.start(lanOnly)

            assertTrue(coordB.lanListeningPort > 0)
            coordA.connectLanPeer("127.0.0.1", coordB.lanListeningPort)

            val textReport = coordA.captureLocalText("Direct LAN text with Relay OFF!")
            assertTrue(textReport.sentViaLan)
            assertFalse(textReport.sentViaRelay)

            val imageBytes = ByteArray(48 * 1024) { (it % 239).toByte() }
            val imgReport = coordB.captureLocalMedia(
                kind = ClipContentKind.IMAGE,
                data = imageBytes,
                fileName = "lan-photo.jpg",
                mimeType = "image/jpeg"
            )
            assertTrue(imgReport.sentViaLan)
            assertFalse(imgReport.sentViaRelay)

            // Wait briefly for loopback IO delivery
            val deadline = System.currentTimeMillis() + 3_000L
            while (System.currentTimeMillis() < deadline) {
                val aItems = storeA.list()
                val bItems = storeB.list()
                if (bItems.any { it.id == textReport.item.id } &&
                    aItems.any { it.id == imgReport.item.id && it.localMediaFileName != null }
                ) {
                    break
                }
                Thread.sleep(20L)
            }

            assertTrue(storeB.list().any { it.id == textReport.item.id && it.text == "Direct LAN text with Relay OFF!" })
            val receivedImg = storeA.list().firstOrNull { it.id == imgReport.item.id }
            assertNotNull(receivedImg)
            val savedFile = coordA.ensureLocalMediaFile(receivedImg!!)
            assertNotNull(savedFile)
            assertArrayEquals(imageBytes, savedFile!!.readBytes())
        } finally {
            coordA.stop()
            coordB.stop()
        }
    }

    @Test
    fun historyRecoversValidItemsAndKeepsPinsOutsideTheQuota() = runTest {
        val file = tempFolder.newFile("recovery.json")
        val old = ClipItem(kind = ClipContentKind.TEXT, text = "old", originDeviceID = "a",
            originDeviceName = "A", isPinned = true, createdAt = Instant.parse("2026-01-01T00:00:00Z"))
        val encoded = app.fawen.clipnest.model.ClipNestJson.json.encodeToString(ClipItem.serializer(), old)
        val damaged = "[$encoded,{}]"
        file.writeText(damaged)
        val store = FileClipStore(file) { 1 }
        assertEquals(old.id, store.list().single().id)
        val fresh = ClipItem(kind = ClipContentKind.TEXT, text = "new", originDeviceID = "b", originDeviceName = "B")
        store.upsert(fresh)
        assertEquals(listOf(old.id, fresh.id), store.list().map { it.id })
        assertEquals(fresh.id, store.latestActiveItem()?.id)
        val backup = file.parentFile!!.listFiles()!!.single { it.name.startsWith("clips-recovery-") }
        assertEquals(damaged, backup.readText())
        store.togglePin(old.id)
        assertEquals(fresh.id, FileClipStore(file).list().single().id)
    }

    @Test
    fun fileClipStorePreservesOriginalOriginAndFiltersByDevice() = runTest {
        val store = FileClipStore(tempFolder.newFile("origin-test.json"))
        val t0 = Instant.now().minusSeconds(20)
        val tPlus5s = t0.plusSeconds(5)
        val tPlus10s = t0.plusSeconds(10)

        val macItem = ClipItem(
            kind = ClipContentKind.TEXT,
            text = "From Mac",
            originDeviceID = "mac-1",
            originDeviceName = "MacBook Pro",
            createdAt = t0,
            updatedAt = t0
        )
        assertTrue(store.upsert(macItem) is UpsertOutcome.Inserted)

        // Later local echo with identical contentHash must NEVER overwrite origin to local device
        val localEcho = ClipItem(
            kind = ClipContentKind.TEXT,
            text = "From Mac",
            originDeviceID = "android-local",
            originDeviceName = "Pixel",
            createdAt = tPlus10s,
            updatedAt = tPlus10s
        )
        val echoOutcome = store.upsert(localEcho)
        assertTrue(echoOutcome is UpsertOutcome.IgnoredDuplicate)
        assertEquals("mac-1", (echoOutcome as UpsertOutcome.IgnoredDuplicate).existing.originDeviceID)

        // Same-UUID update preserves original non-empty origin
        val sameIdUpdate = macItem.copy(
            originDeviceID = "hijack-dev",
            originDeviceName = "Hijack",
            isPinned = true,
            updatedAt = tPlus10s
        )
        val updateOutcome = store.upsert(sameIdUpdate)
        assertTrue(updateOutcome is UpsertOutcome.Updated)
        assertEquals("mac-1", (updateOutcome as UpsertOutcome.Updated).item.originDeviceID)
        assertEquals("MacBook Pro", updateOutcome.item.originDeviceName)

        // Out-of-order cross-device dedup within 30s adopts earlier creator
        val laterB = ClipItem(
            kind = ClipContentKind.TEXT,
            text = "Out of order",
            originDeviceID = "dev-b",
            originDeviceName = "Phone B",
            createdAt = tPlus5s,
            updatedAt = tPlus5s
        )
        assertTrue(store.upsert(laterB) is UpsertOutcome.Inserted)
        val earlierA = ClipItem(
            kind = ClipContentKind.TEXT,
            text = "Out of order",
            originDeviceID = "dev-a",
            originDeviceName = "Mac A",
            createdAt = t0,
            updatedAt = t0
        )
        val deduped = store.upsert(earlierA)
        assertTrue(deduped is UpsertOutcome.Updated)
        assertEquals(earlierA.id, (deduped as UpsertOutcome.Updated).item.id)
        assertEquals("dev-a", deduped.item.originDeviceID)

        // listDevices() and list(originDeviceID=...)
        val devices = store.listDevices()
        assertEquals(2, devices.size)
        val macOnly = store.list(originDeviceID = "mac-1")
        assertEquals(1, macOnly.size)
        assertEquals("From Mac", macOnly[0].text)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun syncCoordinatorBatchesPullWithSinceAndLimitAndSuppressesEchoAndClockSkew() = runTest {
        val published = mutableListOf<String>()
        val recentPaths = mutableListOf<String>()

        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path.orEmpty()
                return when {
                    path.startsWith("/recent") && request.method == "GET" -> {
                        recentPaths.add(path)
                        val json = """{"ok":true,"envelopes":[${published.joinToString(",")}]}"""
                        MockResponse().setResponseCode(200).setBody(json)
                    }
                    else -> MockResponse().setResponseCode(404)
                }
            }
        }
        server.start()

        try {
            val baseUrl = server.url("/").toString().trimEnd('/')
            val sharedKey = InMemoryKeyProvider()
            val cryptoA = E2EECrypto(sharedKey)
            val cryptoB = E2EECrypto(sharedKey)
            val storeB = FileClipStore(tempFolder.newFile("batch-b.json"))
            val mediaB = MediaFileStore(tempFolder.newFolder("batch-media-b"))
            val coordB = SyncCoordinator("dev-b", "Phone B", storeB, mediaB, cryptoB)

            val receivedEvents = mutableListOf<SyncDiagnosticEvent.RemoteItemReceived>()
            val collector = backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
                coordB.events.collect { ev ->
                    if (ev is SyncDiagnosticEvent.RemoteItemReceived) {
                        receivedEvents.add(ev)
                    }
                }
            }

            coordB.start(SyncSettings(isLanEnabled = false, isRelayEnabled = true, relayBaseUrl = baseUrl))

            val now = Instant.now()
            for (i in 1..4) {
                val created = if (i == 4) now.plusSeconds(3600) else now.minusSeconds((10 - i).toLong())
                val item = ClipItem(
                    kind = ClipContentKind.TEXT,
                    text = "Pull item #$i",
                    originDeviceID = "dev-a",
                    originDeviceName = "Mac A",
                    createdAt = created,
                    updatedAt = created
                )
                val env = cryptoA.seal(item, "dev-a").copy(sentAt = now.minusSeconds((10 - i).toLong()))
                published.add(ClipNestJson.json.encodeToString(env))
            }

            val pulled = coordB.pullFromEnabledChannels()
            assertEquals(4, pulled)
            assertTrue(recentPaths.first().contains("limit=8"))
            assertEquals(1, receivedEvents.size)
            assertEquals("Pull item #4", receivedEvents[0].item.text)
            assertEquals(ReceiveSource.BACKFILL, receivedEvents[0].source)
            assertFalse(receivedEvents[0].item.createdAt.isAfter(Instant.now().plusSeconds(6)))

            // Echo suppression prevents re-capturing remote-accepted content
            val echoReport = coordB.captureLocalText("Pull item #4")
            assertNotNull(echoReport.skippedReason)

            // Subsequent pull includes since cursor
            coordB.pullFromEnabledChannels()
            assertTrue(recentPaths.last().contains("since="))

            collector.cancel()
            coordB.stop()
        } finally {
            server.shutdown()
        }
    }
}
