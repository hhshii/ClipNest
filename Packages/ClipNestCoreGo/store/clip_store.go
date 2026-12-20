package store

import (
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	// DefaultMaxUnpinnedItems matches Swift FileClipStore default maxUnpinnedItems.
	DefaultMaxUnpinnedItems = 200

	// CrossDeviceDedupWindow is the symmetric time window within which items
	// sharing a ContentHash across any devices are collapsed into one canonical item.
	CrossDeviceDedupWindow = 30 * time.Second

	// TombstoneRetention matches Swift ClipStoreDefaults.tombstoneRetention (7 days).
	TombstoneRetention = 7 * 24 * time.Hour
)

// DeviceSummary describes a known origin device present in the ClipStore.
type DeviceSummary struct {
	DeviceID   string    `json:"deviceID"`
	DeviceName string    `json:"deviceName"`
	ItemCount  int       `json:"itemCount"`
	LastSeenAt time.Time `json:"lastSeenAt"`
}

// UpsertStatus describes the result of a ClipStore.Upsert call.
type UpsertStatus int

const (
	UpsertInserted UpsertStatus = iota
	UpsertUpdated
	UpsertIgnoredDuplicate
)

// UpsertOutcome pairs the UpsertStatus with the resulting/existing ClipItem.
type UpsertOutcome struct {
	Status UpsertStatus
	Item   model.ClipItem
}

// ClipStore is the persistence interface for ClipNest clipboard history.
type ClipStore interface {
	Upsert(item model.ClipItem) (UpsertOutcome, error)
	UpdateLocalMedia(id string, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error)
	AttachLocalMedia(expected model.ClipItem, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error)
	List(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error)
	ListFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error)
	ListDevices() ([]DeviceSummary, error)
	Item(id string, includeDeleted bool) (*model.ClipItem, error)
	TogglePin(id string) (*model.ClipItem, error)
	Delete(id string) error
	PruneExpired(now time.Time, maxUnpinnedItems int) error
}

// clipHistory holds the in-memory sorted, deduplicated history matching Swift ClipHistory.
type clipHistory struct {
	items []model.ClipItem
	clock model.HybridLogicalClock
}

func newClipHistory(initial []model.ClipItem) *clipHistory {
	byID := make(map[string]int, len(initial))
	unique := make([]model.ClipItem, 0, len(initial))
	for _, raw := range initial {
		item := raw.Clone()
		if !item.IsDeleted() && item.Text != nil && model.IsExcludedSecretText(*item.Text) {
			continue
		}
		key := strings.ToLower(item.ID)
		if idx, ok := byID[key]; ok {
			if isNewerItem(item, unique[idx]) {
				unique[idx] = preserveOrigin(unique[idx], item)
			}
		} else {
			byID[key] = len(unique)
			unique = append(unique, item)
		}
	}
	sortItems(unique)
	return &clipHistory{
		items: unique,
		clock: model.NewHybridLogicalClock("go-store"),
	}
}

