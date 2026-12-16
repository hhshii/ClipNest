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
import app.fawen.clipnest.sync.IncomingRelayFrame
import app.fawen.clipnest.sync.LanFrameCodec
import app.fawen.clipnest.sync.LanFrameCodecException
import app.fawen.clipnest.sync.RelayBlobClient
import app.fawen.clipnest.sync.RelayEndpoint
import app.fawen.clipnest.sync.RelayTransport
import app.fawen.clipnest.sync.SyncCoordinator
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
import java.util.concurrent.ConcurrentHashMap

class RelayAndCoordinatorTests {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun relayEndpointValidationMatchesSwift() {
        assertTrue(RelayEndpoint.isValid("wss://clipnest-relay.fawen.workers.dev"))
        assertTrue(RelayEndpoint.isValid("https://clipnest-relay.fawen.workers.dev"))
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
                "https://clipnest-relay.fawen.workers.dev/recent",
                "https://clipnest-relay.fawen.workers.dev/v2/recent"
            )
        )
        assertFalse(
            RelayEndpoint.allowsRedirect(
                "https://clipnest-relay.fawen.workers.dev/recent",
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
}
