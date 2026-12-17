package app.fawen.clipnest.crypto

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Domain-separated keys and room identifiers derived from a 32-byte master key
 * by the Rust shared core (`cn_derive_subkeys`).
 */
data class RustDerivedSubkeys(
    val encKey: ByteArray,
    val blobKey: ByteArray,
    val lanPsk: ByteArray,
    val roomAuthToken: String,
    val roomId: String,
    val lanRoomTag: String,
    val roomFingerprint: String
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is RustDerivedSubkeys) return false
        return encKey.contentEquals(other.encKey) &&
            blobKey.contentEquals(other.blobKey) &&
            lanPsk.contentEquals(other.lanPsk) &&
            roomAuthToken == other.roomAuthToken &&
            roomId == other.roomId &&
            lanRoomTag == other.lanRoomTag &&
            roomFingerprint == other.roomFingerprint
    }

    override fun hashCode(): Int {
        var result = encKey.contentHashCode()
        result = 31 * result + blobKey.contentHashCode()
        result = 31 * result + lanPsk.contentHashCode()
        result = 31 * result + roomAuthToken.hashCode()
        result = 31 * result + roomId.hashCode()
        result = 31 * result + lanRoomTag.hashCode()
        result = 31 * result + roomFingerprint.hashCode()
        return result
    }
}

/**
 * JSON payload returned by `cn_classify_text`:
 * `{"kind":"...","cleanedText":"...","tags":[...]}`.
 */
@Serializable
data class RustClassificationResult(
    val kind: String,
    val cleanedText: String,
    val tags: List<String> = emptyList()
)

/**
 * JNI bridge to the ClipNest Rust shared core (`libclipnest_ffi.so`, `clipnest_core.h`).
 *
 * Loads `clipnest_ffi` lazily at class initialization time and sets [isAvailable] to `false`
 * when the native `.so` is absent (for example in local JVM unit tests), allowing callers
 * to fall back gracefully to pure-Kotlin [E2EECrypto] and [app.fawen.clipnest.detection.ContentClassifier].
 */
object RustCoreBridge {
    const val DEFAULT_ARGON2_MEMORY_KIB: Int = 65536
    const val DEFAULT_ARGON2_TIME_COST: Int = 3
    const val DEFAULT_ARGON2_PARALLELISM: Int = 1

    private const val MASTER_KEY_SIZE = 32
    private const val GCM_KEY_SIZE = 32
    private const val GCM_NONCE_SIZE = 12
    private const val GCM_MIN_COMBINED_SIZE = 28

    private val json = Json { ignoreUnknownKeys = true }

    /**
     * `true` when `libclipnest_ffi.so` is loaded and reports a valid C-ABI core version.
     * Gracefully `false` in JVM unit tests or builds without prebuilt `.so` binaries.
     */
    val isAvailable: Boolean = try {
        System.loadLibrary("clipnest_ffi")
        nativeCoreVersion() > 0
    } catch (_: UnsatisfiedLinkError) {
        false
    } catch (_: SecurityException) {
        false
    }

    /**
     * Returns the native Rust core ABI version (`1`), or `0` when [isAvailable] is `false`.
     */
    fun coreVersion(): Int = if (isAvailable) nativeCoreVersion() else 0

    /**
     * Derives a 32-byte master key via PBKDF2-HMAC-SHA256 (600,000 iterations, ClipNest v1 salt).
     */
    fun pbkdf2V1(passphrase: ByteArray): ByteArray {
        requireAvailable()
        val out32 = ByteArray(MASTER_KEY_SIZE)
        val rc = nativePbkdf2V1(passphrase, out32)
        check(rc == 0) { "cn_pbkdf2_v1 failed with code $rc" }
        return out32
    }

    /**
     * Convenience overload encoding a UTF-8 passphrase string for [pbkdf2V1].
     */
    fun pbkdf2V1(passphrase: String): ByteArray = pbkdf2V1(passphrase.toByteArray(Charsets.UTF_8))

    /**
     * Derives a 32-byte master key via Argon2id (RFC 9106).
     */
    fun argon2idV2(
        passphrase: ByteArray,
        salt: ByteArray,
        mKiB: Int = DEFAULT_ARGON2_MEMORY_KIB,
        tCost: Int = DEFAULT_ARGON2_TIME_COST,
        pLanes: Int = DEFAULT_ARGON2_PARALLELISM
    ): ByteArray {
        requireAvailable()
        val out32 = ByteArray(MASTER_KEY_SIZE)
        val rc = nativeArgon2idV2(passphrase, salt, mKiB, tCost, pLanes, out32)
        check(rc == 0) { "cn_argon2id_v2 failed with code $rc" }
        return out32
    }

    /**
     * Derives all ClipNest domain-separated subkeys and room identifiers from a 32-byte master key.
     */
    fun deriveSubkeys(masterKey: ByteArray): RustDerivedSubkeys {
        requireAvailable()
        require(masterKey.size == MASTER_KEY_SIZE) {
            "Master key must be $MASTER_KEY_SIZE bytes, got ${masterKey.size}"
        }
        val enc32 = ByteArray(32)
        val blob32 = ByteArray(32)
        val lanPsk32 = ByteArray(32)
        val roomAuthHex64 = ByteArray(64)
        val roomIdHex48 = ByteArray(48)
        val lanTagHex12 = ByteArray(12)
        val fingerprint8 = ByteArray(8)

        val rc = nativeDeriveSubkeys(
            masterKey,
            enc32,
            blob32,
            lanPsk32,
            roomAuthHex64,
            roomIdHex48,
            lanTagHex12,
            fingerprint8
        )
        check(rc == 0) { "cn_derive_subkeys failed with code $rc" }

        return RustDerivedSubkeys(
            encKey = enc32,
            blobKey = blob32,
            lanPsk = lanPsk32,
            roomAuthToken = roomAuthHex64.toString(Charsets.US_ASCII),
            roomId = roomIdHex48.toString(Charsets.US_ASCII),
            lanRoomTag = lanTagHex12.toString(Charsets.US_ASCII),
            roomFingerprint = fingerprint8.toString(Charsets.US_ASCII)
        )
    }

