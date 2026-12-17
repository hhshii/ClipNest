package app.fawen.clipnest

import app.fawen.clipnest.crypto.RustClassificationResult
import app.fawen.clipnest.crypto.RustCoreBridge
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test

class RustCoreBridgeTest {
    @Test
    fun unavailableGracefullyOnHostJvmWithoutNativeSo() {
        if (RustCoreBridge.isAvailable) {
            return
        }
        assertFalse(RustCoreBridge.isAvailable)
        assertEquals(0, RustCoreBridge.coreVersion())
        assertThrows(IllegalStateException::class.java) {
            RustCoreBridge.pbkdf2V1("clipnest-passphrase")
        }
        assertThrows(IllegalStateException::class.java) {
            RustCoreBridge.deriveSubkeys(ByteArray(32))
        }
    }

    @Test
    fun classificationResultJsonMatchesRustAbiContract() {
        val raw = """{"kind":"url","cleanedText":"https://example.com/item","tags":["url"]}"""
        val decoded = Json.decodeFromString(RustClassificationResult.serializer(), raw)
        assertEquals("url", decoded.kind)
        assertEquals("https://example.com/item", decoded.cleanedText)
        assertEquals(listOf("url"), decoded.tags)
    }
}
