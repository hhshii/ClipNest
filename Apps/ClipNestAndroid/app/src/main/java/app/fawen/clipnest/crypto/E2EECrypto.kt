package app.fawen.clipnest.crypto

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import androidx.core.content.edit
import app.fawen.clipnest.model.*
import app.fawen.clipnest.sync.RelayEndpoint
import kotlinx.serialization.encodeToString
import java.net.*
import java.security.*
import java.util.Base64
import java.util.Locale
import javax.crypto.*
import javax.crypto.spec.*

sealed class E2EEException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidMasterKey(message: String = "Invalid 256-bit master key") : E2EEException(message)
    class PassphraseTooShort(val minimumLength: Int) : E2EEException("Passphrase must be at least $minimumLength characters")
    class EncryptionFailed(cause: Throwable? = null) : E2EEException("AES-GCM encryption failed", cause)
    class DecryptionFailed(cause: Throwable? = null) : E2EEException("AES-GCM decryption failed", cause)
    class UnsupportedEnvelopeVersion(val version: Int) : E2EEException("Unsupported SyncEnvelope version: $version")
}

interface MasterKeyProvider { fun loadOrCreateMasterKey(): ByteArray }
interface MutableMasterKeyProvider : MasterKeyProvider { fun replaceMasterKey(rawKey: ByteArray) }

class InMemoryKeyProvider(initialKey: ByteArray? = null) : MutableMasterKeyProvider {
    private val lock = Any()
    private var storedKey: ByteArray = initialKey?.also { if (it.size != 32) throw E2EEException.InvalidMasterKey() }?.copyOf()
        ?: ByteArray(32).also { SecureRandom().nextBytes(it) }
    override fun loadOrCreateMasterKey() = synchronized(lock) { storedKey.copyOf() }
    override fun replaceMasterKey(rawKey: ByteArray) {
        if (rawKey.size != 32) throw E2EEException.InvalidMasterKey()
        synchronized(lock) { storedKey = rawKey.copyOf() }
    }
}

/** Android Keystore-backed vault wrapping the 256-bit master key via hardware/TEE AES-256-GCM. */
class AndroidKeystoreKeyProvider(
    context: Context,
    private val keyAlias: String = "app.fawen.clipnest.master.wrap.v1",
    prefsName: String = "clipnest_keystore_vault"
) : MutableMasterKeyProvider {
    private val prefs = context.applicationContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
    private val lock = Any()
    private val rng = SecureRandom()
    @Volatile private var cachedKey: ByteArray? = null

    override fun loadOrCreateMasterKey(): ByteArray = synchronized(lock) {
        cachedKey?.let { return it.copyOf() }
        val key = loadWrappedKey() ?: ByteArray(32).also { rng.nextBytes(it); saveWrappedKey(it) }
        cachedKey = key; key.copyOf()
    }

    override fun replaceMasterKey(rawKey: ByteArray) {
        if (rawKey.size != 32) throw E2EEException.InvalidMasterKey()
        synchronized(lock) { saveWrappedKey(rawKey); cachedKey = rawKey.copyOf() }
    }

    private fun loadWrappedKey(): ByteArray? = prefs.getString("wrapped_master_key_v2", null)?.let { encoded ->
        runCatching {
            val combined = Base64.getDecoder().decode(encoded)
            if (combined.size < 60) return null
            aesGcmCipher(Cipher.DECRYPT_MODE, getOrCreateKeystoreKey(), combined.copyOfRange(0, 12))
                .doFinal(combined, 12, combined.size - 12).takeIf { it.size == 32 }
        }.getOrNull()
    }

    private fun saveWrappedKey(rawKey: ByteArray) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, getOrCreateKeystoreKey()) }
        prefs.edit { putString("wrapped_master_key_v2", Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(rawKey))) }
    }

    private fun getOrCreateKeystoreKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(keyAlias, null) as? SecretKey)?.let { return it }
        val spec = KeyGenParameterSpec.Builder(keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256).setRandomizedEncryptionRequired(true).build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(spec) }.generateKey()
    }
}

