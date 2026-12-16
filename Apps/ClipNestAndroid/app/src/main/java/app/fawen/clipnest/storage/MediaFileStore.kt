package app.fawen.clipnest.storage

import app.fawen.clipnest.model.ClipContentKind
import java.io.File
import java.util.Locale

class MediaFileStore(private val baseDir: File) {

    init {
        baseDir.mkdirs()
    }

    fun save(data: ByteArray, id: String, fileExtension: String): String {
        val cleanExt = sanitizeExtension(fileExtension)
        val cleanId = id.lowercase(Locale.US).replace(Regex("[^a-z0-9-]"), "")
        val fileName = "${cleanId.ifEmpty { "media" }}.$cleanExt"
        val target = resolveSafeFile(fileName)
            ?: throw SecurityException("Invalid media file name: $fileName")
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "$fileName.tmp")
        tmp.writeBytes(data)
        if (!tmp.renameTo(target)) {
            target.writeBytes(data)
            tmp.delete()
        }
        return fileName
    }

    fun exists(fileName: String): Boolean {
        val file = resolveSafeFile(fileName) ?: return false
        return file.exists() && file.isFile
    }

    fun fileFor(fileName: String): File? {
        val file = resolveSafeFile(fileName) ?: return null
        return if (file.exists() && file.isFile) file else null
    }

    fun readBytes(fileName: String): ByteArray? = fileFor(fileName)?.readBytes()

    fun delete(fileName: String) {
        resolveSafeFile(fileName)?.delete()
    }

    fun pruneOrphans(keeping: Set<String>) {
        val safeKeep = keeping.mapNotNull { resolveSafeFile(it)?.name }.toSet()
        baseDir.listFiles()?.forEach { file ->
            if (file.isFile && file.name !in safeKeep) {
                file.delete()
            }
        }
    }

    private fun resolveSafeFile(fileName: String): File? {
        if (fileName.isBlank() || fileName.contains('/') || fileName.contains('\\') || fileName.contains("..")) {
            return null
        }
        val candidate = File(baseDir, fileName).canonicalFile
        val root = baseDir.canonicalFile
        if (!candidate.path.startsWith(root.path + File.separator)) {
            return null
        }
        return candidate
    }

    private fun sanitizeExtension(ext: String): String {
        val cleaned = ext.trim().trimStart('.').lowercase(Locale.US)
            .replace(Regex("[^a-z0-9]"), "")
        return cleaned.ifEmpty { "bin" }.take(12)
    }

    companion object {
        fun fileExtension(
            kind: ClipContentKind,
            mimeType: String?,
            fileName: String?
        ): String {
            val fromName = fileName?.substringAfterLast('.', "")
                ?.trim()
                ?.lowercase(Locale.US)
                ?.takeIf { it.isNotEmpty() && it.length <= 10 && it.all { c -> c.isLetterOrDigit() } }
            if (fromName != null) return fromName

            return when (mimeType?.lowercase(Locale.US)) {
                "image/png" -> "png"
                "image/webp" -> "webp"
                "image/gif" -> "gif"
                "image/heic", "image/heif" -> "heic"
                "image/jpeg", "image/jpg" -> "jpg"
                "video/mp4" -> "mp4"
                "video/quicktime" -> "mov"
                "video/webm" -> "webm"
                else -> when (kind) {
                    ClipContentKind.IMAGE -> "jpg"
                    ClipContentKind.VIDEO -> "mp4"
                    else -> "bin"
                }
            }
        }
    }
}
