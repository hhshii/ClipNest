package app.fawen.clipnest.storage

import app.fawen.clipnest.model.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.jsonArray
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Duration
import java.time.Instant
import java.util.Locale
import kotlin.math.abs

data class ClipDeviceSummary(val deviceID: String, val deviceName: String, val itemCount: Int, val lastSeenAt: Instant)

sealed class UpsertOutcome {
    data class Inserted(val item: ClipItem) : UpsertOutcome()
    data class Updated(val item: ClipItem) : UpsertOutcome()
    data class IgnoredDuplicate(val existing: ClipItem) : UpsertOutcome()
}

interface ClipStore {
    suspend fun list(limit: Int? = null, query: String? = null, pinnedOnly: Boolean = false, originDeviceID: String? = null): List<ClipItem>
    suspend fun latestActiveItem(): ClipItem? = list().maxByOrNull { it.createdAt }
    suspend fun listDevices(now: Instant = Instant.now()): List<ClipDeviceSummary>
    suspend fun item(id: String, includeDeleted: Boolean = false): ClipItem?
    suspend fun upsert(item: ClipItem): UpsertOutcome
    suspend fun togglePin(id: String): ClipItem?
    suspend fun delete(id: String): ClipItem?
    suspend fun attachLocalMedia(matching: ClipItem, localMediaFileName: String, mediaByteSize: Int): ClipItem?
    suspend fun pruneExpired(now: Instant = Instant.now()): List<ClipItem>
}

