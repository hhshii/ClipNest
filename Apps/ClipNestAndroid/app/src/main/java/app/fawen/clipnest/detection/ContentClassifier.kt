package app.fawen.clipnest.detection

import app.fawen.clipnest.model.ClipContentKind
import java.net.URI
import java.net.URLDecoder
import java.util.Locale

data class ClassificationResult(val kind: ClipContentKind, val tags: List<String>)

object ContentClassifier {
    private val trackingParamExact = setOf(
        "fbclid", "gclid", "spm", "vd_source", "share_source",
        "share_medium", "share_plat", "share_from", "from_spmid", "xsec_source"
    )
    private val hexColorRegex = Regex("^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$")
    private val codeRegex = Regex("^\\d{4,8}$")
    private val emailRegex = Regex("[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
    private val embeddedUrlRegex = Regex("https?://\\S+")
    private val httpSchemes = setOf("http", "https")

    fun classify(text: String): ClassificationResult {
        val trimmed = text.trim()
        val kind = when {
            isStandaloneUrl(trimmed) -> ClipContentKind.URL
            hexColorRegex.matches(trimmed) -> ClipContentKind.COLOR
            else -> ClipContentKind.TEXT
        }
        val tags = buildList {
            if (kind == ClipContentKind.URL) add("url") else if (kind == ClipContentKind.COLOR) add("color")
            if (codeRegex.matches(trimmed)) add("code")
            if ('@' in trimmed && emailRegex.containsMatchIn(trimmed)) add("email")
            if ("url" !in this && embeddedUrlRegex.containsMatchIn(trimmed)) add("url")
        }
        return ClassificationResult(kind, tags)
    }

    fun cleanTrackingParameters(urlString: String): String {
        val trimmed = urlString.trim()
        val uri = runCatching { URI(trimmed) }.getOrNull()?.takeIf { it.scheme?.lowercase(Locale.US) in httpSchemes } ?: return trimmed
        val rawQuery = uri.rawQuery?.takeIf { it.isNotEmpty() } ?: return trimmed
        val pairs = rawQuery.split('&')
        val kept = pairs.filter { pair ->
            val key = pair.substringBefore('=')
            val name = runCatching { URLDecoder.decode(key, "UTF-8") }.getOrDefault(key).lowercase(Locale.US)
            name !in trackingParamExact && !name.startsWith("utm_")
        }
        if (pairs.size == kept.size) return trimmed
        val query = kept.joinToString("&").let { if (it.isEmpty()) "" else "?$it" }
        return trimmed.substringBefore('?') + query + uri.rawFragment?.let { "#$it" }.orEmpty()
    }

    private fun isStandaloneUrl(text: String): Boolean =
        text.isNotEmpty() && text.none(Char::isWhitespace) &&
            runCatching { URI(text) }.getOrNull()?.let { it.scheme?.lowercase(Locale.US) in httpSchemes && !it.host.isNullOrEmpty() } == true
}
