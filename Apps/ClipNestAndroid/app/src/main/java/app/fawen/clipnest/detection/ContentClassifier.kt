package app.fawen.clipnest.detection

import app.fawen.clipnest.model.ClipContentKind
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.util.Locale

data class ClassificationResult(
    val kind: ClipContentKind,
    val tags: List<String>
)

object ContentClassifier {
    private val trackingParamPrefixes = listOf("utm_")
    private val trackingParamExact = setOf(
        "fbclid", "gclid", "spm", "vd_source", "share_source",
        "share_medium", "share_plat", "share_from", "from_spmid", "xsec_source"
    )

    private val hexColorRegex = Regex("^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$")
    private val codeRegex = Regex("^\\d{4,8}$")
    private val emailRegex = Regex("[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}")
    private val embeddedUrlRegex = Regex("https?://\\S+")

    fun classify(text: String): ClassificationResult {
        val trimmed = text.trim()
        val tags = mutableListOf<String>()
        var kind = ClipContentKind.TEXT

        if (isStandaloneUrl(trimmed)) {
            kind = ClipContentKind.URL
            tags.add("url")
        } else if (hexColorRegex.matches(trimmed)) {
            kind = ClipContentKind.COLOR
            tags.add("color")
        }

        if (codeRegex.matches(trimmed)) {
            tags.add("code")
        }
        if ('@' in trimmed && emailRegex.containsMatchIn(trimmed)) {
            tags.add("email")
        }
        if (embeddedUrlRegex.containsMatchIn(trimmed) && "url" !in tags) {
            tags.add("url")
        }

        return ClassificationResult(kind = kind, tags = tags)
    }

    fun cleanTrackingParameters(urlString: String): String {
        val trimmed = urlString.trim()
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return trimmed
        val scheme = uri.scheme?.lowercase(Locale.US) ?: return trimmed
        if (scheme != "http" && scheme != "https") return trimmed
        val rawQuery = uri.rawQuery ?: return trimmed
        if (rawQuery.isEmpty()) return trimmed

        val keptPairs = rawQuery.split("&").filter { pair ->
            if (pair.isEmpty()) return@filter false
            val eq = pair.indexOf('=')
            val rawName = if (eq >= 0) pair.substring(0, eq) else pair
            val name = runCatching { URLDecoder.decode(rawName, "UTF-8") }.getOrDefault(rawName)
                .lowercase(Locale.US)
            if (name in trackingParamExact) return@filter false
            if (trackingParamPrefixes.any { name.startsWith(it) }) return@filter false
            true
        }

        val rebuiltQuery = if (keptPairs.isEmpty()) null else keptPairs.joinToString("&")
        return runCatching {
            val sb = StringBuilder()
            sb.append(uri.scheme).append("://")
            if (uri.rawAuthority != null) sb.append(uri.rawAuthority)
            if (uri.rawPath != null) sb.append(uri.rawPath)
            if (rebuiltQuery != null) sb.append('?').append(rebuiltQuery)
            if (uri.rawFragment != null) sb.append('#').append(uri.rawFragment)
            sb.toString()
        }.getOrDefault(trimmed)
    }

    private fun isStandaloneUrl(text: String): Boolean {
        if (text.isEmpty() || text.any { it.isWhitespace() }) return false
        val uri = runCatching { URI(text) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase(Locale.US) ?: return false
        return (scheme == "http" || scheme == "https") && !uri.host.isNullOrEmpty()
    }
}