class FileClipStore(
    private val file: File,
    private val maxHistoryCount: () -> Int = { 500 }
) : ClipStore {
    private val mutex = Mutex()
    private var loaded = false
    private var needsBackup = false
    private val items = mutableListOf<ClipItem>()
    private val clock = HybridLogicalClock("android-store")

    private fun ClipItem.isActiveAt(now: Instant) = !isDeleted && canUseContent(now)
    private fun findIndex(id: String) = items.indexOfFirst { it.id.equals(id, true) }
    private suspend inline fun <T> withLoaded(now: Instant = Instant.now(), block: (Instant) -> T): T =
        mutex.withLock { ensureLoadedLocked(); block(now) }

    override suspend fun list(limit: Int?, query: String?, pinnedOnly: Boolean, originDeviceID: String?) = withLoaded { now ->
        val q = query.orEmpty().trim(); val origin = originDeviceID?.trim()
        val seq = items.asSequence().filter {
            it.isActiveAt(now) && (!pinnedOnly || it.isPinned) && (origin.isNullOrEmpty() || it.originDeviceID == origin) && it.matchesSearch(q)
        }
        if (limit != null && limit > 0) seq.take(limit).toList() else seq.toList()
    }

    override suspend fun latestActiveItem() = withLoaded { now -> items.asSequence().filter { it.isActiveAt(now) }.maxByOrNull { it.createdAt } }
    override suspend fun item(id: String, includeDeleted: Boolean) = withLoaded { now ->
        items.firstOrNull { it.id.equals(id, true) }?.takeIf { includeDeleted || it.isActiveAt(now) }
    }

    override suspend fun listDevices(now: Instant) = withLoaded(now) { at ->
        items.asSequence().filter { it.isActiveAt(at) && it.originDeviceID.isNotBlank() }
            .groupBy { it.originDeviceID.trim() }
            .map { (devID, group) ->
                val latest = group.maxBy { it.createdAt }
                val name = group.sortedByDescending { it.createdAt }.firstOrNull { it.originDeviceName.isNotBlank() }?.originDeviceName ?: devID
                ClipDeviceSummary(devID, name, group.size, latest.createdAt)
            }
            .sortedWith(compareByDescending<ClipDeviceSummary> { it.lastSeenAt }.thenBy { it.deviceID })
    }

    override suspend fun upsert(item: ClipItem): UpsertOutcome = withLoaded { now ->
        if (!item.isDeleted && !item.canUseContent(now)) return@withLoaded UpsertOutcome.IgnoredDuplicate(item)
        item.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { clock.receive(it, now) }

        val byIdIndex = findIndex(item.id)
        if (byIdIndex >= 0 && (items[byIdIndex].isDeleted || items[byIdIndex].canUseContent(now))) {
            val existing = items[byIdIndex]
            return@withLoaded if (isNewer(item, existing)) {
                val preserved = preserveOriginAndMedia(existing, item)
                items[byIdIndex] = preserved
                if (preserved.isDeleted) purgeEchoesCoveredByTombstoneLocked(preserved)
                persistLocked(now)
                UpsertOutcome.Updated(preserved)
            } else UpsertOutcome.IgnoredDuplicate(existing)
        }
        if (item.isDeleted) {
            if (byIdIndex >= 0) items.removeAt(byIdIndex)
            items.add(0, item)
            purgeEchoesCoveredByTombstoneLocked(item)
            persistLocked(now)
            return@withLoaded UpsertOutcome.Inserted(item)
        }
        items.firstOrNull { isSuppressedByTombstone(item, it) }?.let { return@withLoaded UpsertOutcome.IgnoredDuplicate(it) }

        val recentIdx = items.indices.filter { i ->
            val e = items[i]
            e.isActiveAt(now) && e.contentHash.equals(item.contentHash, true) &&
                abs(Duration.between(e.createdAt, item.createdAt).toMillis()) < RECENT_DEDUP_WINDOW_MS
        }.minWithOrNull { a, b -> compareCanonical(items[a], items[b]) }
        if (recentIdx != null) return@withLoaded resolveCanonicalDuplicateLocked(recentIdx, item, now)

        val latest = items.asSequence().filter { it.isActiveAt(now) }
            .maxWithOrNull(compareBy<ClipItem> { it.createdAt }.thenComparator { a, b -> compareCanonical(b, a) })
        if (latest != null && latest.originDeviceID.isNotBlank() && latest.originDeviceID == item.originDeviceID &&
            !item.createdAt.isBefore(latest.createdAt) && latest.contentHash.equals(item.contentHash, true)
        ) return@withLoaded UpsertOutcome.IgnoredDuplicate(latest)

        if (byIdIndex >= 0) items.removeAt(byIdIndex)
        items.add(0, item)
        persistLocked(now)
        UpsertOutcome.Inserted(item)
    }

    private fun mergeMediaMetadata(primary: ClipItem, fallback: ClipItem) = primary.copy(
        localMediaFileName = primary.localMediaFileName ?: fallback.localMediaFileName,
        mediaByteSize = primary.mediaByteSize ?: fallback.mediaByteSize,
        remoteBlobID = primary.remoteBlobID ?: fallback.remoteBlobID,
        thumbnailData = primary.thumbnailData?.takeIf { it.isNotEmpty() } ?: fallback.thumbnailData
    )

    private fun preserveOriginAndMedia(existing: ClipItem, incoming: ClipItem): ClipItem {
        if (existing.isDeleted) return incoming
        val base = incoming.copy(
            originDeviceID = existing.originDeviceID.ifBlank { incoming.originDeviceID },
            originDeviceName = existing.originDeviceName.ifBlank { incoming.originDeviceName }
        )
        if (base.isDeleted || !existing.contentHash.equals(base.contentHash, true)) return base
        val keepText = if (base.kind == ClipContentKind.IMAGE && base.text.isNullOrBlank() && !existing.text.isNullOrBlank()) existing.text else base.text
        return mergeMediaMetadata(base, existing).copy(text = keepText)
    }

    private fun isSuppressedByTombstone(active: ClipItem, tombstone: ClipItem): Boolean {
        val deletedAt = tombstone.deletedAt ?: return false
        return !active.isDeleted && tombstone.contentHash.isNotBlank() && active.contentHash.equals(tombstone.contentHash, true) &&
            abs(Duration.between(active.createdAt, tombstone.createdAt).toMillis()) < RECENT_DEDUP_WINDOW_MS && !active.createdAt.isAfter(deletedAt)
    }

    private fun purgeEchoesCoveredByTombstoneLocked(tombstone: ClipItem) {
        if (tombstone.isDeleted && tombstone.contentHash.isNotBlank()) {
            items.removeAll { !it.id.equals(tombstone.id, true) && isSuppressedByTombstone(it, tombstone) }
        }
    }

    private fun resolveCanonicalDuplicateLocked(existingIndex: Int, candidate: ClipItem, now: Instant): UpsertOutcome {
        val existing = items[existingIndex]
        val incomingWins = compareCanonical(candidate, existing) < 0
        val (winner, loser) = if (incomingWins) candidate to existing else existing to candidate
        val merged = mergeMediaMetadata(winner, loser).copy(
            originDeviceID = winner.originDeviceID.ifBlank { loser.originDeviceID },
            originDeviceName = winner.originDeviceName.ifBlank { loser.originDeviceName },
            isPinned = winner.isPinned || loser.isPinned, tags = winner.tags.ifEmpty { loser.tags }
        )
        return if (incomingWins || merged != existing) {
            items[existingIndex] = merged; persistLocked(now); UpsertOutcome.Updated(merged)
        } else UpsertOutcome.IgnoredDuplicate(existing)
    }

    private fun isNewer(candidate: ClipItem, existing: ClipItem): Boolean {
        val cHlc = candidate.hlcTimestamp?.takeIf { it.isNotEmpty() }
        val eHlc = existing.hlcTimestamp?.takeIf { it.isNotEmpty() }
        val cmp = if (cHlc != null && eHlc != null) HybridLogicalClock.compare(cHlc, eHlc) else candidate.updatedAt.compareTo(existing.updatedAt)
        return when {
            cmp != 0 -> cmp > 0
            candidate.isDeleted != existing.isDeleted -> candidate.isDeleted
            (cHlc != null) != (eHlc != null) -> cHlc != null
            candidate.isPinned != existing.isPinned -> candidate.isPinned
            else -> false
        }
    }

    private fun compareCanonical(a: ClipItem, b: ClipItem): Int {
        a.createdAt.compareTo(b.createdAt).takeIf { it != 0 }?.let { return it }
        val ao = a.originDeviceID.trim(); val bo = b.originDeviceID.trim()
        if (ao != bo) return when { ao.isEmpty() -> 1; bo.isEmpty() -> -1; else -> ao.compareTo(bo) }
        return a.id.lowercase(Locale.US).compareTo(b.id.lowercase(Locale.US))
    }

    private fun nextVersion(existing: ClipItem, now: Instant): Pair<Instant, String> {
        existing.hlcTimestamp?.takeIf { it.isNotEmpty() }?.let { clock.receive(it, now) }
        return maxOf(now, existing.updatedAt.plusMillis(1)) to clock.tick(now)
    }

    override suspend fun togglePin(id: String) = withLoaded { now ->
        val index = findIndex(id).takeIf { it >= 0 } ?: return@withLoaded null
        val existing = items[index].takeIf { it.isActiveAt(now) } ?: return@withLoaded null
        val (updatedAt, hlc) = nextVersion(existing, now)
        existing.copy(isPinned = !existing.isPinned, updatedAt = updatedAt, hlcTimestamp = hlc).also { items[index] = it; persistLocked(now) }
    }

    override suspend fun delete(id: String) = withLoaded { now ->
        val index = findIndex(id).takeIf { it >= 0 } ?: return@withLoaded null
        val existing = items[index].takeIf { !it.isDeleted } ?: return@withLoaded null
        val (updatedAt, hlc) = nextVersion(existing, now)
        val tombstone = existing.asTombstone(now, updatedAt, hlc)
        items[index] = tombstone; purgeEchoesCoveredByTombstoneLocked(tombstone); persistLocked(now)
        existing
    }

    override suspend fun attachLocalMedia(matching: ClipItem, localMediaFileName: String, mediaByteSize: Int) = withLoaded { now ->
        val index = items.indexOfFirst {
            it.id.equals(matching.id, true) && it.isActiveAt(now) && it.kind == matching.kind &&
                it.localMediaFileName == null && it.contentHash.equals(matching.contentHash, true)
        }.takeIf { it >= 0 } ?: return@withLoaded null
        items[index].copy(localMediaFileName = localMediaFileName, mediaByteSize = mediaByteSize, payloadData = null)
            .also { items[index] = it; persistLocked(now) }
    }

    override suspend fun pruneExpired(now: Instant) = withLoaded(now) { at ->
        val expired = mutableListOf<ClipItem>()
        items.removeAll { item ->
            (if (item.isDeleted) isTombstoneExpired(item, at) else !item.canUseContent(at)).also { if (it) expired.add(item) }
        }
        if (expired.isNotEmpty()) persistLocked(at)
        expired
    }

    private fun isTombstoneExpired(item: ClipItem, now: Instant) =
        item.deletedAt?.let { Duration.between(it, now).toMillis() >= TOMBSTONE_RETENTION_MS } == true

    private fun ensureLoadedLocked() {
        if (loaded) return
        val content = if (file.exists()) file.readText() else ""
        needsBackup = false; items.clear()
        if (content.isNotBlank()) {
            val json = ClipNestJson.json
            val decoded = runCatching { json.decodeFromString(serializer, content) }.getOrElse {
                needsBackup = true
                runCatching { json.parseToJsonElement(content).jsonArray }.getOrNull().orEmpty()
                    .mapNotNull { runCatching { json.decodeFromJsonElement<ClipItem>(it) }.getOrNull() }
            }
            items.addAll(decoded); sortAndLimitLocked(Instant.now())
        }
        loaded = true
    }

    private fun sortAndLimitLocked(now: Instant) {
        items.sortWith(historyOrder)
        val cap = maxHistoryCount().coerceAtLeast(1)
        var unpinned = 0
        items.removeAll { item ->
            when { item.isDeleted -> isTombstoneExpired(item, now); !item.canUseContent(now) -> true; item.isPinned -> false; else -> ++unpinned > cap }
        }
    }

    private fun persistLocked(now: Instant = Instant.now()) {
        loaded = false; sortAndLimitLocked(now)
        val encoded = ClipNestJson.json.encodeToString(serializer, items)
        val dir = file.absoluteFile.parentFile?.apply { mkdirs() }
        val tmp = File.createTempFile("clips-", ".tmp", dir)
        try {
            tmp.writeText(encoded)
            if (needsBackup) { file.copyTo(File.createTempFile("clips-recovery-", ".json", dir), overwrite = true); needsBackup = false }
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            loaded = true
        } finally { tmp.delete() }
    }

    companion object {
        private val serializer = ListSerializer(ClipItem.serializer())
        private val historyOrder = compareByDescending<ClipItem> { it.isPinned }.thenByDescending { it.createdAt }
        const val RECENT_DEDUP_WINDOW_MS = 30_000L
        const val TOMBSTONE_RETENTION_MS = 7L * 24L * 60L * 60L * 1000L
    }
}
