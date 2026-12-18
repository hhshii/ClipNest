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
	TogglePin(id string) (*model.ClipItem, error)
	Delete(id string) error
	PruneExpired(now time.Time, maxUnpinnedItems int) error
}

// clipHistory holds the in-memory sorted, deduplicated history matching Swift ClipHistory.
type clipHistory struct {
	items []model.ClipItem
}

func newClipHistory(initial []model.ClipItem) *clipHistory {
	byID := make(map[string]int, len(initial))
	unique := make([]model.ClipItem, 0, len(initial))
	for _, raw := range initial {
		item := raw.Clone()
		if item.Text != nil && model.IsExcludedSecretText(*item.Text) {
			continue
		}
		key := strings.ToLower(item.ID)
		if idx, ok := byID[key]; ok {
			if item.UpdatedAt.Time.After(unique[idx].UpdatedAt.Time) {
				if strings.TrimSpace(unique[idx].OriginDeviceID) != "" {
					item.OriginDeviceID = unique[idx].OriginDeviceID
				}
				if strings.TrimSpace(unique[idx].OriginDeviceName) != "" {
					item.OriginDeviceName = unique[idx].OriginDeviceName
				}
				unique[idx] = item
			}
		} else {
			byID[key] = len(unique)
			unique = append(unique, item)
		}
	}
	sortItems(unique)
	return &clipHistory{items: unique}
}

func (h *clipHistory) upsert(item model.ClipItem, now time.Time) UpsertOutcome {
	cloned := item.Clone()
	if !cloned.CanUseContent(now) {
		return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: cloned}
	}

	existingIdx := -1
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, cloned.ID) {
			existingIdx = i
			break
		}
	}
	if existingIdx >= 0 && !isExpired(h.items[existingIdx], now) {
		existing := h.items[existingIdx]
		if !cloned.UpdatedAt.Time.After(existing.UpdatedAt.Time) {
			return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: existing.Clone()}
		}
		// Origin preservation: never let same-UUID updates clobber the original creator.
		if strings.TrimSpace(existing.OriginDeviceID) != "" {
			cloned.OriginDeviceID = existing.OriginDeviceID
		}
		if strings.TrimSpace(existing.OriginDeviceName) != "" {
			cloned.OriginDeviceName = existing.OriginDeviceName
		}
		h.items[existingIdx] = cloned
		sortItems(h.items)
		return UpsertOutcome{Status: UpsertUpdated, Item: cloned.Clone()}
	}

	// Dedup against latest non-expired item (across pinned and unpinned)
	latestIdx := -1
	for i := range h.items {
		if isExpired(h.items[i], now) {
			continue
		}
		if latestIdx < 0 || h.items[i].CreatedAt.Time.After(h.items[latestIdx].CreatedAt.Time) {
			latestIdx = i
		}
	}
	if latestIdx >= 0 && h.items[latestIdx].ContentHash == cloned.ContentHash {
		latest := h.items[latestIdx]
		if cloned.CreatedAt.Time.Before(latest.CreatedAt.Time) {
			merged := mergeCanonicalDuplicate(cloned, latest)
			h.items[latestIdx] = merged
			sortItems(h.items)
			return UpsertOutcome{Status: UpsertUpdated, Item: merged.Clone()}
		}
		return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: latest.Clone()}
	}

	// Cross-device dedup within 30 seconds by ContentHash.
	// Canonical winner keeps earliest CreatedAt (tie-break: smaller OriginDeviceID).
	for i := range h.items {
		cur := h.items[i]
		if isExpired(cur, now) {
			continue
		}
		if cur.ContentHash == cloned.ContentHash &&
			math.Abs(cur.CreatedAt.Time.Sub(cloned.CreatedAt.Time).Seconds()) < CrossDeviceDedupWindow.Seconds() {
			if isEarlierCanonical(cloned, cur) {
				merged := mergeCanonicalDuplicate(cloned, cur)
				h.items[i] = merged
				sortItems(h.items)
				return UpsertOutcome{Status: UpsertUpdated, Item: merged.Clone()}
			}
			return UpsertOutcome{Status: UpsertIgnoredDuplicate, Item: cur.Clone()}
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

func (h *clipHistory) updateLocalMedia(id, localMediaFileName string, mediaByteSize int, now time.Time) *model.ClipItem {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) && !isExpired(h.items[i], now) {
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
		if cur.Kind != expected.Kind || cur.ContentHash != expected.ContentHash ||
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
		if !item.CanUseContent(now) {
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
		if !item.CanUseContent(now) {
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

func isEarlierCanonical(candidate, existing model.ClipItem) bool {
	if candidate.CreatedAt.Time.Before(existing.CreatedAt.Time) {
		return true
	}
	if candidate.CreatedAt.Time.Equal(existing.CreatedAt.Time) {
		return candidate.OriginDeviceID < existing.OriginDeviceID
	}
	return false
}

func mergeCanonicalDuplicate(winner, loser model.ClipItem) model.ClipItem {
	merged := winner.Clone()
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
	if loser.UpdatedAt.Time.After(merged.UpdatedAt.Time) {
		merged.UpdatedAt = loser.UpdatedAt
	}
	return merged
}

func (h *clipHistory) togglePin(id string, now time.Time) *model.ClipItem {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) && !isExpired(h.items[i], now) {
			h.items[i].IsPinned = !h.items[i].IsPinned
			h.items[i].UpdatedAt = model.NewTimestamp(now)
			updated := h.items[i].Clone()
			sortItems(h.items)
			return &updated
		}
	}
	return nil
}

func (h *clipHistory) delete(id string) bool {
	for i := range h.items {
		if strings.EqualFold(h.items[i].ID, id) {
			h.items = append(h.items[:i], h.items[i+1:]...)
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

func (s *MemoryClipStore) TogglePin(id string) (*model.ClipItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.history.togglePin(id, time.Now().UTC()), nil
}

func (s *MemoryClipStore) Delete(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.history.delete(id)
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
	if !s.history.delete(id) {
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