func (h *clipHistory) upsert(item model.ClipItem, now time.Time) UpsertOutcome {
	cloned := item.Clone()
	if !cloned.IsDeleted() && !cloned.CanUseContent(now) {
		return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: cloned}
	}

	if cloned.HLCTimestamp != nil && *cloned.HLCTimestamp != "" {
		h.clock.Receive(*cloned.HLCTimestamp, now)
	}

	existingIdx := -1
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, cloned.ID) {
			existingIdx = i
			break
		}
	}
	if existingIdx >= 0 && (h.items[existingIdx].IsDeleted() || !isExpired(h.items[existingIdx], now)) {
		existing := h.items[existingIdx]
		if !isNewerItem(cloned, existing) {
			return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: existing.Clone()}
		}
		merged := preserveOrigin(existing, cloned)
		h.items[existingIdx] = merged
		if merged.IsDeleted() {
			h.purgeEchoesCoveredByTombstone(merged)
		}
		sortItems(h.items)
		return UpsertOutcome{Status: UpsertUpdated, Item: merged.Clone()}
	}

	// Persist tombstones for unknown IDs so out-of-order older items cannot resurrect them,
	// and purge any pre-deletion cross-device echoes already stored within the 30s window.
	if cloned.IsDeleted() {
		if existingIdx >= 0 {
			h.items[existingIdx] = cloned
		} else {
			h.items = append(h.items, cloned)
		}
		h.purgeEchoesCoveredByTombstone(cloned)
		sortItems(h.items)
		return UpsertOutcome{Status: UpsertInserted, Item: cloned.Clone()}
	}

	// Reject late-arriving pre-deletion echoes covered by an already-persisted tombstone.
	for i := range h.items {
		if isSuppressedByTombstone(cloned, h.items[i]) {
			return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: h.items[i].Clone()}
		}
	}

	// Cross-device & same-device dedup within 30 seconds by ContentHash.
	// Pick the canonical earliest matching active item so merges are order-independent.
	recentIdx := -1
	for i := range h.items {
		cur := h.items[i]
		if cur.IsDeleted() || isExpired(cur, now) {
			continue
		}
		if strings.EqualFold(cur.ContentHash, cloned.ContentHash) &&
			math.Abs(cur.CreatedAt.Time.Sub(cloned.CreatedAt.Time).Seconds()) < CrossDeviceDedupWindow.Seconds() {
			if recentIdx < 0 || isEarlierCanonical(cur, h.items[recentIdx]) {
				recentIdx = i
			}
		}
	}
	if recentIdx >= 0 {
		existing := h.items[recentIdx]
		merged, changed := resolveCanonicalDuplicate(cloned, existing)
		if changed {
			h.items[recentIdx] = merged
			sortItems(h.items)
			return UpsertOutcome{Status: UpsertUpdated, Item: merged.Clone()}
		}
		return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: existing.Clone()}
	}

	// Same-origin consecutive top-of-history dedup (> 30s cold re-capture) without breaking cross-device associativity.
	latestIdx := -1
	for i := range h.items {
		cur := h.items[i]
		if cur.IsDeleted() || isExpired(cur, now) {
			continue
		}
		if latestIdx < 0 || cur.CreatedAt.Time.After(h.items[latestIdx].CreatedAt.Time) ||
			(cur.CreatedAt.Time.Equal(h.items[latestIdx].CreatedAt.Time) && isEarlierCanonical(cur, h.items[latestIdx])) {
			latestIdx = i
		}
	}
	if latestIdx >= 0 {
		latest := h.items[latestIdx]
		if strings.TrimSpace(latest.OriginDeviceID) != "" &&
			latest.OriginDeviceID == cloned.OriginDeviceID &&
			!cloned.CreatedAt.Time.Before(latest.CreatedAt.Time) &&
			strings.EqualFold(latest.ContentHash, cloned.ContentHash) {
			return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: latest.Clone()}
		}
	}

	if existingIdx >= 0 {
		h.items[existingIdx] = cloned
	} else {
		h.items = append(h.items, cloned)
	}
	sortItems(h.items)
	return UpsertOutcome{Status: UpsertInserted, Item: cloned.Clone()}
}

func (h *clipHistory) purgeEchoesCoveredByTombstone(tombstone model.ClipItem) {
	if !tombstone.IsDeleted() || strings.TrimSpace(tombstone.ContentHash) == "" {
		return
	}
	kept := h.items[:0]
	for _, candidate := range h.items {
		if !strings.EqualFold(candidate.ID, tombstone.ID) && isSuppressedByTombstone(candidate, tombstone) {
			continue
		}
		kept = append(kept, candidate)
	}
	h.items = kept
}

func isSuppressedByTombstone(activeItem, tombstone model.ClipItem) bool {
	if activeItem.IsDeleted() || tombstone.DeletedAt == nil || strings.TrimSpace(tombstone.ContentHash) == "" {
		return false
	}
	if !strings.EqualFold(activeItem.ContentHash, tombstone.ContentHash) {
		return false
	}
	if math.Abs(activeItem.CreatedAt.Time.Sub(tombstone.CreatedAt.Time).Seconds()) >= CrossDeviceDedupWindow.Seconds() {
		return false
	}
	return !activeItem.CreatedAt.Time.After(tombstone.DeletedAt.Time)
}

func (h *clipHistory) item(id string, includeDeleted bool, now time.Time) *model.ClipItem {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) {
			cur := h.items[i]
			if !includeDeleted && (cur.IsDeleted() || isExpired(cur, now)) {
				return nil
			}
			out := cur.Clone()
			return &out
		}
	}
	return nil
}

