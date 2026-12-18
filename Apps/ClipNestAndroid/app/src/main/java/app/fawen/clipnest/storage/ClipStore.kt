package app.fawen.clipnest.storage

import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.time.Duration
import java.time.Instant
import kotlin.math.abs

data class ClipDeviceSummary(
    val deviceID: String,
    val deviceName: String,
    val itemCount: Int,
    val lastSeenAt: Instant
)

sealed class UpsertOutcome {
    data class Inserted(val item: ClipItem) : UpsertOutcome()
    data class Updated(val item: ClipItem) : UpsertOutcome()
    data class IgnoredDuplicate(val existing: ClipItem) : UpsertOutcome()
}

interface ClipStore {
    suspend fun list(
        limit: Int? = null,
        query: String? = null,
        pinnedOnly: Boolean = false,
        originDeviceID: String? = null
    ): List<ClipItem>

    suspend fun listDevices(now: Instant = Instant.now()): List<ClipDeviceSummary>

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
        pinnedOnly: Boolean,
        originDeviceID: String?
    ): List<ClipItem> = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val trimmedQuery = query?.trim()?.lowercase()
        val trimmedOrigin = originDeviceID?.trim()
        val filtered = items.asSequence()
            .filter { it.canUseContent(now) }
            .filter { !pinnedOnly || it.isPinned }
            .filter { trimmedOrigin.isNullOrEmpty() || it.originDeviceID == trimmedOrigin }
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

    private class MutableDeviceSummary(
        val deviceID: String,
        var deviceName: String,
        var itemCount: Int,
        var lastSeenAt: Instant
    )

    override suspend fun listDevices(now: Instant): List<ClipDeviceSummary> = mutex.withLock {
        ensureLoadedLocked()
        val map = LinkedHashMap<String, MutableDeviceSummary>()
        for (item in items) {
            if (!item.canUseContent(now)) continue
            val devID = item.originDeviceID.trim()
            if (devID.isEmpty()) continue
            val itemTime = if (item.updatedAt.isAfter(item.createdAt)) item.updatedAt else item.createdAt
            val current = map[devID]
            if (current == null) {
                map[devID] = MutableDeviceSummary(
                    deviceID = devID,
                    deviceName = item.originDeviceName.ifBlank { devID },
                    itemCount = 1,
                    lastSeenAt = itemTime
                )
            } else {
                current.itemCount += 1
                if (itemTime.isAfter(current.lastSeenAt)) {
                    current.lastSeenAt = itemTime
                    if (item.originDeviceName.isNotBlank()) {
                        current.deviceName = item.originDeviceName
                    }
                }
            }
        }
        map.values
            .map { ClipDeviceSummary(it.deviceID, it.deviceName, it.itemCount, it.lastSeenAt) }
            .sortedWith(
                compareByDescending<ClipDeviceSummary> { it.lastSeenAt }
                    .thenBy { it.deviceID }
            )
    }

    override suspend fun upsert(item: ClipItem): UpsertOutcome = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        if (!item.canUseContent(now)) {
            return UpsertOutcome.IgnoredDuplicate(item)
        }

        val byIdIndex = items.indexOfFirst { it.id.equals(item.id, ignoreCase = true) }
        if (byIdIndex >= 0 && items[byIdIndex].canUseContent(now)) {
            val existing = items[byIdIndex]
            return if (item.updatedAt.isAfter(existing.updatedAt)) {
                // Preserve original non-empty creator metadata on same-UUID updates.
                val preserved = item.copy(
                    originDeviceID = existing.originDeviceID.ifBlank { item.originDeviceID },
                    originDeviceName = existing.originDeviceName.ifBlank { item.originDeviceName }
                )
                items[byIdIndex] = preserved
                persistLocked()
                UpsertOutcome.Updated(preserved)
            } else {
                UpsertOutcome.IgnoredDuplicate(existing)
            }
        }

        // 1. Deduplicate against newest visible item overall (never overwrite origin with a later device).
        val latestIndex = findLatestVisibleIndexLocked(now)
        if (latestIndex >= 0 &&
            items[latestIndex].kind == item.kind &&
            items[latestIndex].contentHash.equals(item.contentHash, ignoreCase = true)
        ) {
            val resolved = resolveCanonicalDuplicateLocked(latestIndex, item)
            return UpsertOutcome.IgnoredDuplicate(resolved)
        }

        // 2. Cross-device deduplication within 30s window, preserving earliest creator
        // (`createdAt`, tie-break smaller `originDeviceID`).
        val recentIndex = items.indexOfFirst { existing ->
            existing.canUseContent(now) &&
                existing.kind == item.kind &&
                existing.contentHash.equals(item.contentHash, ignoreCase = true) &&
                abs(Duration.between(existing.createdAt, item.createdAt).toMillis()) < RECENT_DEDUP_WINDOW_MS
        }
        if (recentIndex >= 0) {
            val resolved = resolveCanonicalDuplicateLocked(recentIndex, item)
            return UpsertOutcome.IgnoredDuplicate(resolved)
        }

        if (byIdIndex >= 0) {
            items.removeAt(byIdIndex)
        }
        items.add(0, item)
        enforceMaxHistoryLocked()
        persistLocked()
        UpsertOutcome.Inserted(item)
    }

    private fun findLatestVisibleIndexLocked(now: Instant): Int {
        var bestIdx = -1
        for (i in items.indices) {
            val candidate = items[i]
            if (!candidate.canUseContent(now)) continue
            if (bestIdx < 0 || candidate.createdAt.isAfter(items[bestIdx].createdAt)) {
                bestIdx = i
            }
        }
        return bestIdx
    }

    private fun resolveCanonicalDuplicateLocked(existingIndex: Int, candidate: ClipItem): ClipItem {
        val existing = items[existingIndex]
        val diffMs = abs(Duration.between(existing.createdAt, candidate.createdAt).toMillis())
        val shouldAdoptEarlierCreator =
            diffMs < RECENT_DEDUP_WINDOW_MS && isEarlierCreator(candidate, existing)

        val nextRemoteBlobID = existing.remoteBlobID ?: candidate.remoteBlobID
        val nextThumbnail = existing.thumbnailData ?: candidate.thumbnailData

        if (shouldAdoptEarlierCreator) {
            val updated = existing.copy(
                originDeviceID = candidate.originDeviceID.ifBlank { existing.originDeviceID },
                originDeviceName = candidate.originDeviceName.ifBlank { existing.originDeviceName },
                createdAt = candidate.createdAt,
                remoteBlobID = nextRemoteBlobID,
                thumbnailData = nextThumbnail
            )
            items[existingIndex] = updated
            persistLocked()
            return updated
        }

        if (nextRemoteBlobID != existing.remoteBlobID || nextThumbnail !== existing.thumbnailData) {
            val enriched = existing.copy(
                remoteBlobID = nextRemoteBlobID,
                thumbnailData = nextThumbnail
            )
            items[existingIndex] = enriched
            persistLocked()
            return enriched
        }
        return existing
    }

    private fun isEarlierCreator(candidate: ClipItem, existing: ClipItem): Boolean {
        val cmp = candidate.createdAt.compareTo(existing.createdAt)
        if (cmp != 0) return cmp < 0
        if (candidate.originDeviceID.isBlank()) return false
        if (existing.originDeviceID.isBlank()) return true
        return candidate.originDeviceID < existing.originDeviceID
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

    companion object {
        const val RECENT_DEDUP_WINDOW_MS = 30_000L
    }
}
