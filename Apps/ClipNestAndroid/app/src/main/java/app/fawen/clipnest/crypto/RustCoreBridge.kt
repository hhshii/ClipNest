package app.fawen.clipnest.crypto

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

data class RustDerivedSubkeys(
    val encKey: ByteArray, val blobKey: ByteArray, val lanPsk: ByteArray,
    val roomAuthToken: String, val roomId: String, val lanRoomTag: String, val roomFingerprint: String
) {
    override fun equals(other: Any?) = this === other || (other is RustDerivedSubkeys &&
        encKey.contentEquals(other.encKey) && blobKey.contentEquals(other.blobKey) && lanPsk.contentEquals(other.lanPsk) &&
        roomAuthToken == other.roomAuthToken && roomId == other.roomId && lanRoomTag == other.lanRoomTag && roomFingerprint == other.roomFingerprint)

    override fun hashCode(): Int {
        var r = encKey.contentHashCode()
        r = 31 * r + blobKey.contentHashCode(); r = 31 * r + lanPsk.contentHashCode()
        r = 31 * r + roomAuthToken.hashCode(); r = 31 * r + roomId.hashCode()
        r = 31 * r + lanRoomTag.hashCode(); return 31 * r + roomFingerprint.hashCode()
    }
}

@Serializable
data class RustClassificationResult(val kind: String, val cleanedText: String, val tags: List<String> = emptyList())

/** JNI bridge to `libclipnest_ffi.so`; gracefully falls back when the native `.so` is absent. */
object RustCoreBridge {
    const val DEFAULT_ARGON2_MEMORY_KIB = 65536
    const val DEFAULT_ARGON2_TIME_COST = 3
    const val DEFAULT_ARGON2_PARALLELISM = 1
    private val json = Json { ignoreUnknownKeys = true }

    val isAvailable: Boolean = try {
        System.loadLibrary("clipnest_ffi")
        nativeCoreVersion() > 0
    } catch (_: UnsatisfiedLinkError) { false } catch (_: SecurityException) { false }

    fun coreVersion(): Int = if (isAvailable) nativeCoreVersion() else 0

    fun pbkdf2V1(passphrase: ByteArray): ByteArray = requireAvailable().let {
        ByteArray(32).also { checkRc("cn_pbkdf2_v1", nativePbkdf2V1(passphrase, it)) }
    }

    fun pbkdf2V1(passphrase: String): ByteArray = pbkdf2V1(passphrase.toByteArray())

    fun argon2idV2(
        passphrase: ByteArray, salt: ByteArray,
        mKiB: Int = DEFAULT_ARGON2_MEMORY_KIB, tCost: Int = DEFAULT_ARGON2_TIME_COST, pLanes: Int = DEFAULT_ARGON2_PARALLELISM
    ): ByteArray = requireAvailable().let {
        ByteArray(32).also { checkRc("cn_argon2id_v2", nativeArgon2idV2(passphrase, salt, mKiB, tCost, pLanes, it)) }
    }

    fun deriveSubkeys(masterKey: ByteArray): RustDerivedSubkeys {
        requireKey(masterKey, "Master key")
        val enc = ByteArray(32); val blob = ByteArray(32); val lanPsk = ByteArray(32)
        val auth = ByteArray(64); val roomId = ByteArray(48); val lanTag = ByteArray(12); val fp = ByteArray(8)
        checkRc("cn_derive_subkeys", nativeDeriveSubkeys(masterKey, enc, blob, lanPsk, auth, roomId, lanTag, fp))
        return RustDerivedSubkeys(enc, blob, lanPsk, auth.toString(Charsets.US_ASCII), roomId.toString(Charsets.US_ASCII), lanTag.toString(Charsets.US_ASCII), fp.toString(Charsets.US_ASCII))
    }

    fun aesGcmSeal(key: ByteArray, nonce: ByteArray? = null, plaintext: ByteArray, aad: ByteArray = ByteArray(0)): ByteArray {
        requireKey(key, "AES-256-GCM key")
        require(nonce == null || nonce.size == 12) { "AES-GCM nonce must be null or 12 bytes" }
        return nativeAesGcmSeal(key, nonce, plaintext, aad) ?: throw E2EEException.EncryptionFailed()
    }

    fun aesGcmOpen(key: ByteArray, combined: ByteArray, aad: ByteArray = ByteArray(0)): ByteArray {
        requireKey(key, "AES-256-GCM key")
        require(combined.size >= 28) { "AES-GCM payload must be >= 28 bytes" }
        return nativeAesGcmOpen(key, combined, aad) ?: throw E2EEException.DecryptionFailed()
    }

    fun computeContentHash(kind: String, text: String?, payload: ByteArray?): String {
        requireAvailable()
        val outHex = ByteArray(64)
        checkRc("cn_compute_content_hash", nativeComputeContentHash(kind.toByteArray(), text?.toByteArray(), payload, outHex))
        return outHex.toString(Charsets.US_ASCII)
    }

    fun classifyText(text: String): RustClassificationResult {
        requireAvailable()
        val raw = nativeClassifyText(text.toByteArray()) ?: error("cn_classify_text failed")
        return json.decodeFromString(RustClassificationResult.serializer(), raw.toString(Charsets.UTF_8))
    }

    fun isExcludedSecret(text: String): Boolean {
        requireAvailable()
        val rc = nativeIsExcludedSecret(text.toByteArray())
        check(rc >= 0) { "cn_is_excluded_secret failed with code $rc" }
        return rc == 1
    }

    private fun requireAvailable() = check(isAvailable) { "clipnest_ffi native library is not available in this runtime" }
    private fun requireKey(key: ByteArray, label: String) { requireAvailable(); require(key.size == 32) { "$label must be 32 bytes, got ${key.size}" } }
    private fun checkRc(op: String, rc: Int) = check(rc == 0) { "$op failed with code $rc" }

    @JvmStatic private external fun nativeCoreVersion(): Int
    @JvmStatic private external fun nativePbkdf2V1(passphrase: ByteArray, out32: ByteArray): Int
    @JvmStatic private external fun nativeArgon2idV2(passphrase: ByteArray, salt: ByteArray, mKiB: Int, tCost: Int, pLanes: Int, out32: ByteArray): Int
    @JvmStatic private external fun nativeDeriveSubkeys(
        master32: ByteArray, enc32: ByteArray, blob32: ByteArray, lanPsk32: ByteArray,
        roomAuthHex64: ByteArray, roomIdHex48: ByteArray, lanTagHex12: ByteArray, fingerprint8: ByteArray
    ): Int
    @JvmStatic private external fun nativeAesGcmSeal(key32: ByteArray, nonce12OrNull: ByteArray?, plaintext: ByteArray, aad: ByteArray): ByteArray?
    @JvmStatic private external fun nativeAesGcmOpen(key32: ByteArray, combined: ByteArray, aad: ByteArray): ByteArray?
    @JvmStatic private external fun nativeComputeContentHash(kind: ByteArray, textOrNull: ByteArray?, payloadOrNull: ByteArray?, outHex64: ByteArray): Int
    @JvmStatic private external fun nativeClassifyText(text: ByteArray): ByteArray?
    @JvmStatic private external fun nativeIsExcludedSecret(text: ByteArray): Int
}