func (h *clipHistory) updateLocalMedia(id, localMediaFileName string, mediaByteSize int, now time.Time) *model.ClipItem {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) && !h.items[i].IsDeleted() && !isExpired(h.items[i], now) {
			name := localMediaFileName
			size := mediaByteSize
			h.items[i].LocalMediaFileName = &name
			h.items[i].MediaByteSize = &size
			h.items[i].UpdatedAt = model.NewTimestamp(now)
			out := h.items[i].Clone()
			return &out
		}
	}
	return nil
}

func (h *clipHistory) attachLocalMedia(expected model.ClipItem, localMediaFileName string, mediaByteSize int, now time.Time) *model.ClipItem {
	for i := range h.items {
		cur := &h.items[i]
		if !strings.EqualFold(cur.ID, expected.ID) {
			continue
		}
		if cur.IsDeleted() || cur.Kind != expected.Kind || !strings.EqualFold(cur.ContentHash, expected.ContentHash) ||
			cur.LocalMediaFileName != nil || !cur.CanUseContent(now) {
			return nil
		}
		name := localMediaFileName
		size := mediaByteSize
		cur.LocalMediaFileName = &name
		cur.MediaByteSize = &size
		cur.UpdatedAt = model.NewTimestamp(now)
		out := cur.Clone()
		return &out
	}
	return nil
}

func (h *clipHistory) listFiltered(limit int, query string, pinnedOnly bool, originDeviceID string, now time.Time) []model.ClipItem {
	needle := strings.ToLower(strings.TrimSpace(query))
	deviceFilter := strings.TrimSpace(originDeviceID)
	out := make([]model.ClipItem, 0, len(h.items))
	for i := range h.items {
		item := h.items[i]
		if pinnedOnly && !item.IsPinned {
			break // pinned items are always sorted first
		}
		if item.IsDeleted() || !item.CanUseContent(now) {
			continue
		}
		if deviceFilter != "" && !strings.EqualFold(strings.TrimSpace(item.OriginDeviceID), deviceFilter) {
			continue
		}
		if needle != "" && !matchesQuery(item, needle) {
			continue
		}
		out = append(out, item.Clone())
		if limit > 0 && len(out) >= limit {
			break
		}
	}
	return out
}

func (h *clipHistory) listDevices(now time.Time) []DeviceSummary {
	byID := make(map[string]*DeviceSummary)
	for i := range h.items {
		item := h.items[i]
		if item.IsDeleted() || !item.CanUseContent(now) {
			continue
		}
		devID := strings.TrimSpace(item.OriginDeviceID)
		if devID == "" {
			continue
		}
		key := strings.ToLower(devID)
		seenAt := item.CreatedAt.Time.UTC()
		if existing, ok := byID[key]; ok {
			existing.ItemCount++
			if seenAt.After(existing.LastSeenAt) {
				existing.LastSeenAt = seenAt
				if name := strings.TrimSpace(item.OriginDeviceName); name != "" {
					existing.DeviceName = name
				}
			} else if existing.DeviceName == "" && strings.TrimSpace(item.OriginDeviceName) != "" {
				existing.DeviceName = strings.TrimSpace(item.OriginDeviceName)
			}
		} else {
			name := strings.TrimSpace(item.OriginDeviceName)
			if name == "" {
				name = devID
			}
			byID[key] = &DeviceSummary{
				DeviceID:   devID,
				DeviceName: name,
				ItemCount:  1,
				LastSeenAt: seenAt,
			}
		}
	}
	out := make([]DeviceSummary, 0, len(byID))
	for _, s := range byID {
		out = append(out, *s)
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].LastSeenAt.Equal(out[j].LastSeenAt) {
			return out[i].LastSeenAt.After(out[j].LastSeenAt)
		}
		return out[i].DeviceID < out[j].DeviceID
	})
	return out
}

func isNewerItem(candidate, existing model.ClipItem) bool {
	if candidate.HLCTimestamp != nil && *candidate.HLCTimestamp != "" &&
		existing.HLCTimestamp != nil && *existing.HLCTimestamp != "" {
		cmp := model.CompareHLCTimestamps(*candidate.HLCTimestamp, *existing.HLCTimestamp)
		if cmp > 0 {
			return true
		}
		if cmp < 0 {
			return false
		}
		if candidate.IsDeleted() != existing.IsDeleted() {
			return candidate.IsDeleted()
		}
		if candidate.IsPinned != existing.IsPinned {
			return candidate.IsPinned
		}
		return false
	}
	if candidate.UpdatedAt.Time.After(existing.UpdatedAt.Time) {
		return true
	}
	if candidate.UpdatedAt.Time.Before(existing.UpdatedAt.Time) {
		return false
	}
	if candidate.IsDeleted() != existing.IsDeleted() {
		return candidate.IsDeleted()
	}
	candHasHLC := candidate.HLCTimestamp != nil && *candidate.HLCTimestamp != ""
	existHasHLC := existing.HLCTimestamp != nil && *existing.HLCTimestamp != ""
	if candHasHLC && !existHasHLC {
		return true
	}
	if !candHasHLC && existHasHLC {
		return false
	}
	if candidate.IsPinned != existing.IsPinned {
		return candidate.IsPinned
	}
	return false
}

