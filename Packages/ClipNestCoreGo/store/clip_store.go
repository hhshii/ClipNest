package store

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	DefaultMaxUnpinnedItems = 200
	CrossDeviceDedupWindow  = 30 * time.Second
	TombstoneRetention      = 7 * 24 * time.Hour
)

type UpsertStatus int

const (
	UpsertInserted UpsertStatus = iota
	UpsertUpdated
	UpsertIgnoredDuplicate
)

type (
	DeviceSummary struct {
		DeviceID   string    `json:"deviceID"`
		DeviceName string    `json:"deviceName"`
		ItemCount  int       `json:"itemCount"`
		LastSeenAt time.Time `json:"lastSeenAt"`
	}
	UpsertOutcome struct {
		Status UpsertStatus
		Item   model.ClipItem
	}
	ClipStore interface {
		Upsert(item model.ClipItem) (UpsertOutcome, error)
		UpdateLocalMedia(id, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error)
		AttachLocalMedia(expected model.ClipItem, localMediaFileName string, mediaByteSize int) (*model.ClipItem, error)
		List(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error)
		ListFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error)
		ListDevices() ([]DeviceSummary, error)
		Item(id string, includeDeleted bool) (*model.ClipItem, error)
		TogglePin(id string) (*model.ClipItem, error)
		Delete(id string) error
		PruneExpired(now time.Time, maxUnpinnedItems int) error
	}
	baseStore struct {
		mu               *sync.Mutex
		path             string
		maxUnpinnedItems int
		items            []model.ClipItem
		clock            model.HybridLogicalClock
		lastFile         os.FileInfo
		loaded           bool
	}
	MemoryClipStore  struct{ baseStore }
	FileClipStore    struct{ baseStore }
	PreferencesStore struct {
		mu   sync.Mutex
		path string
	}
)

var historyFileLocks sync.Map

func NewMemoryClipStore(initial ...model.ClipItem) *MemoryClipStore {
	s := &MemoryClipStore{baseStore{mu: &sync.Mutex{}, loaded: true}}
	s.resetItems(initial)
	return s
}

func NewFileClipStore(path string, maxUnpinnedItems int) *FileClipStore {
	if abs, err := filepath.Abs(path); err == nil {
		path = abs
	}
	lock, _ := historyFileLocks.LoadOrStore(path, &sync.Mutex{})
	return &FileClipStore{baseStore{mu: lock.(*sync.Mutex), path: path, maxUnpinnedItems: model.If(maxUnpinnedItems <= 0, DefaultMaxUnpinnedItems, maxUnpinnedItems)}}
}

func runStore[T any](s *baseStore, fn func(time.Time) (T, bool)) (T, error) {
	var zero T
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.path != "" {
		if err := s.reloadLocked(); err != nil {
			return zero, err
		}
	}
	res, changed := fn(time.Now().UTC())
	if !changed || s.path == "" {
		return res, nil
	}
	payload, err := json.Marshal(s.items)
	if err == nil {
		err = model.WriteFileAtomic(s.path, payload, 0o600)
	}
	if err != nil {
		s.loaded, s.lastFile = false, nil
		return zero, err
	}
	if s.lastFile, err = os.Stat(s.path); err != nil {
		s.loaded = false
	}
	return res, nil
}

func (s *baseStore) reloadLocked() error {
	info, err := os.Stat(s.path)
	if errors.Is(err, os.ErrNotExist) {
		if !s.loaded || s.lastFile != nil {
			s.resetItems(nil)
			s.lastFile = nil
		}
		return nil
	}
	if err != nil || (s.loaded && model.SameFileStat(s.lastFile, info)) {
		return err
	}
	data, err := os.ReadFile(s.path)
	if err != nil {
		return err
	}
	var items []model.ClipItem
	if len(bytes.TrimSpace(data)) > 0 {
		if err := json.Unmarshal(data, &items); err != nil {
			return err
		}
	}
	s.resetItems(items)
	s.lastFile = info
	return nil
}

