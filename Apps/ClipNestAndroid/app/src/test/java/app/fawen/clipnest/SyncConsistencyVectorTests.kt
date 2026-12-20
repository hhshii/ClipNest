package app.fawen.clipnest

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.crypto.InMemoryKeyProvider
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.HybridLogicalClock
import app.fawen.clipnest.model.SyncChannelKind
import app.fawen.clipnest.storage.FileClipStore
import app.fawen.clipnest.storage.MediaFileStore
import app.fawen.clipnest.sync.SyncCoordinator
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.Base64

@Serializable
private data class SyncConsistencyVectors(
    val version: Int,
    val hashVectors: List<HashVector>,
    val mediaHashMatchVectors: List<MediaHashMatchVector>,
    val secretExclusionVectors: SecretExclusionVectors,
    val hlcOrderVectors: List<HlcOrderVector>,
    val convergenceScenarios: List<ConvergenceScenario>
) {
    @Serializable
    data class HashVector(
        val name: String,
        val kind: String,
        val text: String? = null,
        val payloadBase64: String? = null,
        val expectedContentHash: String
    )

    @Serializable
    data class MediaHashMatchVector(
        val name: String,
        val kind: String,
        val text: String? = null,
        val contentHash: String,
        val payloadBase64: String,
        val expectedMatch: Boolean
    )

    @Serializable
    data class SecretExclusionVectors(
        val excluded: List<String>,
        val allowed: List<String>
    )

    @Serializable
    data class HlcOrderVector(
        val name: String,
        val lhs: String,
        val rhs: String,
        val expectedSign: Int
    )

    @Serializable
    data class EventSpec(
        val id: String,
        val kind: String,
        val text: String? = null,
        val contentHash: String,
        val originDeviceID: String,
        val originDeviceName: String,
        val isPinned: Boolean,
        val tags: List<String> = emptyList(),
        val remoteBlobID: String? = null,
        val createdOffsetSec: Long,
        val updatedOffsetSec: Long,
        val deletedOffsetSec: Long? = null,
        val hlcTimestamp: String? = null
    )

    @Serializable
    data class ExpectedItemSpec(
        val id: String,
        val originDeviceID: String,
        val originDeviceName: String,
        val isPinned: Boolean,
        val tags: List<String> = emptyList(),
        val remoteBlobID: String? = null,
        val createdOffsetSec: Long
    )

    @Serializable
    data class ConvergenceScenario(
        val name: String,
        val description: String,
        val events: Map<String, EventSpec>,
        val permutations: List<List<String>>,
        val expectedActive: List<ExpectedItemSpec>,
        val expectedDeletedIDs: List<String>? = null
    )
}

class SyncConsistencyVectorTests {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun loadVectors(): SyncConsistencyVectors {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        var vectorsFile: File? = null
        repeat(6) {
            if (vectorsFile == null && dir != null) {
                val candidate = File(dir, "docs/sync-consistency-vectors.json")
                if (candidate.isFile) {
                    vectorsFile = candidate
                }
                dir = dir?.parentFile
            }
        }
        val file = requireNotNull(vectorsFile) {
            "Could not locate docs/sync-consistency-vectors.json from ${System.getProperty("user.dir")}"
        }
        return ClipNestJson.json.decodeFromString(
            SyncConsistencyVectors.serializer(),
            file.readText(Charsets.UTF_8)
        )
    }

    private fun parseKind(raw: String): ClipContentKind =
        ClipContentKind.values().first { it.rawValue == raw }