func preserveOrigin(existing, incoming model.ClipItem) model.ClipItem {
	if existing.IsDeleted() {
		return incoming
	}
	merged := incoming.Clone()
	if strings.TrimSpace(existing.OriginDeviceID) != "" {
		merged.OriginDeviceID = existing.OriginDeviceID
	}
	if strings.TrimSpace(existing.OriginDeviceName) != "" {
		merged.OriginDeviceName = existing.OriginDeviceName
	}
	if !merged.IsDeleted() && strings.EqualFold(existing.ContentHash, merged.ContentHash) {
		if merged.LocalMediaFileName == nil && existing.LocalMediaFileName != nil {
			v := *existing.LocalMediaFileName
			merged.LocalMediaFileName = &v
		}
		if merged.MediaByteSize == nil && existing.MediaByteSize != nil {
			v := *existing.MediaByteSize
			merged.MediaByteSize = &v
		}
		if merged.RemoteBlobID == nil && existing.RemoteBlobID != nil {
			v := *existing.RemoteBlobID
			merged.RemoteBlobID = &v
		}
		if len(merged.ThumbnailData) == 0 && len(existing.ThumbnailData) > 0 {
			merged.ThumbnailData = append([]byte(nil), existing.ThumbnailData...)
		}
		if merged.Kind == model.KindImage &&
			(merged.Text == nil || strings.TrimSpace(*merged.Text) == "") &&
			existing.Text != nil && strings.TrimSpace(*existing.Text) != "" {
			v := *existing.Text
			merged.Text = &v
		}
	}
	return merged
}

func isEarlierCanonical(candidate, existing model.ClipItem) bool {
	if candidate.CreatedAt.Time.Before(existing.CreatedAt.Time) {
		return true
	}
	if candidate.CreatedAt.Time.After(existing.CreatedAt.Time) {
		return false
	}
	candOrigin := strings.TrimSpace(candidate.OriginDeviceID)
	existOrigin := strings.TrimSpace(existing.OriginDeviceID)
	if candOrigin != existOrigin {
		if candOrigin == "" {
			return false
		}
		if existOrigin == "" {
			return true
		}
		return candOrigin < existOrigin
	}
	return strings.ToLower(candidate.ID) < strings.ToLower(existing.ID)
}

func mergeCanonicalDuplicate(winner, loser model.ClipItem) model.ClipItem {
	merged := winner.Clone()
	if strings.TrimSpace(merged.OriginDeviceID) == "" && strings.TrimSpace(loser.OriginDeviceID) != "" {
		merged.OriginDeviceID = loser.OriginDeviceID
	}
	if strings.TrimSpace(merged.OriginDeviceName) == "" && strings.TrimSpace(loser.OriginDeviceName) != "" {
		merged.OriginDeviceName = loser.OriginDeviceName
	}
	merged.IsPinned = winner.IsPinned || loser.IsPinned
	if merged.LocalMediaFileName == nil && loser.LocalMediaFileName != nil {
		v := *loser.LocalMediaFileName
		merged.LocalMediaFileName = &v
	}
	if merged.RemoteBlobID == nil && loser.RemoteBlobID != nil {
		v := *loser.RemoteBlobID
		merged.RemoteBlobID = &v
	}
	if merged.MediaByteSize == nil && loser.MediaByteSize != nil {
		v := *loser.MediaByteSize
		merged.MediaByteSize = &v
	}
	if len(merged.ThumbnailData) == 0 && len(loser.ThumbnailData) > 0 {
		merged.ThumbnailData = append([]byte(nil), loser.ThumbnailData...)
	}
	if len(merged.Tags) == 0 && len(loser.Tags) > 0 {
		merged.Tags = append([]string(nil), loser.Tags...)
	}
	return merged
}