private fun aesGcmCipher(mode: Int, key: Key, iv: ByteArray, aad: ByteArray? = null) =
    Cipher.getInstance("AES/GCM/NoPadding").apply {
        init(mode, key, GCMParameterSpec(128, iv))
        if (aad != null && aad.isNotEmpty()) updateAAD(aad)
    }

data class SessionCredentials(val roomID: String, val roomAuthToken: String)
data class TransportCredentials(val roomID: String, val roomAuthToken: String, val lan: LanSessionCredentials)

data class LanSessionCredentials(val roomID: String, val roomTag: String, val preSharedKey: ByteArray) {
    override fun equals(other: Any?) = this === other || (other is LanSessionCredentials &&
        roomID == other.roomID && roomTag == other.roomTag && preSharedKey.contentEquals(other.preSharedKey))
    override fun hashCode() = 31 * (31 * roomID.hashCode() + roomTag.hashCode()) + preSharedKey.contentHashCode()
}

data class PairingUriPayload(val masterKey: ByteArray, val relayUrl: String? = null, val deviceName: String? = null) {
    override fun equals(other: Any?) = this === other || (other is PairingUriPayload &&
        masterKey.contentEquals(other.masterKey) && relayUrl == other.relayUrl && deviceName == other.deviceName)
    override fun hashCode() = 31 * (31 * masterKey.contentHashCode() + (relayUrl?.hashCode() ?: 0)) + (deviceName?.hashCode() ?: 0)
}

