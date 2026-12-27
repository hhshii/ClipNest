package app.fawen.clipnest

import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.crypto.E2EECrypto.Companion.toHexLower
import app.fawen.clipnest.crypto.E2EEException
import app.fawen.clipnest.crypto.InMemoryKeyProvider
import app.fawen.clipnest.model.ClipContentKind
import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import app.fawen.clipnest.sync.LanDiscoveryManager
import app.fawen.clipnest.sync.LanFrameCodec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.InetAddress
import java.time.Instant
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Byte-for-byte cross-platform verification against Swift-verified `docs/test-vectors.json`
 * (commit 5eafad50a803ab551df96a6aae1455ba35c70f73).
 */
class ProtocolVectorTests {

    companion object {
        private const val PASSPHRASE = "clipnest-test-passphrase-2026"
        private const val ITERATIONS = 600_000

        private const val EXPECTED_MASTER_KEY_HEX =
            "d4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40"
        private const val EXPECTED_MASTER_KEY_B64 =
            "1LHbT6ol8745eaA9iI+7Qg0Lzl72iOe0cOg/QBu4TEA="
        private const val EXPECTED_ENC_KEY_HEX =
            "fbda47d6950a5135060a21ddb5a22adfaabf92c20c6501abc92e5bec7771207a"
        private const val EXPECTED_BLOB_KEY_HEX =
            "fc2a284f5e310c9c450d06738293633df44d88f9b1554189687db035737cd2cc"
        private const val EXPECTED_ROOM_AUTH_TOKEN =
            "acaa56c603c20619b06037676ae9cebe91eaccd562d3ec3596cf885f91e218c5"
        private const val EXPECTED_ROOM_ID =
            "914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c"
        private const val EXPECTED_ROOM_FINGERPRINT = "914CE359"
        private const val EXPECTED_LAN_ROOM_TAG = "2681ba461ae0"
        private const val EXPECTED_LAN_PSK_HEX =
            "9425d253b44a575aef2b0fe3f2c835ee716899c9bab052c51616b0ad57c2fde7"

        private const val TEXT_ITEM_CANONICAL_JSON =
            """{"contentHash":"24b617fa42b6a6023bec7c8850a7e084695bd8886c3cf310e4e32f8f9e1bab04","createdAt":"2026-04-01T12:34:56Z","id":"A1B2C3D4-E5F6-4789-ABCD-EF0123456789","isPinned":true,"kind":"text","originDeviceID":"device-mac-test-01","originDeviceName":"MacBook Pro","tags":["greeting","test"],"text":"Hello ClipNest 剪存 2026!","updatedAt":"2026-04-01T12:35:00Z"}"""
        private const val TEXT_ITEM_HASH =
            "24b617fa42b6a6023bec7c8850a7e084695bd8886c3cf310e4e32f8f9e1bab04"
        private const val TEXT_ENVELOPE_NONCE_HEX = "000102030405060708090a0b"
        private const val TEXT_ENVELOPE_CIPHERTEXT_B64 =
            "AAECAwQFBgcICQoLescOTprfOkTDqP9dIhauyWHkSPVx2TclKZCA1VSFEtIhSBymte92cSigaYVLV12XPuHGFotCNviIgysAC36A6d4vy2hSx7jgZljJXdc0ZSdXuSUpov2MZuLdQPDw7FGI0iUWVy4eL2XkGF2kE5F9VBGVHgyZIAKFbr9gkeJWujjnAi7cLJwbq2qPZc3JTg46MVymox4nXYtElfcdbQVMJF6TkJ8s65OSutBP7x7AOpk8Ltfad8DwSmUKg4L/YVeY8MQoZZv2Q+8yF6VinXW5ucRC2tZoEOJZpomSReb052uA4cjLeuoiOrBeq425huHy4pG9UIzWtnB8J9c2weJr4QVb5vEhYiuNYvzIEWdo7/ZzUDHZ3/GhsGviki45TEH42xz/cvsIFaeMMEjRFLoUexZfgt74lmc8MmvsPV7CD+fXKlHl9nB91HmF2LQ2TQQKt6JKt3R4k0AaNRVeqKWsFufRJsUJUW7NKGTwnptUCF33mgLvqsWa7DA="
        private const val TEXT_ENVELOPE_CANONICAL_JSON =
            """{"ciphertext":"$TEXT_ENVELOPE_CIPHERTEXT_B64","messageID":"11112222-3333-4444-5555-666677778888","roomID":"914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c","senderDeviceID":"device-mac-test-01","sentAt":"2026-04-01T12:35:01Z","version":1}"""
        private const val TEXT_LAN_FRAME_B64 =
            "AAAC2nsiY2lwaGVydGV4dCI6IkFBRUNBd1FGQmdjSUNRb0xlc2NPVHByZk9rVERxUDlkSWhhdXlXSGtTUFZ4MlRjbEtaQ0ExVlNGRXRJaFNCeW10ZTkyY1NpZ2FZVkxWMTJYUHVIR0ZvdENOdmlJZ3lzQUMzNkE2ZDR2eTJoU3g3amdabGpKWGRjMFpTZFh1U1Vwb3YyTVp1TGRRUER3N0ZHSTBpVVdWeTRlTDJYa0dGMmtFNUY5VkJHVkhneVpJQUtGYnI5Z2tlSld1ampuQWk3Y0xKd2JxMnFQWmMzSlRnNDZNVnltb3g0blhZdEVsZmNkYlFWTUpGNlRrSjhzNjVPU3V0QlA3eDdBT3BrOEx0ZmFkOER3U21VS2c0TC9ZVmVZOE1Rb1padjJRKzh5RjZWaW5YVzV1Y1JDMnRab0VPSlpwb21TUmViMDUydUE0Y2pMZXVvaU9yQmVxNDI1aHVIeTRwRzlVSXpXdG5COEo5YzJ3ZUpyNFFWYjV2RWhZaXVOWXZ6SUVXZG83L1p6VURIWjMvR2hzR3Zpa2k0NVRFSDQyeHovY3ZzSUZhZU1NRWpSRkxvVWV4WmZndDc0bG1jOE1tdnNQVjdDRCtmWEtsSGw5bkI5MUhtRjJMUTJUUVFLdDZKS3QzUjRrMEFhTlJWZXFLV3NGdWZSSnNVSlVXN05LR1R3bnB0VUNGMzNtZ0x2cXNXYTdEQT0iLCJtZXNzYWdlSUQiOiIxMTExMjIyMi0zMzMzLTQ0NDQtNTU1NS02NjY2Nzc3Nzg4ODgiLCJyb29tSUQiOiI5MTRjZTM1OTllYTc4ZmM2ODQxYjZhNDEzZTA3MjQxZmM3OWRlMDgwZmFkZDRiM2MiLCJzZW5kZXJEZXZpY2VJRCI6ImRldmljZS1tYWMtdGVzdC0wMSIsInNlbnRBdCI6IjIwMjYtMDQtMDFUMTI6MzU6MDFaIiwidmVyc2lvbiI6MX0="

        private const val BLOB_ID = "99998888-7777-4666-8555-444433332222"
        private const val BLOB_PLAINTEXT_B64 = "iVBORw0KGgoAAQIDBAUGBxAgMEBQYHCA3q2+78r+ur4="
        private const val BLOB_CONTENT_HASH =
            "4a127be6ea1161ac3db05323387d1c6bcf434de61fb75ee2eb4c924df5a0cfff"
        private const val BLOB_AAD_UTF8 =
            "clipnest.blob:914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c:99998888-7777-4666-8555-444433332222"
        private const val BLOB_NONCE_HEX = "101112131415161718191a1b"
        private const val BLOB_CIPHERTEXT_B64 =
            "EBESExQVFhcYGRobp8KD9BRO24ODXaQdxuifUiD6JJcxN81thqCXIcwwICiZDOGaexc358r5b1bRuKs0"

        private fun hexToBytes(hex: String): ByteArray {
            require(hex.length % 2 == 0)
            return ByteArray(hex.length / 2) { i ->
                hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
        }
    }

    @Test
    fun kdfVectorsMatchSwiftByteForByte() {
        val masterKey = E2EECrypto.deriveMasterKeyData(PASSPHRASE, ITERATIONS)
        assertEquals(EXPECTED_MASTER_KEY_HEX, masterKey.toHexLower())
        assertEquals(EXPECTED_MASTER_KEY_B64, Base64.getEncoder().encodeToString(masterKey))

        val crypto = E2EECrypto(InMemoryKeyProvider(masterKey))
        assertEquals(EXPECTED_MASTER_KEY_B64, crypto.exportMasterKeyBase64())
        assertEquals(EXPECTED_ENC_KEY_HEX, E2EECrypto.deriveEncryptionKey(masterKey).toHexLower())
        assertEquals(EXPECTED_BLOB_KEY_HEX, E2EECrypto.deriveBlobKey(masterKey).toHexLower())
        assertEquals(EXPECTED_ROOM_AUTH_TOKEN, crypto.deriveRoomAuthToken())
        assertEquals(EXPECTED_ROOM_ID, crypto.deriveRoomID())
        assertEquals(EXPECTED_ROOM_FINGERPRINT, crypto.roomFingerprint())
        assertEquals(EXPECTED_LAN_ROOM_TAG, crypto.lanRoomTag())
        assertEquals(EXPECTED_LAN_PSK_HEX, crypto.transportCredentials().lan.preSharedKey.toHexLower())
    }

    @Test
    fun swiftTextEnvelopeAndLanFrameDecryptExactly() {
        val masterKey = hexToBytes(EXPECTED_MASTER_KEY_HEX)
        val crypto = E2EECrypto(InMemoryKeyProvider(masterKey))

        // 1. Verify ClipItem hash matches Swift
        assertEquals(
            TEXT_ITEM_HASH,
            ClipItem.computeHash(ClipContentKind.TEXT, "Hello ClipNest 剪存 2026!", null)
        )

        // 2. Verify canonical JSON decoding of Swift ClipItem & SyncEnvelope
        val expectedItem = ClipNestJson.json.decodeFromString(ClipItem.serializer(), TEXT_ITEM_CANONICAL_JSON)
        assertEquals("A1B2C3D4-E5F6-4789-ABCD-EF0123456789", expectedItem.id)
        assertEquals(ClipContentKind.TEXT, expectedItem.kind)
        assertEquals("Hello ClipNest 剪存 2026!", expectedItem.text)
        assertTrue(expectedItem.isPinned)
        assertEquals(listOf("greeting", "test"), expectedItem.tags)
        assertEquals(Instant.parse("2026-04-01T12:34:56Z"), expectedItem.createdAt)
        assertEquals(Instant.parse("2026-04-01T12:35:00Z"), expectedItem.updatedAt)

        val envelope = ClipNestJson.json.decodeFromString(SyncEnvelope.serializer(), TEXT_ENVELOPE_CANONICAL_JSON)
        assertEquals(1, envelope.version)
        assertEquals("11112222-3333-4444-5555-666677778888", envelope.messageID)
        assertEquals(EXPECTED_ROOM_ID, envelope.roomID)
        assertEquals("device-mac-test-01", envelope.senderDeviceID)
        assertEquals(Instant.parse("2026-04-01T12:35:01Z"), envelope.sentAt)

        // 3. Decrypt Swift's exact AES-256-GCM ciphertext
        val opened = crypto.open(envelope)
        assertEquals(expectedItem, opened)

        // 4. Verify exact deterministic AES-256-GCM encryption output over Swift canonical JSON
        val nonce = hexToBytes(TEXT_ENVELOPE_NONCE_HEX)
        val encKey = E2EECrypto.deriveEncryptionKey(masterKey)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(encKey, "AES"), GCMParameterSpec(128, nonce))
        val ctAndTag = cipher.doFinal(TEXT_ITEM_CANONICAL_JSON.toByteArray(Charsets.UTF_8))
        val combined = nonce + ctAndTag
        assertEquals(TEXT_ENVELOPE_CIPHERTEXT_B64, Base64.getEncoder().encodeToString(combined))

        // 5. Decode Swift's exact LAN length-prefixed frame
        val lanFrameBytes = Base64.getDecoder().decode(TEXT_LAN_FRAME_B64)
        val decodedFromLan = LanFrameCodec.decodeFrame(lanFrameBytes)
        assertEquals(envelope, decodedFromLan)
        assertEquals(expectedItem, crypto.open(decodedFromLan))

        // 6. Round-trip seal/open from Kotlin
        val sealed = crypto.seal(expectedItem, "device-android-01")
        assertEquals(EXPECTED_ROOM_ID, sealed.roomID)
        assertEquals(expectedItem, crypto.open(sealed))
    }