func resolveCanonicalDuplicate(incoming, existing model.ClipItem) (model.ClipItem, bool) {
	incomingWins := isEarlierCanonical(incoming, existing)
	var winner, loser model.ClipItem
	if incomingWins {
		winner, loser = incoming, existing
	} else {
		winner, loser = existing, incoming
	}
	merged := mergeCanonicalDuplicate(winner, loser)
	if incomingWins || !equalMergedMetadata(merged, existing) {
		return merged, true
	}
	return existing, false
}

func equalMergedMetadata(a, b model.ClipItem) bool {
	if !strings.EqualFold(a.ID, b.ID) ||
		a.OriginDeviceID != b.OriginDeviceID ||
		a.OriginDeviceName != b.OriginDeviceName ||
		a.IsPinned != b.IsPinned ||
		!a.CreatedAt.Time.Equal(b.CreatedAt.Time) {
		return false
	}
	if !equalStringPtr(a.LocalMediaFileName, b.LocalMediaFileName) ||
		!equalStringPtr(a.RemoteBlobID, b.RemoteBlobID) ||
		!equalIntPtr(a.MediaByteSize, b.MediaByteSize) {
		return false
	}
	if len(a.ThumbnailData) != len(b.ThumbnailData) {
		return false
	}
	for i := range a.ThumbnailData {
		if a.ThumbnailData[i] != b.ThumbnailData[i] {
			return false
		}
	}
	if len(a.Tags) != len(b.Tags) {
		return false
	}
	for i := range a.Tags {
		if a.Tags[i] != b.Tags[i] {
			return false
		}
	}
	return true
}

func equalStringPtr(a, b *string) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func equalIntPtr(a, b *int) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func (h *clipHistory) togglePin(id string, now time.Time) *model.ClipItem {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) && !h.items[i].IsDeleted() && !isExpired(h.items[i], now) {
			if h.items[i].HLCTimestamp != nil && *h.items[i].HLCTimestamp != "" {
				h.clock.Receive(*h.items[i].HLCTimestamp, now)
			}
			h.items[i].IsPinned = !h.items[i].IsPinned
			nextUpdated := now.UTC()
			minUpdated := h.items[i].UpdatedAt.Time.Add(time.Millisecond)
			if minUpdated.After(nextUpdated) {
				nextUpdated = minUpdated
			}
			h.items[i].UpdatedAt = model.Timestamp{Time: nextUpdated}
			hlc := h.clock.Tick(now)
			h.items[i].HLCTimestamp = &hlc
			updated := h.items[i].Clone()
			sortItems(h.items)
			return &updated
		}
	}
	return nil
}

func (h *clipHistory) delete(id string, now time.Time) bool {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) {
			existing := h.items[i]
			if existing.IsDeleted() {
				return false
			}
			if existing.HLCTimestamp != nil && *existing.HLCTimestamp != "" {
				h.clock.Receive(*existing.HLCTimestamp, now)
			}
			freshHLC := h.clock.Tick(now)
			delTS := model.Timestamp{Time: now.UTC()}
			nextUpdated := now.UTC()
			minUpdated := existing.UpdatedAt.Time.Add(time.Millisecond)
			if minUpdated.After(nextUpdated) {
				nextUpdated = minUpdated
			}
			tombstone := existing.Clone()
			tombstone.Text = nil
			tombstone.PayloadData = nil
			tombstone.ThumbnailData = nil
			tombstone.LocalMediaFileName = nil
			tombstone.RemoteBlobID = nil
			tombstone.IsPinned = false
			tombstone.Tags = []string{}
			tombstone.ExpiresAt = nil
			tombstone.DeletedAt = &delTS
			tombstone.UpdatedAt = model.Timestamp{Time: nextUpdated}
			tombstone.HLCTimestamp = &freshHLC
			h.items[i] = tombstone
			sortItems(h.items)
			return true
		}
	}
	return false
}

func (h *clipHistory) pruneExpired(now time.Time, maxUnpinned int) bool {
	if maxUnpinned < 0 {
		maxUnpinned = 0
	}
	kept := make([]model.ClipItem, 0, len(h.items))
	unpinned := 0
	changed := false
	for _, item := range h.items {
		if item.IsDeleted() {
			if now.Sub(item.DeletedAt.Time) >= TombstoneRetention {
				changed = true
				continue
			}
			kept = append(kept, item)
			continue
		}
		if isExpired(item, now) {
			changed = true
			continue
		}
		if !item.IsPinned {
			unpinned++
			if unpinned > maxUnpinned {
				changed = true
				continue
			}
		}
		kept = append(kept, item)
	}
	if changed {
		h.items = kept
	}
	return changed
}