func (s *baseStore) resetItems(initial []model.ClipItem) {
	byID, unique := make(map[string]int, len(initial)), make([]model.ClipItem, 0, len(initial))
	for _, raw := range initial {
		item := raw.Clone()
		if !item.IsDeleted() && item.Text != nil && model.IsExcludedSecretText(*item.Text) {
			continue
		}
		if key := strings.ToLower(item.ID); byID[key] > 0 {
			if idx := byID[key] - 1; isNewerItem(item, unique[idx]) {
				unique[idx] = preserveOrigin(unique[idx], item)
			}
		} else {
			unique = append(unique, item)
			byID[key] = len(unique)
		}
	}
	sortItems(unique)
	s.items, s.clock, s.loaded = unique, model.NewHybridLogicalClock("go-store"), true
}

func (s *baseStore) indexByID(id string) int {
	return slices.IndexFunc(s.items, func(it model.ClipItem) bool { return strings.EqualFold(it.ID, id) })
}

func (s *baseStore) nextHLC(prev *string, now time.Time) string {
	if h := model.Deref(prev); h != "" {
		s.clock.Receive(h, now)
	}
	return s.clock.Tick(now)
}

func (s *baseStore) putAt(idx int, item model.ClipItem) {
	if idx >= 0 {
		s.items[idx] = item
	} else {
		s.items = append(s.items, item)
	}
	sortItems(s.items)
}

func (s *baseStore) Upsert(item model.ClipItem) (UpsertOutcome, error) {
	if !item.IsDeleted() && !item.CanUseContent(time.Now().UTC()) {
		return UpsertOutcome{UpsertIgnoredDuplicate, item.Clone()}, nil
	}
	return runStore(s, func(now time.Time) (UpsertOutcome, bool) {
		out := s.upsertLocked(item, now)
		if out.Status == UpsertIgnoredDuplicate {
			return out, false
		}
		if s.maxUnpinnedItems > 0 {
			s.pruneLocked(now, s.maxUnpinnedItems)
		}
		return out, true
	})
}

func (s *baseStore) upsertLocked(item model.ClipItem, now time.Time) UpsertOutcome {
	cloned := item.Clone()
	if h := model.Deref(cloned.HLCTimestamp); h != "" {
		s.clock.Receive(h, now)
	}
	existingIdx := s.indexByID(cloned.ID)
	if existingIdx >= 0 && (s.items[existingIdx].IsDeleted() || !isExpired(s.items[existingIdx], now)) {
		existing := s.items[existingIdx]
		if !isNewerItem(cloned, existing) {
			return UpsertOutcome{UpsertIgnoredDuplicate, existing.Clone()}
		}
		merged := preserveOrigin(existing, cloned)
		s.putAt(existingIdx, merged)
		if merged.IsDeleted() {
			s.purgeEchoesLocked(merged)
		}
		return UpsertOutcome{UpsertUpdated, merged.Clone()}
	}
	if cloned.IsDeleted() {
		s.putAt(existingIdx, cloned)
		s.purgeEchoesLocked(cloned)
		return UpsertOutcome{UpsertInserted, cloned.Clone()}
	}
	recentIdx, latestIdx := -1, -1
	for i, cur := range s.items {
		if isSuppressedByTombstone(cloned, cur) {
			return UpsertOutcome{UpsertIgnoredDuplicate, cur.Clone()}
		}
		if cur.IsDeleted() || isExpired(cur, now) {
			continue
		}
		if strings.EqualFold(cur.ContentHash, cloned.ContentHash) &&
			math.Abs(cur.CreatedAt.Time.Sub(cloned.CreatedAt.Time).Seconds()) < CrossDeviceDedupWindow.Seconds() &&
			(recentIdx < 0 || isEarlierCanonical(cur, s.items[recentIdx])) {
			recentIdx = i
		}
		if latestIdx < 0 || cur.CreatedAt.Time.After(s.items[latestIdx].CreatedAt.Time) ||
			(cur.CreatedAt.Time.Equal(s.items[latestIdx].CreatedAt.Time) && isEarlierCanonical(cur, s.items[latestIdx])) {
			latestIdx = i
		}
	}
	if recentIdx >= 0 {
		if merged, changed := resolveCanonicalDuplicate(cloned, s.items[recentIdx]); changed {
			s.putAt(recentIdx, merged)
			return UpsertOutcome{UpsertUpdated, merged.Clone()}
		}
		return UpsertOutcome{UpsertIgnoredDuplicate, s.items[recentIdx].Clone()}
	}
	if latestIdx >= 0 {
		if l := s.items[latestIdx]; strings.TrimSpace(l.OriginDeviceID) != "" && l.OriginDeviceID == cloned.OriginDeviceID &&
			!cloned.CreatedAt.Time.Before(l.CreatedAt.Time) && strings.EqualFold(l.ContentHash, cloned.ContentHash) {
			return UpsertOutcome{UpsertIgnoredDuplicate, l.Clone()}
		}
	}
	s.putAt(existingIdx, cloned)
	return UpsertOutcome{UpsertInserted, cloned.Clone()}
}