    /**
     * Encrypts [plaintext] using AES-256-GCM and returns `12B nonce || ciphertext || 16B tag`.
     * When [nonce] is `null`, the Rust core generates a random 12-byte nonce.
     */
    fun aesGcmSeal(
        key: ByteArray,
        nonce: ByteArray? = null,
        plaintext: ByteArray,
        aad: ByteArray = ByteArray(0)
    ): ByteArray {
        requireAvailable()
        require(key.size == GCM_KEY_SIZE) {
            "AES-256-GCM key must be $GCM_KEY_SIZE bytes, got ${key.size}"
        }
        require(nonce == null || nonce.size == GCM_NONCE_SIZE) {
            "AES-GCM nonce must be null or $GCM_NONCE_SIZE bytes"
        }
        return nativeAesGcmSeal(key, nonce, plaintext, aad)
            ?: throw E2EEException.EncryptionFailed()
    }

    /**
     * Decrypts a combined AES-256-GCM payload (`12B nonce || ciphertext || 16B tag`) with optional [aad].
     */
    fun aesGcmOpen(
        key: ByteArray,
        combined: ByteArray,
        aad: ByteArray = ByteArray(0)
    ): ByteArray {
        requireAvailable()
        require(key.size == GCM_KEY_SIZE) {
            "AES-256-GCM key must be $GCM_KEY_SIZE bytes, got ${key.size}"
        }
        require(combined.size >= GCM_MIN_COMBINED_SIZE) {
            "AES-GCM combined payload must be at least $GCM_MIN_COMBINED_SIZE bytes"
        }
        return nativeAesGcmOpen(key, combined, aad)
            ?: throw E2EEException.DecryptionFailed()
    }

    /**
     * Computes the 64-character lowercase hex SHA-256 content hash for a clipboard item.
     */
    fun computeContentHash(kind: String, text: String?, payload: ByteArray?): String {
        requireAvailable()
        val outHex64 = ByteArray(64)
        val rc = nativeComputeContentHash(
            kind.toByteArray(Charsets.UTF_8),
            text?.toByteArray(Charsets.UTF_8),
            payload,
            outHex64
        )
        check(rc == 0) { "cn_compute_content_hash failed with code $rc" }
        return outHex64.toString(Charsets.US_ASCII)
    }

    /**
     * Classifies clipboard text via the Rust single-pass classifier (`cn_classify_text`).
     */
    fun classifyText(text: String): RustClassificationResult {
        requireAvailable()
        val rawJson = nativeClassifyText(text.toByteArray(Charsets.UTF_8))
            ?: error("cn_classify_text failed")
        return json.decodeFromString(
            RustClassificationResult.serializer(),
            rawJson.toString(Charsets.UTF_8)
        )
    }

    /**
     * Returns `true` when [text] matches a ClipNest secret prefix that must never sync.
     */
    fun isExcludedSecret(text: String): Boolean {
        requireAvailable()
        val rc = nativeIsExcludedSecret(text.toByteArray(Charsets.UTF_8))
        check(rc >= 0) { "cn_is_excluded_secret failed with code $rc" }
        return rc == 1
    }

    private fun requireAvailable() {
        check(isAvailable) { "clipnest_ffi native library is not available in this runtime" }
    }

    // JNI bindings backed by crates/clipnest-ffi (clipnest_core.h)
    @JvmStatic
    private external fun nativeCoreVersion(): Int

    @JvmStatic
    private external fun nativePbkdf2V1(passphrase: ByteArray, out32: ByteArray): Int

    @JvmStatic
    private external fun nativeArgon2idV2(
        passphrase: ByteArray,
        salt: ByteArray,
        mKiB: Int,
        tCost: Int,
        pLanes: Int,
        out32: ByteArray
    ): Int

    @JvmStatic
    private external fun nativeDeriveSubkeys(
        master32: ByteArray,
        enc32: ByteArray,
        blob32: ByteArray,
        lanPsk32: ByteArray,
        roomAuthHex64: ByteArray,
        roomIdHex48: ByteArray,
        lanTagHex12: ByteArray,
        fingerprint8: ByteArray
    ): Int

    @JvmStatic
    private external fun nativeAesGcmSeal(
        key32: ByteArray,
        nonce12OrNull: ByteArray?,
        plaintext: ByteArray,
        aad: ByteArray
    ): ByteArray?

    @JvmStatic
    private external fun nativeAesGcmOpen(
        key32: ByteArray,
        combined: ByteArray,
        aad: ByteArray
    ): ByteArray?

    @JvmStatic
    private external fun nativeComputeContentHash(
        kind: ByteArray,
        textOrNull: ByteArray?,
        payloadOrNull: ByteArray?,
        outHex64: ByteArray
    ): Int

    @JvmStatic
    private external fun nativeClassifyText(text: ByteArray): ByteArray?

    @JvmStatic
    private external fun nativeIsExcludedSecret(text: ByteArray): Int
}
