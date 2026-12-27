package app.fawen.clipnest.storage

import app.fawen.clipnest.model.ClipContentKind
import java.io.File
import java.util.Locale

class MediaFileStore(private val baseDir: File) {
    private val canonicalRoot = baseDir.apply { mkdirs() }.canonicalFile.path + File.separator

    fun save(data: ByteArray, id: String, fileExtension: String): String {
        val cleanId = id.lowercase(Locale.US).filter { it in 'a'..'z' || it in '0'..'9' || it == '-' }.ifEmpty { "media" }
        val cleanExt = fileExtension.trim().trimStart('.').lowercase(Locale.US)
            .filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "bin" }.take(12)
        val fileName = "$cleanId.$cleanExt"
        val target = resolveSafeFile(fileName) ?: throw SecurityException("Invalid media file name: $fileName")
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "$fileName.tmp").apply { writeBytes(data) }
        if (!tmp.renameTo(target)) { target.writeBytes(data); tmp.delete() }
        return fileName
    }

    fun exists(fileName: String): Boolean = fileFor(fileName) != null
    fun fileFor(fileName: String): File? = resolveSafeFile(fileName)?.takeIf { it.exists() && it.isFile }
    fun readBytes(fileName: String): ByteArray? = fileFor(fileName)?.readBytes()
    fun delete(fileName: String) { resolveSafeFile(fileName)?.delete() }

    fun pruneOrphans(keeping: Set<String>) {
        val safeKeep = keeping.mapNotNull { resolveSafeFile(it)?.name }.toSet()
        baseDir.listFiles()?.forEach { if (it.isFile && it.name !in safeKeep) it.delete() }
    }

    private fun resolveSafeFile(fileName: String): File? =
        if (fileName.isBlank() || '/' in fileName || '\\' in fileName || ".." in fileName) null
        else File(baseDir, fileName).canonicalFile.takeIf { it.path.startsWith(canonicalRoot) }

    companion object {
        private val MIME_TO_EXT = mapOf(
            "image/png" to "png", "image/webp" to "webp", "image/gif" to "gif",
            "image/heic" to "heic", "image/heif" to "heic", "image/jpeg" to "jpg", "image/jpg" to "jpg",
            "video/mp4" to "mp4", "video/quicktime" to "mov", "video/webm" to "webm"
        )

        fun fileExtension(kind: ClipContentKind, mimeType: String?, fileName: String?): String =
            fileName?.substringAfterLast('.', "")?.trim()?.lowercase(Locale.US)
                ?.takeIf { it.length in 1..10 && it.all(Char::isLetterOrDigit) }
                ?: MIME_TO_EXT[mimeType?.lowercase(Locale.US)]
                ?: when (kind) { ClipContentKind.IMAGE -> "jpg"; ClipContentKind.VIDEO -> "mp4"; else -> "bin" }
    }
}
