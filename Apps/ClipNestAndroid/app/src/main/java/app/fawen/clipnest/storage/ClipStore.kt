package app.fawen.clipnest.storage

import app.fawen.clipnest.model.ClipItem
import app.fawen.clipnest.model.ClipNestJson
import app.fawen.clipnest.model.HybridLogicalClock
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.time.Duration
import java.time.Instant
import java.util.Locale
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
    suspend fun item(id: String, includeDeleted: Boolean = false): ClipItem?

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
    private val clock = HybridLogicalClock("android-store")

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
            .filter { !it.isDeleted && it.canUseContent(now) }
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
                    .thenByDescending { it.createdAt }
            )
            .toList()
        if (limit != null && limit > 0) filtered.take(limit) else filtered
    }

    override suspend fun item(id: String, includeDeleted: Boolean): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val found = items.firstOrNull { it.id.equals(id, ignoreCase = true) } ?: return null
        if (!includeDeleted && (found.isDeleted || !found.canUseContent(now))) {
            return null
        }
        found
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
            if (item.isDeleted || !item.canUseContent(now)) continue
            val devID = item.originDeviceID.trim()
            if (devID.isEmpty()) continue
            val itemTime = item.createdAt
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
        if (!item.isDeleted && !item.canUseContent(now)) {
            return UpsertOutcome.IgnoredDuplicate(item)
        }

        item.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { clock.receive(it, now) }

        val byIdIndex = items.indexOfFirst { it.id.equals(item.id, ignoreCase = true) }
        if (byIdIndex >= 0 && (items[byIdIndex].isDeleted || items[byIdIndex].canUseContent(now))) {
            val existing = items[byIdIndex]
            return if (isNewer(item, existing)) {
                val preserved = preserveOriginAndLocalMedia(existing, item)
                items[byIdIndex] = preserved
                if (preserved.isDeleted) {
                    purgeEchoesCoveredByTombstoneLocked(preserved)
                }
                persistLocked()
                UpsertOutcome.Updated(preserved)
            } else {
                UpsertOutcome.IgnoredDuplicate(existing)
            }
        }

        // Persist tombstones for unknown IDs so out-of-order older items cannot resurrect them,
        // and purge any pre-deletion cross-device echoes already stored within the 30s window.
        if (item.isDeleted) {
            if (byIdIndex >= 0) {
                items.removeAt(byIdIndex)
            }
            items.add(0, item)
            purgeEchoesCoveredByTombstoneLocked(item)
            persistLocked()
            return UpsertOutcome.Inserted(item)
        }

        // Reject late-arriving pre-deletion echoes covered by an already-persisted tombstone.
        val coveringTombstone = items.firstOrNull { isSuppressedByTombstone(item, it) }
        if (coveringTombstone != null) {
            return UpsertOutcome.IgnoredDuplicate(coveringTombstone)
        }

        // Cross-device & same-device deduplication within 30s window.
        // Pick the canonical earliest active match so merges are commutative regardless of order.
        var recentIndex = -1
        for (i in items.indices) {
            val existing = items[i]
            if (existing.isDeleted || !existing.canUseContent(now)) continue
            if (!existing.contentHash.equals(item.contentHash, ignoreCase = true)) continue
            if (abs(Duration.between(existing.createdAt, item.createdAt).toMillis()) >= RECENT_DEDUP_WINDOW_MS) continue
            if (recentIndex < 0 || isEarlierCanonical(existing, items[recentIndex])) {
                recentIndex = i
            }
        }
        if (recentIndex >= 0) {
            return resolveCanonicalDuplicateLocked(recentIndex, item)
        }

        // Same-origin consecutive top-of-history dedup (> 30s cold re-capture) without breaking cross-device associativity.
        var latestIndex = -1
        for (i in items.indices) {
            val candidate = items[i]
            if (candidate.isDeleted || !candidate.canUseContent(now)) continue
            if (latestIndex < 0 ||
                candidate.createdAt.isAfter(items[latestIndex].createdAt) ||
                (candidate.createdAt == items[latestIndex].createdAt && isEarlierCanonical(candidate, items[latestIndex]))
            ) {
                latestIndex = i
            }
        }
        if (latestIndex >= 0) {
            val latest = items[latestIndex]
            if (latest.originDeviceID.isNotBlank() &&
                latest.originDeviceID == item.originDeviceID &&
                !item.createdAt.isBefore(latest.createdAt) &&
                latest.contentHash.equals(item.contentHash, ignoreCase = true)
            ) {
                return UpsertOutcome.IgnoredDuplicate(latest)
            }
        }

        if (byIdIndex >= 0) {
            items.removeAt(byIdIndex)
        }
        items.add(0, item)
        enforceMaxHistoryLocked(now)
        persistLocked()
        UpsertOutcome.Inserted(item)
    }

    private fun preserveOriginAndLocalMedia(existing: ClipItem, incoming: ClipItem): ClipItem {
        if (existing.isDeleted) return incoming
        var preserved = incoming.copy(
            originDeviceID = existing.originDeviceID.ifBlank { incoming.originDeviceID },
            originDeviceName = existing.originDeviceName.ifBlank { incoming.originDeviceName }
        )
        if (!preserved.isDeleted && existing.contentHash.equals(preserved.contentHash, ignoreCase = true)) {
            val keepLocalMedia = preserved.localMediaFileName ?: existing.localMediaFileName
            val keepByteSize = preserved.mediaByteSize ?: existing.mediaByteSize
            val keepRemoteBlob = preserved.remoteBlobID ?: existing.remoteBlobID
            val keepThumb = preserved.thumbnailData?.takeIf { it.isNotEmpty() } ?: existing.thumbnailData
            val keepText = if (
                preserved.kind == app.fawen.clipnest.model.ClipContentKind.IMAGE &&
                preserved.text.isNullOrBlank() &&
                !existing.text.isNullOrBlank()
            ) {
                existing.text
            } else {
                preserved.text
            }
            preserved = preserved.copy(
                localMediaFileName = keepLocalMedia,
                mediaByteSize = keepByteSize,
                remoteBlobID = keepRemoteBlob,
                thumbnailData = keepThumb,
                text = keepText
            )
        }
        return preserved
    }

    private fun isSuppressedByTombstone(activeItem: ClipItem, tombstone: ClipItem): Boolean {
        val deletedAt = tombstone.deletedAt ?: return false
        if (activeItem.isDeleted || tombstone.contentHash.isBlank()) return false
        if (!activeItem.contentHash.equals(tombstone.contentHash, ignoreCase = true)) return false
        if (abs(Duration.between(activeItem.createdAt, tombstone.createdAt).toMillis()) >= RECENT_DEDUP_WINDOW_MS) {
            return false
        }
        return !activeItem.createdAt.isAfter(deletedAt)
    }

    private fun purgeEchoesCoveredByTombstoneLocked(tombstone: ClipItem) {
        if (!tombstone.isDeleted || tombstone.contentHash.isBlank()) return
        items.removeAll { candidate ->
            !candidate.id.equals(tombstone.id, ignoreCase = true) &&
                isSuppressedByTombstone(candidate, tombstone)
        }
    }

    private fun resolveCanonicalDuplicateLocked(existingIndex: Int, candidate: ClipItem): UpsertOutcome {
        val existing = items[existingIndex]
        val incomingWins = isEarlierCanonical(candidate, existing)
        val winner = if (incomingWins) candidate else existing
        val loser = if (incomingWins) existing else candidate

        val merged = winner.copy(
            originDeviceID = winner.originDeviceID.ifBlank { loser.originDeviceID },
            originDeviceName = winner.originDeviceName.ifBlank { loser.originDeviceName },
            isPinned = winner.isPinned || loser.isPinned,
            localMediaFileName = winner.localMediaFileName ?: loser.localMediaFileName,
            remoteBlobID = winner.remoteBlobID ?: loser.remoteBlobID,
            mediaByteSize = winner.mediaByteSize ?: loser.mediaByteSize,
            thumbnailData = winner.thumbnailData?.takeIf { it.isNotEmpty() } ?: loser.thumbnailData,
            tags = winner.tags.ifEmpty { loser.tags }
        )

        if (incomingWins || merged != existing) {
            items[existingIndex] = merged
            persistLocked()
            return UpsertOutcome.Updated(merged)
        }
        return UpsertOutcome.IgnoredDuplicate(existing)
    }

    private fun isNewer(candidate: ClipItem, existing: ClipItem): Boolean {
        val candHLC = candidate.hlcTimestamp?.takeIf { it.isNotEmpty() }
        val existHLC = existing.hlcTimestamp?.takeIf { it.isNotEmpty() }
        if (candHLC != null && existHLC != null) {
            val cmp = HybridLogicalClock.compare(candHLC, existHLC)
            if (cmp != 0) return cmp > 0
            if (candidate.isDeleted != existing.isDeleted) return candidate.isDeleted
            if (candidate.isPinned != existing.isPinned) return candidate.isPinned
            return false
        }
        val tsCmp = candidate.updatedAt.compareTo(existing.updatedAt)
        if (tsCmp != 0) return tsCmp > 0
        if (candidate.isDeleted != existing.isDeleted) return candidate.isDeleted
        if (candHLC != null && existHLC == null) return true
        if (candHLC == null && existHLC != null) return false
        if (candidate.isPinned != existing.isPinned) return candidate.isPinned
        return false
    }

    private fun isEarlierCanonical(candidate: ClipItem, existing: ClipItem): Boolean {
        val cmp = candidate.createdAt.compareTo(existing.createdAt)
        if (cmp != 0) return cmp < 0
        val candOrigin = candidate.originDeviceID.trim()
        val existOrigin = existing.originDeviceID.trim()
        if (candOrigin != existOrigin) {
            if (candOrigin.isEmpty()) return false
            if (existOrigin.isEmpty()) return true
            return candOrigin < existOrigin
        }
        return candidate.id.lowercase(Locale.US) < existing.id.lowercase(Locale.US)
    }

    override suspend fun togglePin(id: String): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val index = items.indexOfFirst { it.id.equals(id, ignoreCase = true) }
        if (index < 0) return null
        val existing = items[index]
        if (existing.isDeleted || !existing.canUseContent(now)) return null
        existing.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { clock.receive(it, now) }
        val nextUpdatedAt = maxOf(now, existing.updatedAt.plusMillis(1))
        val updated = existing.copy(
            isPinned = !existing.isPinned,
            updatedAt = nextUpdatedAt,
            hlcTimestamp = clock.tick(now)
        )
        items[index] = updated
        persistLocked()
        updated
    }

    override suspend fun delete(id: String): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val index = items.indexOfFirst { it.id.equals(id, ignoreCase = true) }
        if (index < 0) return null
        val existing = items[index]
        if (existing.isDeleted) return null
        existing.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { clock.receive(it, now) }
        val freshHLC = clock.tick(now)
        val nextUpdatedAt = maxOf(now, existing.updatedAt.plusMillis(1))
        val tombstone = existing.copy(
            text = null,
            payloadData = null,
            thumbnailData = null,
            localMediaFileName = null,
            remoteBlobID = null,
            isPinned = false,
            tags = emptyList(),
            expiresAt = null,
            deletedAt = now,
            updatedAt = nextUpdatedAt,
            hlcTimestamp = freshHLC
        )
        items[index] = tombstone
        persistLocked()
        existing
    }

    override suspend fun attachLocalMedia(
        matching: ClipItem,
        localMediaFileName: String,
        mediaByteSize: Int
    ): ClipItem? = mutex.withLock {
        ensureLoadedLocked()
        val now = Instant.now()
        val index = items.indexOfFirst {
            it.id.equals(matching.id, ignoreCase = true) &&
                !it.isDeleted &&
                it.kind == matching.kind &&
                it.contentHash.equals(matching.contentHash, ignoreCase = true) &&
                it.localMediaFileName == null &&
                it.canUseContent(now)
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
        val expired = items.filter { item ->
            if (item.isDeleted) {
                isTombstoneExpired(item, now)
            } else {
                !item.canUseContent(now)
            }
        }
        if (expired.isNotEmpty()) {
            items.removeAll(expired.toSet())
            persistLocked()
        }
        expired
    }

    private fun isTombstoneExpired(item: ClipItem, now: Instant): Boolean {
        val deletedAt = item.deletedAt ?: return false
        return Duration.between(deletedAt, now).toMillis() >= TOMBSTONE_RETENTION_MS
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
            items.addAll(decoded.filter { it.isDeleted || it.canUseContent() })
        }
    }

    private fun enforceMaxHistoryLocked(now: Instant = Instant.now()) {
        val cap = maxHistoryCount().coerceAtLeast(1)
        val tombstones = items.filter { it.isDeleted && !isTombstoneExpired(it, now) }
        val active = items.filter { !it.isDeleted }
        if (active.size <= cap) {
            if (tombstones.size + active.size != items.size) {
                items.clear()
                items.addAll(active)
                items.addAll(tombstones)
            }
            return
        }
        val pinned = active.filter { it.isPinned }
        val unpinned = active.filter { !it.isPinned }
            .sortedByDescending { it.createdAt }
            .take((cap - pinned.size).coerceAtLeast(0))
        items.clear()
        items.addAll(pinned)
        items.addAll(unpinned)
        items.addAll(tombstones)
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
        const val TOMBSTONE_RETENTION_MS = 7L * 24L * 60L * 60L * 1000L
    }
}