func (s *baseStore) UpdateLocalMedia(id, name string, size int) (*model.ClipItem, error) {
	return s.setMedia(id, nil, name, size)
}
func (s *baseStore) AttachLocalMedia(exp model.ClipItem, name string, size int) (*model.ClipItem, error) {
	return s.setMedia(exp.ID, &exp, name, size)
}

func (s *baseStore) setMedia(id string, expected *model.ClipItem, name string, size int) (*model.ClipItem, error) {
	return runStore(s, func(now time.Time) (*model.ClipItem, bool) {
		i := s.indexByID(id)
		if i < 0 {
			return nil, false
		}
		cur := &s.items[i]
		if cur.IsDeleted() || isExpired(*cur, now) || (expected != nil &&
			(cur.Kind != expected.Kind || !strings.EqualFold(cur.ContentHash, expected.ContentHash) ||
				cur.LocalMediaFileName != nil || !cur.CanUseContent(now))) {
			return nil, false
		}
		cur.LocalMediaFileName, cur.MediaByteSize, cur.UpdatedAt = &name, &size, model.NewTimestamp(now)
		out := cur.Clone()
		return &out, true
	})
}

func (s *baseStore) List(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error) {
	return s.ListFiltered(limit, query, pinnedOnly, "")
}

func (s *baseStore) ListFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error) {
	return runStore(s, func(now time.Time) ([]model.ClipItem, bool) {
		needle, devFilter := strings.ToLower(strings.TrimSpace(query)), strings.TrimSpace(originDeviceID)
		out := make([]model.ClipItem, 0, len(s.items))
		for _, it := range s.items {
			if pinnedOnly && !it.IsPinned {
				break
			}
			if it.IsDeleted() || !it.CanUseContent(now) ||
				(devFilter != "" && !strings.EqualFold(strings.TrimSpace(it.OriginDeviceID), devFilter)) ||
				(needle != "" && !matchesQuery(it, needle)) {
				continue
			}
			out = append(out, it.Clone())
			if limit > 0 && len(out) >= limit {
				break
			}
		}
		return out, false
	})
}

func (s *baseStore) LatestActiveItem() (*model.ClipItem, error) {
	return runStore(s, func(now time.Time) (*model.ClipItem, bool) {
		var best *model.ClipItem
		for i := range s.items {
			it := &s.items[i]
			if it.IsDeleted() || !it.CanUseContent(now) {
				continue
			}
			if best == nil || it.CreatedAt.After(best.CreatedAt.Time) {
				best = it
			}
			if !it.IsPinned {
				break
			}
		}
		if best == nil {
			return nil, false
		}
		cp := best.Clone()
		return &cp, false
	})
}