    @Test
    fun hashMediaSecretAndHlcVectorsMatchSharedSpec() {
        val vectors = loadVectors()
        assertEquals(1, vectors.version)

        for (hv in vectors.hashVectors) {
            val payload = hv.payloadBase64?.let { Base64.getDecoder().decode(it) }
            val actual = ClipItem.computeHash(parseKind(hv.kind), hv.text, payload)
            assertEquals("hashVector ${hv.name}", hv.expectedContentHash, actual)
        }

        for (mv in vectors.mediaHashMatchVectors) {
            val payload = Base64.getDecoder().decode(mv.payloadBase64)
            val item = ClipItem(
                kind = parseKind(mv.kind),
                text = mv.text,
                contentHash = mv.contentHash,
                originDeviceID = "dev-a",
                originDeviceName = "Mac"
            )
            assertEquals("mediaHashMatch ${mv.name}", mv.expectedMatch, item.matchesMediaHash(payload))
        }

        for (text in vectors.secretExclusionVectors.excluded) {
            assertTrue("expected secret excluded: $text", ClipItem.isExcludedSecretText(text))
        }
        for (text in vectors.secretExclusionVectors.allowed) {
            assertFalse("expected non-secret allowed: $text", ClipItem.isExcludedSecretText(text))
        }

        for (hv in vectors.hlcOrderVectors) {
            val cmp = HybridLogicalClock.compare(hv.lhs, hv.rhs)
            val sign = when {
                cmp < 0 -> -1
                cmp > 0 -> 1
                else -> 0
            }
            assertEquals("hlcOrder ${hv.name}", hv.expectedSign, sign)
        }
    }

    @Test
    fun convergenceScenariosConvergeUnderEveryPermutation() = runTest {
        val vectors = loadVectors()
        val base = Instant.now().truncatedTo(ChronoUnit.SECONDS).minusSeconds(600)

        for (scenario in vectors.convergenceScenarios) {
            for ((permIdx, perm) in scenario.permutations.withIndex()) {
                val ctx = "${scenario.name} [${perm.joinToString(",")}]"
                val store = FileClipStore(tempFolder.newFile("${scenario.name}-$permIdx.json"))

                for (key in perm) {
                    val ev = requireNotNull(scenario.events[key]) { "missing event $key in $ctx" }
                    val item = ClipItem(
                        id = ev.id,
                        kind = parseKind(ev.kind),
                        text = ev.text,
                        remoteBlobID = ev.remoteBlobID,
                        contentHash = ev.contentHash,
                        originDeviceID = ev.originDeviceID,
                        originDeviceName = ev.originDeviceName,
                        isPinned = ev.isPinned,
                        tags = ev.tags,
                        createdAt = base.plusSeconds(ev.createdOffsetSec),
                        updatedAt = base.plusSeconds(ev.updatedOffsetSec),
                        deletedAt = ev.deletedOffsetSec?.let { base.plusSeconds(it) },
                        hlcTimestamp = ev.hlcTimestamp
                    )
                    store.upsert(item)
                }

                val actual = store.list()
                assertEquals("active count in $ctx", scenario.expectedActive.size, actual.size)

                for (i in scenario.expectedActive.indices) {
                    val exp = scenario.expectedActive[i]
                    val got = actual[i]
                    assertEquals("id in $ctx[$i]", exp.id.lowercase(), got.id.lowercase())
                    assertEquals("originDeviceID in $ctx[$i]", exp.originDeviceID, got.originDeviceID)
                    assertEquals("originDeviceName in $ctx[$i]", exp.originDeviceName, got.originDeviceName)
                    assertEquals("isPinned in $ctx[$i]", exp.isPinned, got.isPinned)
                    assertEquals("tags in $ctx[$i]", exp.tags, got.tags)
                    assertEquals("remoteBlobID in $ctx[$i]", exp.remoteBlobID, got.remoteBlobID)
                    assertEquals("createdAt in $ctx[$i]", base.plusSeconds(exp.createdOffsetSec), got.createdAt)
                }

                for (delID in scenario.expectedDeletedIDs.orEmpty()) {
                    assertNull("active item should be null for $delID in $ctx", store.item(delID, includeDeleted = false))
                    val tomb = store.item(delID, includeDeleted = true)
                    assertNotNull("tombstone should exist for $delID in $ctx", tomb)
                    assertTrue("tombstone.isDeleted in $ctx", tomb!!.isDeleted)
                }
            }
        }
    }