    @Test
    fun mediaBlobVectorsMatchSwiftByteForByte() {
        val masterKey = hexToBytes(EXPECTED_MASTER_KEY_HEX)
        val crypto = E2EECrypto(InMemoryKeyProvider(masterKey))

        val plaintext = Base64.getDecoder().decode(BLOB_PLAINTEXT_B64)
        assertEquals(
            BLOB_CONTENT_HASH,
            ClipItem.computeHash(ClipContentKind.IMAGE, null, plaintext)
        )

        val aad = E2EECrypto.blobAAD(EXPECTED_ROOM_ID, BLOB_ID)
        assertEquals(BLOB_AAD_UTF8, aad.toString(Charsets.UTF_8))

        // Deterministic encryption matches Swift byte-for-byte
        val sealed = crypto.sealBlob(plaintext, aad, nonceOverride = hexToBytes(BLOB_NONCE_HEX))
        assertEquals(BLOB_CIPHERTEXT_B64, Base64.getEncoder().encodeToString(sealed))

        // Decrypt Swift's exact blob ciphertext
        val swiftCiphertext = Base64.getDecoder().decode(BLOB_CIPHERTEXT_B64)
        val opened = crypto.openBlob(swiftCiphertext, aad)
        assertArrayEquals(plaintext, opened)

        // Tampered AAD must fail closed
        try {
            crypto.openBlob(swiftCiphertext, E2EECrypto.blobAAD(EXPECTED_ROOM_ID, "00000000-0000-0000-0000-000000000000"))
            fail("Expected decryption failure with mismatched blob AAD")
        } catch (_: E2EEException.DecryptionFailed) {
            // expected
        }
    }