func (s *baseStore) ListDevices() ([]DeviceSummary, error) {
	return runStore(s, func(now time.Time) ([]DeviceSummary, bool) {
		byID := map[string]*DeviceSummary{}
		for _, it := range s.items {
			devID := strings.TrimSpace(it.OriginDeviceID)
			if it.IsDeleted() || !it.CanUseContent(now) || devID == "" {
				continue
			}
			key, seenAt, name := strings.ToLower(devID), it.CreatedAt.Time.UTC(), strings.TrimSpace(it.OriginDeviceName)
			if cur, ok := byID[key]; ok {
				cur.ItemCount++
				if seenAt.After(cur.LastSeenAt) {
					cur.LastSeenAt, cur.DeviceName = seenAt, cmp.Or(name, cur.DeviceName)
				} else if cur.DeviceName == "" {
					cur.DeviceName = name
				}
			} else {
				byID[key] = &DeviceSummary{devID, cmp.Or(name, devID), 1, seenAt}
			}
		}
		out := make([]DeviceSummary, 0, len(byID))
		for _, d := range byID {
			out = append(out, *d)
		}
		slices.SortFunc(out, func(a, b DeviceSummary) int {
			return cmp.Or(b.LastSeenAt.Compare(a.LastSeenAt), cmp.Compare(a.DeviceID, b.DeviceID))
		})
		return out, false
	})
}

func (s *baseStore) Item(id string, includeDeleted bool) (*model.ClipItem, error) {
	return runStore(s, func(now time.Time) (*model.ClipItem, bool) {
		i := s.indexByID(id)
		if i < 0 || (!includeDeleted && (s.items[i].IsDeleted() || isExpired(s.items[i], now))) {
			return nil, false
		}
		out := s.items[i].Clone()
		return &out, false
	})
}

func (s *baseStore) TogglePin(id string) (*model.ClipItem, error) {
	return runStore(s, func(now time.Time) (*model.ClipItem, bool) {
		i := s.indexByID(id)
		if i < 0 || s.items[i].IsDeleted() || isExpired(s.items[i], now) {
			return nil, false
		}
		it := &s.items[i]
		hlc := s.nextHLC(it.HLCTimestamp, now)
		it.IsPinned, it.UpdatedAt, it.HLCTimestamp = !it.IsPinned, model.Timestamp{Time: model.MonotonicUpdatedAt(it.UpdatedAt.Time, now)}, &hlc
		updated := it.Clone()
		sortItems(s.items)
		if s.maxUnpinnedItems > 0 && !updated.IsPinned {
			s.pruneLocked(now, s.maxUnpinnedItems)
		}
		return &updated, true
	})
}

func (s *baseStore) Delete(id string) error {
	_, err := runStore(s, func(now time.Time) (struct{}, bool) {
		i := s.indexByID(id)
		if i < 0 || s.items[i].IsDeleted() {
			return struct{}{}, false
		}
		tomb := MakeTombstone(s.items[i], now, s.nextHLC(s.items[i].HLCTimestamp, now))
		s.putAt(i, tomb)
		s.purgeEchoesLocked(tomb)
		return struct{}{}, true
	})
	return err
}

func (s *baseStore) PruneExpired(now time.Time, maxUnpinned int) error {
	_, err := runStore(s, func(time.Time) (struct{}, bool) { return struct{}{}, s.pruneLocked(now, maxUnpinned) })
	return err
}

func (s *baseStore) purgeEchoesLocked(tomb model.ClipItem) {
	if tomb.IsDeleted() && strings.TrimSpace(tomb.ContentHash) != "" {
		s.items = slices.DeleteFunc(s.items, func(c model.ClipItem) bool {
			return !strings.EqualFold(c.ID, tomb.ID) && isSuppressedByTombstone(c, tomb)
		})
	}
}

func (s *baseStore) pruneLocked(now time.Time, maxUnpinned int) bool {
	maxUnpinned = max(maxUnpinned, 0)
	kept, unpinned, changed := make([]model.ClipItem, 0, len(s.items)), 0, false
	for _, it := range s.items {
		if (it.IsDeleted() && now.Sub(it.DeletedAt.Time) >= TombstoneRetention) || (!it.IsDeleted() && isExpired(it, now)) {
			changed = true
			continue
		}
		if !it.IsDeleted() && !it.IsPinned {
			if unpinned++; unpinned > maxUnpinned {
				changed = true
				continue
			}
		}
		kept = append(kept, it)
	}
	if changed {
		s.items = kept
	}
	return changed
}