func sortItems(items []model.ClipItem) {
	sort.SliceStable(items, func(i, j int) bool {
		if items[i].IsPinned != items[j].IsPinned {
			return items[i].IsPinned
		}
		return items[i].CreatedAt.Time.After(items[j].CreatedAt.Time)
	})
}

func isExpired(item model.ClipItem, now time.Time) bool {
	return item.ExpiresAt != nil && !item.ExpiresAt.Time.After(now)
}

func matchesQuery(item model.ClipItem, needle string) bool {
	if item.Text != nil && strings.Contains(strings.ToLower(*item.Text), needle) {
		return true
	}
	for _, tag := range item.Tags {
		if strings.Contains(strings.ToLower(tag), needle) {
			return true
		}
	}
	return strings.Contains(strings.ToLower(item.OriginDeviceName), needle)
}

// MemoryClipStore is a thread-safe in-memory ClipStore.
type MemoryClipStore struct {
	mu      sync.RWMutex
	history *clipHistory
}

// NewMemoryClipStore creates an in-memory ClipStore with optional initial items.
func NewMemoryClipStore(initial ...model.ClipItem) *MemoryClipStore {
	return &MemoryClipStore{history: newClipHistory(initial)}
}

func (s *MemoryClipStore) Upsert(item model.ClipItem) (UpsertOutcome, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.history.upsert(item, time.Now().UTC()), nil
}

func (s *MemoryClipStore) UpdateLocalMedia(id, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.history.updateLocalMedia(id, localMediaFileName, mediaByteSize, time.Now().UTC()), nil
}

func (s *MemoryClipStore) AttachLocalMedia(expected model.ClipItem, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.history.attachLocalMedia(expected, localMediaFileName, mediaByteSize, time.Now().UTC()), nil
}

func (s *MemoryClipStore) List(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error) {
	return s.ListFiltered(limit, query, pinnedOnly, "")
}

func (s *MemoryClipStore) ListFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.history.listFiltered(limit, query, pinnedOnly, originDeviceID, time.Now().UTC()), nil
}

func (s *MemoryClipStore) ListDevices() ([]DeviceSummary, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.history.listDevices(time.Now().UTC()), nil
}

func (s *MemoryClipStore) Item(id string, includeDeleted bool) (*model.ClipItem, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.history.item(id, includeDeleted, time.Now().UTC()), nil
}

func (s *MemoryClipStore) TogglePin(id string) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.history.togglePin(id, time.Now().UTC()), nil
}

func (s *MemoryClipStore) Delete(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.history.delete(id, time.Now().UTC())
	return nil
}

func (s *MemoryClipStore) PruneExpired(now time.Time, maxUnpinnedItems int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.history.pruneExpired(now, maxUnpinnedItems)
	return nil
}

// FileClipStore is a thread-safe, atomic JSON file-backed ClipStore (`clips-v1.json`).
type FileClipStore struct {
	mu               sync.Mutex
	path             string
	maxUnpinnedItems int
	history          *clipHistory
	loaded           bool
	lastModTime      time.Time
	lastSize         int64
}

// NewFileClipStore constructs a FileClipStore at path. If maxUnpinnedItems <= 0, DefaultMaxUnpinnedItems is used.
func NewFileClipStore(path string, maxUnpinnedItems int) *FileClipStore {
	if maxUnpinnedItems <= 0 {
		maxUnpinnedItems = DefaultMaxUnpinnedItems
	}
	return &FileClipStore{
		path:             path,
		maxUnpinnedItems: maxUnpinnedItems,
		history:          newClipHistory(nil),
	}
}

func (s *FileClipStore) Upsert(item model.ClipItem) (UpsertOutcome, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return UpsertOutcome{}, err
	}
	now := time.Now().UTC()
	outcome := s.history.upsert(item, now)
	if outcome.Status == UpsertIgnoredDuplicate {
		return outcome, nil
	}
	s.history.pruneExpired(now, s.maxUnpinnedItems)
	if err := s.persistLocked(); err != nil {
		return UpsertOutcome{}, err
	}
	return outcome, nil
}