    @Test
    fun secretExclusionMatchesSwiftVectors() {
        val allowed = listOf(
            "Hello clipnest-key: inside text",
            "clipnest-key",
            "normal clipboard text"
        )
        val excluded = listOf(
            "clipnest-key:abc123",
            "  CLIPNEST-KEY:XYZ==\n",
            "\tClIpNeSt-KeY:test"
        )
        allowed.forEach { assertFalse("Should allow: $it", ClipItem.isExcludedSecretText(it)) }
        excluded.forEach { assertTrue("Should exclude: $it", ClipItem.isExcludedSecretText(it)) }
    }

    @Test
    fun keyImportExportAndPassphraseValidation() {
        val crypto = E2EECrypto(InMemoryKeyProvider())
        try {
            crypto.applyPassphrase("short77")
            fail("Expected PassphraseTooShort")
        } catch (e: E2EEException.PassphraseTooShort) {
            assertEquals(8, e.minimumLength)
        }

        crypto.importMasterKeyBase64("clipnest-key:$EXPECTED_MASTER_KEY_B64")
        assertEquals(EXPECTED_ROOM_FINGERPRINT, crypto.roomFingerprint())
        assertEquals("clipnest-key:$EXPECTED_MASTER_KEY_B64", crypto.exportSyncKeyString())
    }