func MakeTombstone(base model.ClipItem, now time.Time, hlc string) model.ClipItem {
	delTS, t := model.Timestamp{Time: now.UTC()}, base.Clone()
	t.Text, t.PayloadData, t.ThumbnailData, t.LocalMediaFileName, t.RemoteBlobID, t.ExpiresAt = nil, nil, nil, nil, nil, nil
	t.IsPinned, t.Tags, t.DeletedAt = false, []string{}, &delTS
	t.UpdatedAt, t.HLCTimestamp = model.Timestamp{Time: model.MonotonicUpdatedAt(base.UpdatedAt.Time, now)}, &hlc
	return t
}

func isSuppressedByTombstone(active, tomb model.ClipItem) bool {
	return !active.IsDeleted() && tomb.DeletedAt != nil && strings.TrimSpace(tomb.ContentHash) != "" &&
		strings.EqualFold(active.ContentHash, tomb.ContentHash) &&
		math.Abs(active.CreatedAt.Time.Sub(tomb.CreatedAt.Time).Seconds()) < CrossDeviceDedupWindow.Seconds() &&
		!active.CreatedAt.Time.After(tomb.DeletedAt.Time)
}

func isNewerItem(cand, exist model.ClipItem) bool {
	ch, eh := model.Deref(cand.HLCTimestamp), model.Deref(exist.HLCTimestamp)
	if ch != "" && eh != "" {
		if c := model.CompareHLCTimestamps(ch, eh); c != 0 {
			return c > 0
		}
	} else {
		if c := cand.UpdatedAt.Time.Compare(exist.UpdatedAt.Time); c != 0 {
			return c > 0
		}
		if cand.IsDeleted() != exist.IsDeleted() {
			return cand.IsDeleted()
		}
		if (ch != "") != (eh != "") {
			return ch != ""
		}
	}
	return model.If(cand.IsDeleted() != exist.IsDeleted(), cand.IsDeleted(), cand.IsPinned && !exist.IsPinned)
}

func fillMissingMedia(dst *model.ClipItem, src model.ClipItem) {
	if dst.LocalMediaFileName == nil {
		dst.LocalMediaFileName = model.ClonePtr(src.LocalMediaFileName)
	}
	if dst.MediaByteSize == nil {
		dst.MediaByteSize = model.ClonePtr(src.MediaByteSize)
	}
	if dst.RemoteBlobID == nil {
		dst.RemoteBlobID = model.ClonePtr(src.RemoteBlobID)
	}
	if len(dst.ThumbnailData) == 0 && len(src.ThumbnailData) > 0 {
		dst.ThumbnailData = bytes.Clone(src.ThumbnailData)
	}
}

func preserveOrigin(existing, incoming model.ClipItem) model.ClipItem {
	if existing.IsDeleted() {
		return incoming
	}
	merged := incoming.Clone()
	merged.OriginDeviceID = model.If(strings.TrimSpace(existing.OriginDeviceID) != "", existing.OriginDeviceID, merged.OriginDeviceID)
	merged.OriginDeviceName = model.If(strings.TrimSpace(existing.OriginDeviceName) != "", existing.OriginDeviceName, merged.OriginDeviceName)
	if !merged.IsDeleted() && strings.EqualFold(existing.ContentHash, merged.ContentHash) {
		fillMissingMedia(&merged, existing)
		if merged.Kind == model.KindImage && strings.TrimSpace(model.Deref(merged.Text)) == "" && strings.TrimSpace(model.Deref(existing.Text)) != "" {
			merged.Text = model.ClonePtr(existing.Text)
		}
	}
	return merged
}

