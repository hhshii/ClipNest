package app.fawen.clipnest.crypto

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Android Keystore-backed master key vault.
 *
 * Wraps the 256-bit ClipNest E2EE master key with a hardware/TEE-backed AES-256-GCM
 * key stored inside `AndroidKeyStore`, persisting only `IV || wrappedKey || tag` in
 * private SharedPreferences.
 */
class AndroidKeystoreKeyProvider(
    context: Context,
    private val keyAlias: String = DEFAULT_KEY_ALIAS,
    prefsName: String = DEFAULT_PREFS_NAME
) : MutableMasterKeyProvider {

    private val prefs = context.applicationContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
    private val lock = Any()
    private val secureRandom = SecureRandom()

    @Volatile
    private var cachedKey: ByteArray? = null

    override fun loadOrCreateMasterKey(): ByteArray = synchronized(lock) {
        cachedKey?.let { return it.copyOf() }

        val existing = loadWrappedKey()
        if (existing != null) {
            cachedKey = existing
            return existing.copyOf()
        }

        val generated = ByteArray(32).also { secureRandom.nextBytes(it) }
        saveWrappedKey(generated)
        cachedKey = generated
        return generated.copyOf()
    }

    override fun replaceMasterKey(rawKey: ByteArray) {
        if (rawKey.size != 32) throw E2EEException.InvalidMasterKey()
        synchronized(lock) {
            saveWrappedKey(rawKey)
            cachedKey = rawKey.copyOf()
        }
    }

    private fun loadWrappedKey(): ByteArray? {
        val encoded = prefs.getString(PREF_WRAPPED_MASTER_KEY, null) ?: return null
        return try {
            val combined = Base64.getDecoder().decode(encoded)
            if (combined.size < 12 + 32 + 16) return null
            val iv = combined.copyOfRange(0, 12)
            val cipherAndTag = combined.copyOfRange(12, combined.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateKeystoreKey(), GCMParameterSpec(128, iv))
            val raw = cipher.doFinal(cipherAndTag)
            if (raw.size == 32) raw else null
        } catch (_: Exception) {
            null
        }
    }

    private fun saveWrappedKey(rawKey: ByteArray) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKeystoreKey())
        val iv = cipher.iv
        val encrypted = cipher.doFinal(rawKey)
        val combined = ByteArray(iv.size + encrypted.size).apply {
            System.arraycopy(iv, 0, this, 0, iv.size)
            System.arraycopy(encrypted, 0, this, iv.size, encrypted.size)
        }
        val b64 = Base64.getEncoder().encodeToString(combined)
        prefs.edit().putString(PREF_WRAPPED_MASTER_KEY, b64).apply()
    }

    private fun getOrCreateKeystoreKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getKey(keyAlias, null) as? SecretKey
        if (existing != null) return existing

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            keyAlias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val DEFAULT_KEY_ALIAS = "app.fawen.clipnest.master.wrap.v1"
        private const val DEFAULT_PREFS_NAME = "clipnest_keystore_vault"
        private const val PREF_WRAPPED_MASTER_KEY = "wrapped_master_key_v2"
    }
}