    @Test
    fun coordinatorHandlesRemoteTombstoneForOwnItemAndAntiResurrection() = runTest {
        val sharedKey = InMemoryKeyProvider()
        val cryptoA = E2EECrypto(sharedKey)
        val cryptoB = E2EECrypto(sharedKey)

        val storeA = FileClipStore(tempFolder.newFile("coord-tomb-a.json"))
        val mediaA = MediaFileStore(tempFolder.newFolder("coord-media-a"))
        val coordA = SyncCoordinator("android-a", "Pixel A", storeA, mediaA, cryptoA)

        // Device A captures a local text item
        val report = coordA.captureLocalText("Delete me from Mac")
        val orig = report.item
        assertEquals(1, storeA.list().size)

        // Remote Device B sends a tombstone for Device A's item (originDeviceID is still android-a!)
        val now = Instant.now()
        val tombstone = orig.copy(
            text = null,
            isPinned = false,
            tags = emptyList(),
            deletedAt = now,
            updatedAt = now.plusSeconds(2),
            hlcTimestamp = HybridLogicalClock("mac-b").tick(now.plusSeconds(2))
        )
        val tombEnv = cryptoB.seal(tombstone, "mac-b")
        val handled = coordA.handleIncoming(tombEnv, SyncChannelKind.RELAY)
        assertNotNull(handled)
        assertTrue(handled!!.isDeleted)
        assertTrue(storeA.list().isEmpty())

        // Stale replay of original from another channel must NOT resurrect the item
        val staleEnv = cryptoB.seal(orig, "mac-b")
        assertNull(coordA.handleIncoming(staleEnv, SyncChannelKind.LAN))
        assertTrue(storeA.list().isEmpty())
    }

    @Test
    fun coordinatorTogglePinAndSyncConvergesBackToOriginAndPreservesLocalMedia() = runTest {
        val sharedKey = InMemoryKeyProvider()
        val cryptoA = E2EECrypto(sharedKey)
        val cryptoB = E2EECrypto(sharedKey)

        val storeA = FileClipStore(tempFolder.newFile("coord-pin-a.json"))
        val mediaA = MediaFileStore(tempFolder.newFolder("coord-pin-media-a"))
        val coordA = SyncCoordinator("android-a", "Pixel A", storeA, mediaA, cryptoA)

        val imgBytes = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 1, 2, 3, 4)
        val cap = coordA.captureLocalMedia(
            kind = ClipContentKind.IMAGE,
            data = imgBytes,
            fileName = "shot.png",
            mimeType = "image/png"
        )
        val localFileA = requireNotNull(cap.item.localMediaFileName)

        // Remote Device B pins A's item (without localMediaFileName) and sends isBackfill=true update
        val now = Instant.now()
        val pinUpdate = cap.item.copy(
            localMediaFileName = null,
            payloadData = null,
            isPinned = true,
            updatedAt = now.plusSeconds(2),
            hlcTimestamp = HybridLogicalClock("mac-b").tick(now.plusSeconds(2))
        )
        val pinEnv = cryptoB.seal(pinUpdate, "mac-b").copy(isBackfill = true)
        val appliedPin = coordA.handleIncoming(pinEnv, SyncChannelKind.LAN)
        assertNotNull(appliedPin)
        assertTrue(appliedPin!!.isPinned)
        assertEquals("android-a", appliedPin.originDeviceID)
        assertEquals(localFileA, appliedPin.localMediaFileName)

        // Remote Device B unpins in the same second with strictly newer HLC
        val unpinUpdate = pinUpdate.copy(
            isPinned = false,
            hlcTimestamp = HybridLogicalClock("mac-b").let { clk ->
                clk.receive(pinUpdate.hlcTimestamp!!, now.plusSeconds(2))
                clk.tick(now.plusSeconds(2))
            }
        )
        val unpinEnv = cryptoB.seal(unpinUpdate, "mac-b").copy(isBackfill = true)
        val appliedUnpin = coordA.handleIncoming(unpinEnv, SyncChannelKind.LAN)
        assertNotNull(appliedUnpin)
        assertFalse(appliedUnpin!!.isPinned)
        assertEquals(localFileA, appliedUnpin.localMediaFileName)
    }
}
