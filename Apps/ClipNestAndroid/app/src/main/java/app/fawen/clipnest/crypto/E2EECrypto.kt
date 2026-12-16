package app.fawen.clipnest.crypto

import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.SyncEnvelope
import kotlinx.serialization.encodeToString
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

sealed class E2EEException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidMasterKey(message: String = "Invalid 256-bit master key") : E2EEException(message)
    class PassphraseTooShort(val minimumLength: Int) :
        E2EEException("Passphrase must be at least $minimumLength characters")
    class EncryptionFailed(cause: Throwable? = null) : E2EEException("AES-GCM encryption failed", cause)
    class DecryptionFailed(cause: Throwable? = null) : E2EEException("AES-GCM decryption failed", cause)
    class UnsupportedEnvelopeVersion(val version: Int) :
        E2EEException("Unsupported SyncEnvelope version: $version")
}

interface MasterKeyProvider {
    fun loadOrCreateMasterKey(): ByteArray
}

interface MutableMasterKeyProvider : MasterKeyProvider {
    fun replaceMasterKey(rawKey: ByteArray)
}

class InMemoryKeyProvider(initialKey: ByteArray? = null) : MutableMasterKeyProvider {
    private val lock = Any()
    private var storedKey: ByteArray

    init {
        if (initialKey != null) {
            if (initialKey.size != 32) throw E2EEException.InvalidMasterKey()
            storedKey = initialKey.copyOf()
        } else {
            storedKey = ByteArray(32).also { SecureRandom().nextBytes(it) }
        }
    }

    override fun loadOrCreateMasterKey(): ByteArray = synchronized(lock) { storedKey.copyOf() }

    override fun replaceMasterKey(rawKey: ByteArray) {
        if (rawKey.size != 32) throw E2EEException.InvalidMasterKey()
        synchronized(lock) {
            storedKey = rawKey.copyOf()
        }
    }
}

data class SessionCredentials(
    val roomID: String,
    val roomAuthToken: String
)

data class LanSessionCredentials(
    val roomID: String,
    val roomTag: String,
    val preSharedKey: ByteArray
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is LanSessionCredentials) return false
        return roomID == other.roomID &&
            roomTag == other.roomTag &&
            preSharedKey.contentEquals(other.preSharedKey)
    }

    override fun hashCode(): Int {
        var result = roomID.hashCode()
        result = 31 * result + roomTag.hashCode()
        result = 31 * result + preSharedKey.contentHashCode()
        return result
    }
}

data class TransportCredentials(
    val roomID: String,
    val roomAuthToken: String,
    val lan: LanSessionCredentials
)

/**
 * 100% Swift CryptoKit wire-compatible E2EE engine for ClipNest.
 *
 * - PBKDF2-HMAC-SHA256 (600,000 iterations, salt "clipnest.passphrase.pbkdf2.salt.v2")
 * - HKDF-SHA256 domain-separated keys (encKey, blobKey, roomAuthToken, lanRoomTag, lanPSK)
 * - AES-256-GCM combined format: 12B IV || ciphertext || 16B GCM authentication tag
 */