func isEarlierCanonical(cand, exist model.ClipItem) bool {
	if c := cand.CreatedAt.Time.Compare(exist.CreatedAt.Time); c != 0 {
		return c < 0
	}
	if co, eo := strings.TrimSpace(cand.OriginDeviceID), strings.TrimSpace(exist.OriginDeviceID); co != eo {
		return co != "" && (eo == "" || co < eo)
	}
	return strings.ToLower(cand.ID) < strings.ToLower(exist.ID)
}

func resolveCanonicalDuplicate(incoming, existing model.ClipItem) (model.ClipItem, bool) {
	incomingWins := isEarlierCanonical(incoming, existing)
	winner, loser := model.If(incomingWins, incoming, existing), model.If(incomingWins, existing, incoming)
	merged := winner.Clone()
	merged.OriginDeviceID = model.If(strings.TrimSpace(merged.OriginDeviceID) == "" && strings.TrimSpace(loser.OriginDeviceID) != "", loser.OriginDeviceID, merged.OriginDeviceID)
	merged.OriginDeviceName = model.If(strings.TrimSpace(merged.OriginDeviceName) == "" && strings.TrimSpace(loser.OriginDeviceName) != "", loser.OriginDeviceName, merged.OriginDeviceName)
	merged.IsPinned = winner.IsPinned || loser.IsPinned
	fillMissingMedia(&merged, loser)
	if len(merged.Tags) == 0 && len(loser.Tags) > 0 {
		merged.Tags = slices.Clone(loser.Tags)
	}
	if incomingWins || !equalMergedMetadata(merged, existing) {
		return merged, true
	}
	return existing, false
}

func equalMergedMetadata(a, b model.ClipItem) bool {
	return strings.EqualFold(a.ID, b.ID) &&
		a.OriginDeviceID == b.OriginDeviceID && a.OriginDeviceName == b.OriginDeviceName &&
		a.IsPinned == b.IsPinned && a.CreatedAt.Time.Equal(b.CreatedAt.Time) &&
		equalPtr(a.LocalMediaFileName, b.LocalMediaFileName) && equalPtr(a.RemoteBlobID, b.RemoteBlobID) &&
		equalPtr(a.MediaByteSize, b.MediaByteSize) && bytes.Equal(a.ThumbnailData, b.ThumbnailData) && slices.Equal(a.Tags, b.Tags)
}

func equalPtr[T comparable](a, b *T) bool { return a == b || (a != nil && b != nil && *a == *b) }

func sortItems(items []model.ClipItem) {
	slices.SortStableFunc(items, func(a, b model.ClipItem) int {
		return cmp.Or(model.If(a.IsPinned == b.IsPinned, 0, model.If(a.IsPinned, -1, 1)), b.CreatedAt.Time.Compare(a.CreatedAt.Time))
	})
}

func isExpired(it model.ClipItem, now time.Time) bool {
	return it.ExpiresAt != nil && !it.ExpiresAt.Time.After(now)
}

func matchesQuery(it model.ClipItem, needle string) bool {
	return strings.Contains(strings.ToLower(model.Deref(it.MediaFileName)), needle) ||
		strings.Contains(strings.ToLower(model.Deref(it.Text)), needle) ||
		strings.Contains(strings.ToLower(it.OriginDeviceName), needle) ||
		slices.ContainsFunc(it.Tags, func(t string) bool { return strings.Contains(strings.ToLower(t), needle) })
}

func NewPreferencesStore(path string) *PreferencesStore { return &PreferencesStore{path: path} }

func (p *PreferencesStore) Load() (model.SyncPreferences, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	prefs := model.DefaultSyncPreferences()
	data, err := os.ReadFile(p.path)
	if err != nil {
		return prefs, model.If(errors.Is(err, os.ErrNotExist), nil, err)
	}
	if err := json.Unmarshal(data, &prefs); err != nil {
		return model.DefaultSyncPreferences(), err
	}
	return prefs.Normalized(), nil
}

func (p *PreferencesStore) Save(prefs model.SyncPreferences) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	data, err := json.MarshalIndent(prefs.Normalized(), "", "  ")
	if err != nil {
		return err
	}
	return model.WriteFileAtomic(p.path, append(data, '\n'), 0o600)
}