/** Swift CryptoKit wire-compatible E2EE engine (PBKDF2-HMAC-SHA256, HKDF-SHA256, AES-256-GCM). */
class E2EECrypto(
    private val keyProvider: MasterKeyProvider,
    private val secureRandom: SecureRandom = SecureRandom()
) {
    private class DerivedSubkeys(
        val masterKey: ByteArray, val encKey: SecretKeySpec, val blobKey: SecretKeySpec,
        val roomAuthToken: String, val roomID: String, val lanTag: String, val lanPsk: ByteArray
    )
    @Volatile private var cachedSubkeys: DerivedSubkeys? = null

    fun exportMasterKeyBase64(): String = Base64.getEncoder().encodeToString(validatedMasterKey())
    fun exportSyncKeyString(): String = ClipItem.SYNC_KEY_PREFIX + exportMasterKeyBase64()
    fun deriveRoomID(): String = subkeys().roomID
    fun deriveRoomAuthToken(): String = subkeys().roomAuthToken
    fun lanRoomTag(): String? = runCatching { subkeys().lanTag }.getOrNull()
    fun roomFingerprint(): String = runCatching { deriveRoomID().take(8).uppercase(Locale.US) }.getOrDefault("KEY-ERR")
    fun sessionCredentials() = subkeys().let { SessionCredentials(it.roomID, it.roomAuthToken) }
    fun transportCredentials() = subkeys().let {
        TransportCredentials(it.roomID, it.roomAuthToken, LanSessionCredentials(it.roomID, it.lanTag, it.lanPsk.copyOf()))
    }

    fun exportPairingUri(relayUrl: String? = null, deviceName: String? = null): String = buildList {
        add("k=${Base64.getUrlEncoder().withoutPadding().encodeToString(validatedMasterKey())}")
        relayUrl?.trim()?.takeIf { it.isNotEmpty() && RelayEndpoint.isValid(it) }?.let { add("r=${percentEncode(it)}") }
        deviceName?.trim()?.takeIf { it.isNotEmpty() && it.length <= 128 }?.let { add("n=${percentEncode(it)}") }
    }.joinToString("&", prefix = "clipnest-pair://v2?")

    fun importMasterKeyBase64(input: String) {
        val trimmed = input.trim()
        if (trimmed.startsWith(ClipItem.PAIRING_URI_PREFIX, true)) { importPairingUri(trimmed); return }
        val rawB64 = if (trimmed.startsWith(ClipItem.SYNC_KEY_PREFIX, true)) trimmed.substring(ClipItem.SYNC_KEY_PREFIX.length).trim() else trimmed
        val decoded = runCatching { Base64.getDecoder().decode(rawB64) }.getOrNull()?.takeIf { it.size == 32 } ?: throw E2EEException.InvalidMasterKey()
        replaceMasterKey(decoded)
    }

    fun importPairingUri(uri: String): PairingUriPayload = parsePairingUri(uri).also { replaceMasterKey(it.masterKey) }

    fun applyPassphrase(passphrase: String, iterations: Int = PASSPHRASE_PBKDF2_ITERATIONS) {
        val trimmed = passphrase.trim()
        if (trimmed.length < MINIMUM_PASSPHRASE_LENGTH) throw E2EEException.PassphraseTooShort(MINIMUM_PASSPHRASE_LENGTH)
        replaceMasterKey(deriveMasterKeyData(trimmed, iterations))
    }

    fun seal(item: ClipItem, senderDeviceID: String, nonceOverride: ByteArray? = null): SyncEnvelope {
        val k = subkeys()
        val ct = aesGcmEncrypt(ClipNestJson.json.encodeToString(item).toByteArray(), k.encKey, null, nonceOverride)
        return SyncEnvelope(roomID = k.roomID, senderDeviceID = senderDeviceID, ciphertext = ct)
    }

    fun open(envelope: SyncEnvelope): ClipItem {
        if (envelope.version != SyncEnvelope.CURRENT_VERSION) throw E2EEException.UnsupportedEnvelopeVersion(envelope.version)
        val pt = aesGcmDecrypt(envelope.ciphertext, subkeys().encKey, null)
        return runCatching { ClipNestJson.json.decodeFromString(ClipItem.serializer(), pt.toString(Charsets.UTF_8)) }
            .getOrElse { throw E2EEException.DecryptionFailed(it) }
    }

    fun sealBlob(data: ByteArray, aad: ByteArray? = null, nonceOverride: ByteArray? = null) = aesGcmEncrypt(data, subkeys().blobKey, aad, nonceOverride)
    fun openBlob(ciphertext: ByteArray, aad: ByteArray? = null) = aesGcmDecrypt(ciphertext, subkeys().blobKey, aad)

    private fun replaceMasterKey(rawKey: ByteArray) {
        val mutable = keyProvider as? MutableMasterKeyProvider ?: throw E2EEException.InvalidMasterKey("MasterKeyProvider is read-only")
        mutable.replaceMasterKey(rawKey); cachedSubkeys = null
    }

    private fun validatedMasterKey() = keyProvider.loadOrCreateMasterKey().also { if (it.size != 32) throw E2EEException.InvalidMasterKey() }

    private fun subkeys(): DerivedSubkeys {
        val master = validatedMasterKey()
        cachedSubkeys?.let { if (it.masterKey.contentEquals(master)) return it }
        val auth = deriveRoomAuthToken(master)
        return DerivedSubkeys(
            master.copyOf(), SecretKeySpec(deriveEncryptionKey(master), "AES"), SecretKeySpec(deriveBlobKey(master), "AES"),
            auth, deriveRoomIDFromAuthToken(auth), deriveLanRoomTag(master), deriveLanPsk(master)
        ).also { cachedSubkeys = it }
    }

    private fun aesGcmEncrypt(plaintext: ByteArray, key: SecretKeySpec, aad: ByteArray?, nonceOverride: ByteArray?): ByteArray = try {
        val iv = nonceOverride?.also { require(it.size == 12) { "GCM nonce must be 12 bytes" } }?.copyOf() ?: ByteArray(12).also(secureRandom::nextBytes)
        iv + aesGcmCipher(Cipher.ENCRYPT_MODE, key, iv, aad).doFinal(plaintext)
    } catch (e: Exception) { throw E2EEException.EncryptionFailed(e) }

    private fun aesGcmDecrypt(combined: ByteArray, key: SecretKeySpec, aad: ByteArray?): ByteArray {
        if (combined.size < 28) throw E2EEException.DecryptionFailed()
        return try { aesGcmCipher(Cipher.DECRYPT_MODE, key, combined.copyOfRange(0, 12), aad).doFinal(combined, 12, combined.size - 12) }
        catch (e: Exception) { throw E2EEException.DecryptionFailed(e) }
    }

    companion object {
        const val MINIMUM_PASSPHRASE_LENGTH = 8
        const val PASSPHRASE_PBKDF2_ITERATIONS = 600_000
        private val HEX_CHARS = "0123456789abcdef".toCharArray()

        fun deriveMasterKeyData(passphrase: String, iterations: Int = PASSPHRASE_PBKDF2_ITERATIONS): ByteArray {
            val norm = passphrase.trim().ifEmpty { throw E2EEException.InvalidMasterKey() }
            return pbkdf2HmacSha256(norm.toByteArray(), "clipnest.passphrase.pbkdf2.salt.v2".toByteArray(), iterations, 32)
        }

        internal fun pbkdf2HmacSha256(password: ByteArray, salt: ByteArray, iterations: Int, dkLen: Int): ByteArray {
            require(iterations > 0 && dkLen > 0) { "Invalid PBKDF2 parameters" }
            if (password.all { it >= 0 }) {
                val chars = CharArray(password.size) { password[it].toInt().toChar() }
                val spec = PBEKeySpec(chars, salt, iterations, dkLen * 8)
                return try { SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded }
                finally { spec.clearPassword(); chars.fill('\u0000') }
            }
            val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(password, "HmacSHA256")) }
            val hLen = mac.macLength; val blocks = (dkLen + hLen - 1) / hLen
            val output = ByteArray(blocks * hLen); val intBlock = ByteArray(4)
            for (i in 1..blocks) {
                intBlock[0] = (i ushr 24).toByte(); intBlock[1] = (i ushr 16).toByte()
                intBlock[2] = (i ushr 8).toByte(); intBlock[3] = i.toByte()
                mac.update(salt); mac.update(intBlock)
                var u = mac.doFinal(); val t = u.copyOf()
                for (c in 2..iterations) { u = mac.doFinal(u); for (j in t.indices) t[j] = (t[j].toInt() xor u[j].toInt()).toByte() }
                System.arraycopy(t, 0, output, (i - 1) * hLen, hLen)
            }
            return output.copyOf(dkLen)
        }

        fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, outputLength: Int): ByteArray {
            require(outputLength in 1..(255 * 32)) { "Invalid HKDF outputLength: $outputLength" }
            val prk = hmacSha256(if (salt.isEmpty()) ByteArray(32) else salt, ikm)
            val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(prk, "HmacSHA256")) }
            val result = ByteArray(outputLength); var t = ByteArray(0); var offset = 0; var counter = 1
            while (offset < outputLength) {
                mac.update(t); mac.update(info); mac.update((counter++).toByte()); t = mac.doFinal()
                val n = minOf(t.size, outputLength - offset)
                System.arraycopy(t, 0, result, offset, n); offset += n
            }
            return result
        }

        internal fun hmacSha256(key: ByteArray, vararg parts: ByteArray): ByteArray =
            Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); parts.forEach(::update); doFinal() }

        private fun hkdf(masterKey: ByteArray, salt: String, info: String, len: Int = 32) =
            hkdfSha256(masterKey, salt.toByteArray(), info.toByteArray(), len)

        fun deriveEncryptionKey(masterKey: ByteArray) = hkdf(masterKey, "clipnest.e2ee.salt.v1", "clipnest.aesgcm.v1")
        fun deriveBlobKey(masterKey: ByteArray) = hkdf(masterKey, "clipnest.blob.salt.v1", "clipnest.blob.aes256gcm")
        fun deriveRoomAuthToken(masterKey: ByteArray) = hkdf(masterKey, "clipnest.room.auth.salt.v1", "clipnest.room.auth").toHexLower()
        fun deriveRoomID(masterKey: ByteArray) = deriveRoomIDFromAuthToken(deriveRoomAuthToken(masterKey))
        fun deriveRoomIDFromAuthToken(authToken: String) = MessageDigest.getInstance("SHA-256").digest(authToken.toByteArray()).copyOf(24).toHexLower()
        fun deriveLanRoomTag(masterKey: ByteArray) = hkdf(masterKey, "clipnest.lan.tag.salt.v1", "clipnest.lan.tag", 6).toHexLower()
        fun deriveLanPsk(masterKey: ByteArray) = hkdf(masterKey, "clipnest.lan.tls-psk.salt.v1", "clipnest.lan.tls-psk.v1")
        fun blobAAD(roomID: String, blobID: String) = "clipnest.blob:${roomID.lowercase(Locale.US)}:${blobID.lowercase(Locale.US)}".toByteArray()

        fun parsePairingUri(uriString: String): PairingUriPayload {
            fun bad(msg: String): Nothing = throw E2EEException.InvalidMasterKey(msg)
            val trimmed = uriString.trim()
            if (trimmed.isEmpty() || trimmed.toByteArray().size > 2048) bad("Invalid pairing URI")
            val uri = runCatching { URI(trimmed) }.getOrNull() ?: bad("Invalid pairing URI")
            if (!uri.scheme.equals("clipnest-pair", true) || !uri.host.equals("v2", true) ||
                uri.rawUserInfo != null || uri.port != -1 || uri.rawFragment != null ||
                (!uri.rawPath.isNullOrEmpty() && uri.rawPath != "/")
            ) bad("Unsupported pairing URI")

            val rawQuery = uri.rawQuery?.takeIf { it.isNotEmpty() } ?: bad("Missing pairing query")
            val seen = HashSet<String>()
            var keyEncoded: String? = null; var relayUrl: String? = null; var deviceName: String? = null
            for (pair in rawQuery.split('&')) {
                val eq = pair.indexOf('=')
                if (eq <= 0) bad("Malformed pairing query")
                val name = pair.substring(0, eq)
                if (!seen.add(name)) bad("Duplicate parameter: $name")
                val value = URLDecoder.decode(pair.substring(eq + 1), "UTF-8")
                when (name) {
                    "k" -> keyEncoded = value
                    "r" -> relayUrl = value.trim().takeIf { it.isNotEmpty() && it.length <= 512 && RelayEndpoint.isValid(it) } ?: bad("Invalid relay URL")
                    "n" -> deviceName = value.trim().takeIf { it.isNotEmpty() && it.length <= 128 } ?: bad("Invalid device name")
                    "t" -> if (value.toDoubleOrNull()?.let { it.isFinite() && it >= 0.0 } != true) bad("Invalid timestamp")
                    else -> bad("Unexpected parameter: $name")
                }
            }
            val decoded = keyEncoded?.takeIf { it.isNotEmpty() }?.let { runCatching { Base64.getUrlDecoder().decode(it) }.getOrNull() }
                ?.takeIf { it.size == 32 } ?: bad("Invalid base64url master key")
            return PairingUriPayload(decoded, relayUrl, deviceName)
        }

        private fun percentEncode(value: String) = URLEncoder.encode(value, "UTF-8").replace("+", "%20")

        fun ByteArray.toHexLower(): String {
            val out = CharArray(size * 2)
            for (i in indices) {
                val v = this[i].toInt() and 0xFF
                out[i * 2] = HEX_CHARS[v ushr 4]
                out[i * 2 + 1] = HEX_CHARS[v and 0x0F]
            }
            return String(out)
        }
    }
}