class E2EECrypto(
    private val keyProvider: MasterKeyProvider,
    private val secureRandom: SecureRandom = SecureRandom()
) {
    fun exportMasterKeyBase64(): String {
        val key = validatedMasterKey()
        return Base64.getEncoder().encodeToString(key)
    }

    fun exportSyncKeyString(): String = ClipItem.SYNC_KEY_PREFIX + exportMasterKeyBase64()

    fun importMasterKeyBase64(input: String) {
        val trimmed = input.trim()
        val rawB64 = if (trimmed.lowercase(Locale.US).startsWith(ClipItem.SYNC_KEY_PREFIX)) {
            trimmed.substring(ClipItem.SYNC_KEY_PREFIX.length).trim()
        } else {
            trimmed
        }
        val decoded = try {
            Base64.getDecoder().decode(rawB64)
        } catch (_: Exception) {
            throw E2EEException.InvalidMasterKey()
        }
        if (decoded.size != 32) {
            throw E2EEException.InvalidMasterKey()
        }
        val mutable = keyProvider as? MutableMasterKeyProvider
            ?: throw E2EEException.InvalidMasterKey("MasterKeyProvider is read-only")
        mutable.replaceMasterKey(decoded)
    }

    fun applyPassphrase(passphrase: String, iterations: Int = PASSPHRASE_PBKDF2_ITERATIONS) {
        val trimmed = passphrase.trim()
        if (trimmed.length < MINIMUM_PASSPHRASE_LENGTH) {
            throw E2EEException.PassphraseTooShort(MINIMUM_PASSPHRASE_LENGTH)
        }
        val mutable = keyProvider as? MutableMasterKeyProvider
            ?: throw E2EEException.InvalidMasterKey("MasterKeyProvider is read-only")
        val derived = deriveMasterKeyData(trimmed, iterations)
        mutable.replaceMasterKey(derived)
    }

    fun deriveRoomID(): String = deriveRoomID(validatedMasterKey())

    fun deriveRoomAuthToken(): String = deriveRoomAuthToken(validatedMasterKey())

    fun lanRoomTag(): String? = runCatching { deriveLanRoomTag(validatedMasterKey()) }.getOrNull()

    fun roomFingerprint(): String = runCatching {
        deriveRoomID().take(8).uppercase(Locale.US)
    }.getOrDefault("KEY-ERR")

    fun sessionCredentials(): SessionCredentials {
        val masterKey = validatedMasterKey()
        val authToken = deriveRoomAuthToken(masterKey)
        return SessionCredentials(
            roomID = deriveRoomIDFromAuthToken(authToken),
            roomAuthToken = authToken
        )
    }

    fun transportCredentials(): TransportCredentials {
        val masterKey = validatedMasterKey()
        val authToken = deriveRoomAuthToken(masterKey)
        val roomID = deriveRoomIDFromAuthToken(authToken)
        val lanPsk = deriveLanPsk(masterKey)
        val lanTag = deriveLanRoomTag(masterKey)
        return TransportCredentials(
            roomID = roomID,
            roomAuthToken = authToken,
            lan = LanSessionCredentials(roomID = roomID, roomTag = lanTag, preSharedKey = lanPsk)
        )
    }

    fun seal(item: ClipItem, senderDeviceID: String, nonceOverride: ByteArray? = null): SyncEnvelope {
        val masterKey = validatedMasterKey()
        val encKey = deriveEncryptionKey(masterKey)
        val roomID = deriveRoomID(masterKey)
        val plaintext = ClipNestJson.json.encodeToString(item).toByteArray(Charsets.UTF_8)
        val combined = aesGcmEncryptCombined(plaintext, encKey, aad = null, nonceOverride = nonceOverride)
        return SyncEnvelope(
            version = SyncEnvelope.CURRENT_VERSION,
            roomID = roomID,
            senderDeviceID = senderDeviceID,
            ciphertext = combined
        )
    }

    fun open(envelope: SyncEnvelope): ClipItem {
        if (envelope.version != SyncEnvelope.CURRENT_VERSION) {
            throw E2EEException.UnsupportedEnvelopeVersion(envelope.version)
        }
        val masterKey = validatedMasterKey()
        val encKey = deriveEncryptionKey(masterKey)
        return try {
            val plaintext = aesGcmDecryptCombined(envelope.ciphertext, encKey, aad = null)
            ClipNestJson.json.decodeFromString(ClipItem.serializer(), plaintext.toString(Charsets.UTF_8))
        } catch (e: E2EEException) {
            throw e
        } catch (e: Exception) {
            throw E2EEException.DecryptionFailed(e)
        }
    }

    fun sealBlob(data: ByteArray, aad: ByteArray? = null, nonceOverride: ByteArray? = null): ByteArray {
        val masterKey = validatedMasterKey()
        val blobKey = deriveBlobKey(masterKey)
        return aesGcmEncryptCombined(data, blobKey, aad = aad, nonceOverride = nonceOverride)
    }

    fun openBlob(ciphertext: ByteArray, aad: ByteArray? = null): ByteArray {
        val masterKey = validatedMasterKey()
        val blobKey = deriveBlobKey(masterKey)
        return aesGcmDecryptCombined(ciphertext, blobKey, aad = aad)
    }

    private fun validatedMasterKey(): ByteArray {
        val key = keyProvider.loadOrCreateMasterKey()
        if (key.size != 32) throw E2EEException.InvalidMasterKey()
        return key
    }

    private fun aesGcmEncryptCombined(
        plaintext: ByteArray,
        key: ByteArray,
        aad: ByteArray?,
        nonceOverride: ByteArray? = null
    ): ByteArray {
        return try {
            val iv = if (nonceOverride != null) {
                require(nonceOverride.size == GCM_IV_BYTES) { "GCM nonce must be 12 bytes" }
                nonceOverride.copyOf()
            } else {
                ByteArray(GCM_IV_BYTES).also { secureRandom.nextBytes(it) }
            }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, iv))
            if (aad != null && aad.isNotEmpty()) {
                cipher.updateAAD(aad)
            }
            val cipherAndTag = cipher.doFinal(plaintext)
            ByteArray(iv.size + cipherAndTag.size).apply {
                System.arraycopy(iv, 0, this, 0, iv.size)
                System.arraycopy(cipherAndTag, 0, this, iv.size, cipherAndTag.size)
            }
        } catch (e: Exception) {
            throw E2EEException.EncryptionFailed(e)
        }
    }

    private fun aesGcmDecryptCombined(
        combined: ByteArray,
        key: ByteArray,
        aad: ByteArray?
    ): ByteArray {
        if (combined.size < GCM_IV_BYTES + GCM_TAG_BYTES) {
            throw E2EEException.DecryptionFailed()
        }
        return try {
            val iv = combined.copyOfRange(0, GCM_IV_BYTES)
            val cipherAndTag = combined.copyOfRange(GCM_IV_BYTES, combined.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, iv))
            if (aad != null && aad.isNotEmpty()) {
                cipher.updateAAD(aad)
            }
            cipher.doFinal(cipherAndTag)
        } catch (e: Exception) {
            throw E2EEException.DecryptionFailed(e)
        }
    }

    companion object {
        const val MINIMUM_PASSPHRASE_LENGTH = 8
        const val PASSPHRASE_PBKDF2_ITERATIONS = 600_000
        private const val PASSPHRASE_SALT = "clipnest.passphrase.pbkdf2.salt.v2"

        private const val ENC_KEY_SALT = "clipnest.e2ee.salt.v1"
        private const val ENC_KEY_INFO = "clipnest.aesgcm.v1"

        private const val BLOB_KEY_SALT = "clipnest.blob.salt.v1"
        private const val BLOB_KEY_INFO = "clipnest.blob.aes256gcm"

        private const val ROOM_AUTH_SALT = "clipnest.room.auth.salt.v1"
        private const val ROOM_AUTH_INFO = "clipnest.room.auth"

        private const val LAN_TAG_SALT = "clipnest.lan.tag.salt.v1"
        private const val LAN_TAG_INFO = "clipnest.lan.tag"

        private const val LAN_PSK_SALT = "clipnest.lan.tls-psk.salt.v1"
        private const val LAN_PSK_INFO = "clipnest.lan.tls-psk.v1"

        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BYTES = 16
        private const val GCM_TAG_BITS = 128

        fun deriveMasterKeyData(
            passphrase: String,
            iterations: Int = PASSPHRASE_PBKDF2_ITERATIONS
        ): ByteArray {
            val normalized = passphrase.trim()
            if (normalized.isEmpty()) {
                throw E2EEException.InvalidMasterKey()
            }
            // Match Swift CCKeyDerivationPBKDF UTF-8 byte behavior accurately (even for non-ASCII chars)
            val saltBytes = PASSPHRASE_SALT.toByteArray(Charsets.UTF_8)
            val passwordBytes = normalized.toByteArray(Charsets.UTF_8)
            return pbkdf2HmacSha256(passwordBytes, saltBytes, iterations, 32)
        }

        /**
         * RFC 2898 PBKDF2-HMAC-SHA256 accepting raw UTF-8 password bytes directly.
         * Using explicit UTF-8 bytes matches Apple CommonCrypto's `CCKeyDerivationPBKDF`
         * identically for both ASCII and multi-byte UTF-8 (e.g. Chinese) passphrases,
         * avoiding JCA PBEKeySpec char-to-UTF8 discrepancies across JVM/Android versions.
         */
        internal fun pbkdf2HmacSha256(
            password: ByteArray,
            salt: ByteArray,
            iterations: Int,
            dkLen: Int
        ): ByteArray {
            require(iterations > 0) { "iterations must be > 0" }
            require(dkLen > 0) { "dkLen must be > 0" }
            // Fast path using JCA SecretKeyFactory for pure ASCII passwords (10x faster on ART/JVM)
            if (password.all { it >= 0 }) {
                val chars = CharArray(password.size) { password[it].toInt().toChar() }
                val spec = PBEKeySpec(chars, salt, iterations, dkLen * 8)
                try {
                    val factory = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256")
                    return factory.generateSecret(spec).encoded
                } finally {
                    spec.clearPassword()
                    chars.fill('\u0000')
                }
            }
            // RFC 2898 direct UTF-8 byte implementation for non-ASCII passphrases
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(password, "HmacSHA256"))
            val hLen = mac.macLength
            val blocks = (dkLen + hLen - 1) / hLen
            val output = ByteArray(blocks * hLen)
            val intBlock = ByteArray(4)

            for (i in 1..blocks) {
                intBlock[0] = ((i ushr 24) and 0xFF).toByte()
                intBlock[1] = ((i ushr 16) and 0xFF).toByte()
                intBlock[2] = ((i ushr 8) and 0xFF).toByte()
                intBlock[3] = (i and 0xFF).toByte()

                mac.reset()
                mac.update(salt)
                mac.update(intBlock)
                var u = mac.doFinal()
                val t = u.copyOf()

                for (c in 2..iterations) {
                    mac.reset()
                    u = mac.doFinal(u)
                    for (j in t.indices) {
                        t[j] = (t[j].toInt() xor u[j].toInt()).toByte()
                    }
                }
                System.arraycopy(t, 0, output, (i - 1) * hLen, hLen)
            }
            return output.copyOf(dkLen)
        }

        fun hkdfSha256(
            ikm: ByteArray,
            salt: ByteArray,
            info: ByteArray,
            outputLength: Int
        ): ByteArray {
            require(outputLength in 1..(255 * 32)) { "Invalid HKDF outputLength: $outputLength" }
            val actualSalt = if (salt.isEmpty()) ByteArray(32) else salt
            val prk = hmacSha256(key = actualSalt, data = ikm)

            val result = ByteArray(outputLength)
            var t = ByteArray(0)
            var offset = 0
            var counter = 1
            while (offset < outputLength) {
                val mac = Mac.getInstance("HmacSHA256")
                mac.init(SecretKeySpec(prk, "HmacSHA256"))
                mac.update(t)
                mac.update(info)
                mac.update(counter.toByte())
                t = mac.doFinal()
                val toCopy = minOf(t.size, outputLength - offset)
                System.arraycopy(t, 0, result, offset, toCopy)
                offset += toCopy
                counter++
            }
            return result
        }

        private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(key, "HmacSHA256"))
            return mac.doFinal(data)
        }

        fun deriveEncryptionKey(masterKey: ByteArray): ByteArray = hkdfSha256(
            ikm = masterKey,
            salt = ENC_KEY_SALT.toByteArray(Charsets.UTF_8),
            info = ENC_KEY_INFO.toByteArray(Charsets.UTF_8),
            outputLength = 32
        )

        fun deriveBlobKey(masterKey: ByteArray): ByteArray = hkdfSha256(
            ikm = masterKey,
            salt = BLOB_KEY_SALT.toByteArray(Charsets.UTF_8),
            info = BLOB_KEY_INFO.toByteArray(Charsets.UTF_8),
            outputLength = 32
        )

        fun deriveRoomAuthToken(masterKey: ByteArray): String = hkdfSha256(
            ikm = masterKey,
            salt = ROOM_AUTH_SALT.toByteArray(Charsets.UTF_8),
            info = ROOM_AUTH_INFO.toByteArray(Charsets.UTF_8),
            outputLength = 32
        ).toHexLower()

        fun deriveRoomID(masterKey: ByteArray): String =
            deriveRoomIDFromAuthToken(deriveRoomAuthToken(masterKey))

        fun deriveRoomIDFromAuthToken(authToken: String): String {
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(authToken.toByteArray(Charsets.UTF_8))
            return digest.copyOf(24).toHexLower()
        }

        fun deriveLanRoomTag(masterKey: ByteArray): String = hkdfSha256(
            ikm = masterKey,
            salt = LAN_TAG_SALT.toByteArray(Charsets.UTF_8),
            info = LAN_TAG_INFO.toByteArray(Charsets.UTF_8),
            outputLength = 6
        ).toHexLower()

        fun deriveLanPsk(masterKey: ByteArray): ByteArray = hkdfSha256(
            ikm = masterKey,
            salt = LAN_PSK_SALT.toByteArray(Charsets.UTF_8),
            info = LAN_PSK_INFO.toByteArray(Charsets.UTF_8),
            outputLength = 32
        )

        fun blobAAD(roomID: String, blobID: String): ByteArray =
            "clipnest.blob:${roomID.lowercase(Locale.US)}:${blobID.lowercase(Locale.US)}"
                .toByteArray(Charsets.UTF_8)

        fun ByteArray.toHexLower(): String = joinToString("") { "%02x".format(it) }
    }
}