    @Test
    fun pairingUriV2ParsingAndImport() {
        val rawKey = hexToBytes(EXPECTED_MASTER_KEY_HEX)
        val b64Url = Base64.getUrlEncoder().withoutPadding().encodeToString(rawKey)
        val uri = "clipnest-pair://v2?k=$b64Url&r=wss%3A%2F%2Frelay.example.test&n=iPhone%2016"

        val parsed = E2EECrypto.parsePairingUri(uri)
        assertArrayEquals(rawKey, parsed.masterKey)
        assertEquals("wss://relay.example.test", parsed.relayUrl)
        assertEquals("iPhone 16", parsed.deviceName)

        val crypto = E2EECrypto(InMemoryKeyProvider())
        crypto.importMasterKeyBase64(uri)
        assertEquals(EXPECTED_ROOM_FINGERPRINT, crypto.roomFingerprint())

        val exported = crypto.exportPairingUri(
            relayUrl = "wss://relay.example.test",
            deviceName = "OPPO PMA110"
        )
        val roundTripped = E2EECrypto.parsePairingUri(exported)
        assertArrayEquals(rawKey, roundTripped.masterKey)
        assertEquals("wss://relay.example.test", roundTripped.relayUrl)
        assertEquals("OPPO PMA110", roundTripped.deviceName)

        // Reject invalid relay URL inside pairing URI
        try {
            E2EECrypto.parsePairingUri("clipnest-pair://v2?k=$b64Url&r=http%3A%2F%2Fevil.example.com")
            fail("Expected InvalidMasterKey for non-loopback http relay URL")
        } catch (_: E2EEException.InvalidMasterKey) {
            // expected
        }
    }

    @Test
    fun lanServiceNameAndHostSelection() {
        assertEquals(
            "clipnest-0EA32F09",
            LanDiscoveryManager.buildServiceName("android-0ea32f09-e851-4886-98f6-6270ab46c7fe")
        )
        assertEquals(
            "clipnest-400E8408",
            LanDiscoveryManager.buildServiceName("400E8408-1234-5678-ABCD-EF0123456789")
        )

        val linkLocalV6 = InetAddress.getByName("fe80::491:f903:c429:84eb")
        val lanV4 = InetAddress.getByName("192.168.31.40")
        val loopback = InetAddress.getByName("127.0.0.1")
        assertEquals(
            "192.168.31.40",
            LanDiscoveryManager.selectPreferredHostAddress(listOf(loopback, linkLocalV6, lanV4))
        )
    }
}
