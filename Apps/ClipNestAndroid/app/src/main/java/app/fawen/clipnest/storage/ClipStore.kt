package app.fawen.clipnest.storage

import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.time.Instant

sealed class UpsertOutcome {
    data class Inserted(val item: ClipItem) : UpsertOutcome()
    data class Updated(val item: ClipItem) : UpsertOutcome()
    data class IgnoredDuplicate(val existing: ClipItem) : UpsertOutcome()
}

interface ClipStore {
    suspend fun list(
        limit: Int? = null,
        query: String? = null,
        pinnedOnly: Boolean = false
    ): List<ClipItem>

    suspend fun upsert(item: ClipItem): UpsertOutcome
    suspend fun togglePin(id: String): ClipItem?
    suspend fun delete(id: String): ClipItem?
    suspend fun attachLocalMedia(
        matching: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int
    ): ClipItem?

    suspend fun pruneExpired(now: Instant = Instant.now()): List<ClipItem>
}

class FileClipStore(
    private val file: File,
    private val maxHistoryCount: () -> Int = { 500 }
) : ClipStore {

    private val mutex = Mutex()
    private var loaded = false
    private val items = mutableListOf<ClipItem>()

    override suspend fun list(
        limit: Int?,
        query: String?,
        pinnedOnly: Boolean
    ): List<ClipItem> = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val trimmedQuery = query?.trim()?.lowercase()
        val filtered = items.asSequence()
            .filter { it.canUseContent(now) }
            .filter { !pinnedOnly || it.isPinned }
            .filter { item ->
                if (trimmedQuery.isNullOrEmpty()) true
                else {
                    item.text?.lowercase()?.contains(trimmedQuery) == true ||
                        item.mediaFileName?.lowercase()?.contains(trimmedQuery) == true ||
                        item.originDeviceName.lowercase().contains(trimmedQuery) ||
                        item.tags.any { it.lowercase().contains(trimmedQuery) }
                }
            }
            .sortedWith(
                compareByDescending<ClipItem> { it.isPinned }
                    .thenByDescending { it.updatedAt }
            )
            .toList()
        if (limit != null && limit > 0) filtered.take(limit) else filtered
    }

    override suspend fun upsert(item: ClipItem): UpsertOutcome = mutex.withLock {
        ensureLoadedLocked()
        if (!item.canUseContent()) {
            return UpsertOutcome.IgnoredDuplicate(item)
        }

        val byIdIndex = items.indexOfFirst { it.id.equals(item.id, ignoreCase = true) }
        if (byIdIndex >= 0) {
            val existing = items[byIdIndex]
            return if (item.updatedAt.isAfter(existing.updatedAt)) {
                items[byIdIndex] = item
                persistLocked()
                UpsertOutcome.Updated(item)
            } else {
                UpsertOutcome.IgnoredDuplicate(existing)
            }
        }

        // Deduplicate recent identical contentHash (unless distinct pinned copy)
        val byHashIndex = items.indexOfFirst {
            it.kind == item.kind && it.contentHash.equals(item.contentHash, ignoreCase = true)
        }
        if (byHashIndex >= 0) {
            val existing = items[byHashIndex]
            if (item.updatedAt.isAfter(existing.updatedAt)) {
                val refreshed = existing.copy(
                    updatedAt = item.updatedAt,
                    originDeviceID = item.originDeviceID,
                    originDeviceName = item.originDeviceName,
                    remoteBlobID = existing.remoteBlobID ?: item.remoteBlobID,
                    thumbnailData = existing.thumbnailData ?: item.thumbnailData
                )
                items[byHashIndex] = refreshed
                persistLocked()
                return UpsertOutcome.IgnoredDuplicate(refreshed)
            }
            return UpsertOutcome.IgnoredDuplicate(existing)
        }

        items.add(0, item)
        enforceMaxHistoryLocked()
        persistLocked()
        UpsertOutcome.Inserted(item)
    }

    override suspend fun togglePin(id: String): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val index = items.indexOfFirst { it.id.equals(id, ignoreCase = true) }
        if (index < 0) return null
        val updated = items[index].copy(isPinned = !items[index].isPinned)
        items[index] = updated
        persistLocked()
        updated
    }

    override suspend fun delete(id: String): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val index = items.indexOfFirst { it.id.equals(id, ignoreCase = true) }
        if (index < 0) return null
        val removed = items.removeAt(index)
        persistLocked()
        removed
    }

    override suspend fun attachLocalMedia(
        matching: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int
    ): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val index = items.indexOfFirst {
            it.id.equals(matching.id, ignoreCase = true) &&
                it.kind == matching.kind &&
                it.contentHash.equals(matching.contentHash, ignoreCase = true)
        }
        if (index < 0) return null
        val updated = items[index].copy(
            localMediaFileName = localMediaFileName,
            mediaByteSize = mediaByteSize,
            payloadData = null
        )
        items[index] = updated
        persistLocked()
        updated
    }

    override suspend fun pruneExpired(now: Instant): List<ClipItem> = mutex.withLock {
        ensureLoadedLocked()
        val expired = items.filter { !it.canUseContent(now) }
        if (expired.isNotEmpty()) {
            items.removeAll(expired.toSet())
            persistLocked()
        }
        expired
    }

    private fun ensureLoadedLocked() {
        if (loaded) return
        loaded = true
        if (!file.exists()) return
        runCatching {
            val content = file.readText(Charsets.UTF_8)
            val decoded = ClipNestJson.json.decodeFromString(
                ListSerializer(ClipItem.serializer()),
                content
            )
            items.clear()
            items.addAll(decoded.filter { it.canUseContent() })
        }
    }

    private fun enforceMaxHistoryLocked() {
        val cap = maxHistoryCount().coerceAtLeast(1)
        if (items.size <= cap) return
        val pinned = items.filter { it.isPinned }
        val unpinned = items.filter { !it.isPinned }
            .sortedByDescending { it.updatedAt }
            .take((cap - pinned.size).coerceAtLeast(0))
        items.clear()
        items.addAll(pinned)
        items.addAll(unpinned)
    }

    private fun persistLocked() {
        file.parentFile?.mkdirs()
        val tmp = File(file.parentFile, "${file.name}.tmp")
        val encoded = ClipNestJson.json.encodeToString(
            ListSerializer(ClipItem.serializer()),
            items
        )
        tmp.writeText(encoded, Charsets.UTF_8)
        if (!tmp.renameTo(file)) {
            file.writeText(encoded, Charsets.UTF_8)
            tmp.delete()
        }
    }
}