func (s *FileClipStore) UpdateLocalMedia(id, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	updated := s.history.updateLocalMedia(id, localMediaFileName, mediaByteSize, time.Now().UTC())
	if updated == nil {
		return nil, nil
	}
	if err := s.persistLocked(); err != nil {
		return nil, err
	}
	return updated, nil
}

func (s *FileClipStore) AttachLocalMedia(expected model.ClipItem, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	updated := s.history.attachLocalMedia(expected, localMediaFileName, mediaByteSize, time.Now().UTC())
	if updated == nil {
		return nil, nil
	}
	if err := s.persistLocked(); err != nil {
		return nil, err
	}
	return updated, nil
}

func (s *FileClipStore) List(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error) {
	return s.ListFiltered(limit, query, pinnedOnly, "")
}

func (s *FileClipStore) ListFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	return s.history.listFiltered(limit, query, pinnedOnly, originDeviceID, time.Now().UTC()), nil
}

func (s *FileClipStore) ListDevices() ([]DeviceSummary, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	return s.history.listDevices(time.Now().UTC()), nil
}

func (s *FileClipStore) Item(id string, includeDeleted bool) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	return s.history.item(id, includeDeleted, time.Now().UTC()), nil
}

func (s *FileClipStore) TogglePin(id string) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return nil, err
	}
	updated := s.history.togglePin(id, time.Now().UTC())
	if updated == nil {
		return nil, nil
	}
	if err := s.persistLocked(); err != nil {
		return nil, err
	}
	return updated, nil
}

func (s *FileClipStore) Delete(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return err
	}
	if !s.history.delete(id, time.Now().UTC()) {
		return nil
	}
	return s.persistLocked()
}

func (s *FileClipStore) PruneExpired(now time.Time, maxUnpinnedItems int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reloadIfChangedLocked(); err != nil {
		return err
	}
	if !s.history.pruneExpired(now, maxUnpinnedItems) {
		return nil
	}
	return s.persistLocked()
}

func (s *FileClipStore) reloadIfChangedLocked() error {
	info, err := os.Stat(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.history = newClipHistory(nil)
			s.loaded = true
			s.lastModTime = time.Time{}
			s.lastSize = 0
			return nil
		}
		return err
	}
	if s.loaded && info.ModTime().Equal(s.lastModTime) && info.Size() == s.lastSize {
		return nil
	}
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			s.history = newClipHistory(nil)
			s.loaded = true
			return nil
		}
		return err
	}
	var items []model.ClipItem
	if len(strings.TrimSpace(string(data))) > 0 {
		if err := json.Unmarshal(data, &items); err != nil {
			return err
		}
	}
	s.history = newClipHistory(items)
	s.loaded = true
	s.lastModTime = info.ModTime()
	s.lastSize = info.Size()
	return nil
}

func (s *FileClipStore) persistLocked() error {
	payload, err := json.Marshal(s.history.items)
	if err != nil {
		return err
	}
	if err := writeFileAtomic(s.path, payload, 0o600); err != nil {
		return err
	}
	if info, err := os.Stat(s.path); err == nil {
		s.lastModTime = info.ModTime()
		s.lastSize = info.Size()
	}
	s.loaded = true
	return nil
}

// PreferencesStore persists model.SyncPreferences atomically as JSON.
type PreferencesStore struct {
	mu   sync.Mutex
	path string
}

// NewPreferencesStore constructs a PreferencesStore at path.
func NewPreferencesStore(path string) *PreferencesStore {
	return &PreferencesStore{path: path}
}

// Load reads SyncPreferences from disk, returning DefaultSyncPreferences if missing.
func (p *PreferencesStore) Load() (model.SyncPreferences, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	data, err := os.ReadFile(p.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return model.DefaultSyncPreferences(), nil
		}
		return model.DefaultSyncPreferences(), err
	}
	prefs := model.DefaultSyncPreferences()
	if err := json.Unmarshal(data, &prefs); err != nil {
		return model.DefaultSyncPreferences(), err
	}
	return prefs.Normalized(), nil
}

// Save writes SyncPreferences atomically to disk.
func (p *PreferencesStore) Save(prefs model.SyncPreferences) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	data, err := json.MarshalIndent(prefs.Normalized(), "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return writeFileAtomic(p.path, data, 0o600)
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".clipnest-tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
