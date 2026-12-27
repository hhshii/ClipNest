package store

import (
	"bytes"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

func TestFileClipStoreDedupPinExpirySecretExclusionAndConcurrency(t *testing.T) {
	tmp := t.TempDir()
	path := filepath.Join(tmp, "clips-v1.json")
	fs := NewFileClipStore(path, 5)

	// Secret text excluded
	secret := "  CLIPNEST-KEY:supersecret\n"
	secItem := model.NewClipItem(model.KindText, &secret, nil, "win-1", "Win")
	out, err := fs.Upsert(secItem)
	if err != nil || out.Status != UpsertIgnoredDuplicate {
		t.Fatalf("expected secret ignored, got %+v err=%v", out, err)
	}

	// Expired item excluded
	expText := "expired"
	expItem := model.NewClipItem(model.KindText, &expText, nil, "win-1", "Win")
	past := model.NewTimestamp(time.Now().Add(-time.Hour))
	expItem.ExpiresAt = &past
	out, err = fs.Upsert(expItem)
	if err != nil || out.Status != UpsertIgnoredDuplicate {
		t.Fatalf("expected expired ignored, got %+v err=%v", out, err)
	}

	// Normal insert + dedup identical content
	t1 := "Hello world"
	item1 := model.NewClipItem(model.KindText, &t1, nil, "win-1", "Win")
	out, err = fs.Upsert(item1)
	if err != nil || out.Status != UpsertInserted {
		t.Fatalf("expected insert, got %+v err=%v", out, err)
	}
	dup := model.NewClipItem(model.KindText, &t1, nil, "mac-1", "Mac")
	dup.CreatedAt = model.NewTimestamp(item1.CreatedAt.Time.Add(time.Second))
	dup.UpdatedAt = dup.CreatedAt
	out, err = fs.Upsert(dup)
	if err != nil || out.Status != UpsertIgnoredDuplicate {
		t.Fatalf("expected duplicate ignored, got %+v err=%v", out, err)
	}

	// Pin sorts ahead of newer unpinned item
	time.Sleep(10 * time.Millisecond)
	t2 := "Newer item"
	item2 := model.NewClipItem(model.KindText, &t2, nil, "win-1", "Win")
	item2.CreatedAt = model.NewTimestamp(time.Now().Add(2 * time.Second))
	item2.UpdatedAt = item2.CreatedAt
	_, _ = fs.Upsert(item2)

	pinned, err := fs.TogglePin(item1.ID)
	if err != nil || pinned == nil || !pinned.IsPinned {
		t.Fatalf("TogglePin failed: %+v err=%v", pinned, err)
	}
	listed, err := fs.List(10, "", false)
	if err != nil || len(listed) != 2 || listed[0].ID != item1.ID {
		t.Fatalf("expected pinned item first, got %+v err=%v", listed, err)
	}

	// Reload from disk in fresh instance
	fs2 := NewFileClipStore(path, 5)
	reloaded, err := fs2.List(10, "hello", false)
	if err != nil || len(reloaded) != 1 || reloaded[0].ID != item1.ID {
		t.Fatalf("search reload mismatch: %+v err=%v", reloaded, err)
	}

	// Both instances must see updates before performing a read-modify-write.
	stores := []*FileClipStore{fs, fs2}
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			txt := fmt.Sprintf("concurrent-%d", idx)
			it := model.NewClipItem(model.KindText, &txt, nil, "win-1", "Win")
			if _, err := stores[idx%2].Upsert(it); err != nil {
				t.Errorf("concurrent upsert: %v", err)
			}
		}(i)
	}
	wg.Wait()

	// Pinned + at most 5 unpinned retained
	finalItems, err := fs.List(50, "", false)
	if err != nil {
		t.Fatalf("List after concurrent upserts: %v", err)
	}
	unpinned := 0
	for _, it := range finalItems {
		if !it.IsPinned {
			unpinned++
		}
	}
	if unpinned != 5 {
		t.Fatalf("expected 5 unpinned items after pruning, got %d", unpinned)
	}
}

func TestLatestActiveItemSkipsOldPinsAndReturnsACopy(t *testing.T) {
	fs := NewFileClipStore(filepath.Join(t.TempDir(), "clips.json"), 1)
	first, second := "old", "fresh"
	pin := model.NewClipItem(model.KindText, &first, nil, "d", "Desk")
	pin.CreatedAt = model.NewTimestamp(time.Now().Add(-time.Minute))
	pin.IsPinned = true
	fresh := model.NewClipItem(model.KindText, &second, nil, "d", "Desk")
	for _, item := range []model.ClipItem{pin, fresh} {
		if _, err := fs.Upsert(item); err != nil {
			t.Fatal(err)
		}
	}
	latest, err := fs.LatestActiveItem()
	if err != nil || latest == nil || latest.ID != fresh.ID {
		t.Fatalf("latest: %v, %v", latest, err)
	}
	*latest.Text = "modified"
	if _, err := fs.TogglePin(pin.ID); err != nil {
		t.Fatal(err)
	}
	list, err := fs.List(0, "", false)
	if err != nil || len(list) != 1 || *list[0].Text != second {
		t.Fatalf("history after unpin: %v, %v", list, err)
	}
}

func TestMediaFileStorePersistenceAndPathTraversalGuard(t *testing.T) {
	tmp := t.TempDir()
	ms, err := NewMediaFileStore(filepath.Join(tmp, "Media"))
	if err != nil {
		t.Fatalf("NewMediaFileStore: %v", err)
	}

	for _, bad := range []string{"", ".", "..", "../clips-v1.json", "/etc/passwd", `..\..\windows\system.ini`, "a/b.png", "bad\x00.png"} {
		if p, err := ms.ValidatedPath(bad); err == nil {
			t.Fatalf("expected path traversal %q to be rejected, got %q", bad, p)
		}
	}

	payload := []byte{0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4}
	name, err := ms.Save(payload, model.NewUUID(), "image/png")
	if err != nil {
		t.Fatalf("Save: %v", err)
	}
	if !ms.Exists(name) {
		t.Fatalf("expected saved file %s to exist", name)
	}
	got, err := ms.LoadData(name)
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("LoadData mismatch: err=%v", err)
	}

	orphan, err := ms.Save([]byte("orphan"), model.NewUUID(), "jpg")
	if err != nil {
		t.Fatalf("Save orphan: %v", err)
	}
	ms.PruneOrphans(map[string]struct{}{name: {}})
	if ms.Exists(orphan) {
		t.Fatal("expected orphan to be pruned")
	}
	if !ms.Exists(name) {
		t.Fatal("expected referenced file to be kept")
	}
}

func TestPreferencesStoreRoundTrip(t *testing.T) {
	ps := NewPreferencesStore(filepath.Join(t.TempDir(), "prefs.json"))
	def, err := ps.Load()
	if err != nil || !def.IsLANEnabled || def.IsRelayEnabled != (model.DefaultRelayURLFromEnv() != "") {
		t.Fatalf("unexpected default prefs: %+v err=%v", def, err)
	}
	def.IsLANEnabled = false
	def.RelayBaseURLString = "https://relay.example.test"
	if err := ps.Save(def); err != nil {
		t.Fatalf("Save: %v", err)
	}
	reloaded, err := ps.Load()
	if err != nil || reloaded.IsLANEnabled || reloaded.RelayBaseURLString != "https://relay.example.test" {
		t.Fatalf("reloaded prefs mismatch: %+v err=%v", reloaded, err)
	}
}

func TestStoreOriginPreservationCrossDeviceDedupAndDeviceFiltering(t *testing.T) {
	base := time.Now().UTC().Truncate(time.Second).Add(-2 * time.Minute)
	ms := NewMemoryClipStore()

	// 1. Same-UUID update preserves original non-empty OriginDeviceID and OriginDeviceName
	txt1 := "origin preserved text"
	orig := model.NewClipItem(model.KindText, &txt1, nil, "mac-origin", "MacBook Pro")
	orig.CreatedAt = model.NewTimestamp(base)
	orig.UpdatedAt = model.NewTimestamp(base)
	if out, err := ms.Upsert(orig); err != nil || out.Status != UpsertInserted {
		t.Fatalf("insert orig failed: %+v err=%v", out, err)
	}

	mutated := orig.Clone()
	mutated.OriginDeviceID = "win-clobber"
	mutated.OriginDeviceName = "Windows Clobber"
	mutated.IsPinned = true
	mutated.UpdatedAt = model.NewTimestamp(base.Add(5 * time.Second))
	out, err := ms.Upsert(mutated)
	if err != nil || out.Status != UpsertUpdated {
		t.Fatalf("expected same-UUID update, got %+v err=%v", out, err)
	}
	if out.Item.OriginDeviceID != "mac-origin" || out.Item.OriginDeviceName != "MacBook Pro" || !out.Item.IsPinned {
		t.Fatalf("expected origin preserved & pin updated, got %+v", out.Item)
	}

	// 2. Cross-device dedup within 30s even with another clip in between
	interTxt := "intervening clip"
	inter := model.NewClipItem(model.KindText, &interTxt, nil, "win-1", "Windows PC")
	inter.CreatedAt = model.NewTimestamp(base.Add(10 * time.Second))
	inter.UpdatedAt = inter.CreatedAt
	if _, err := ms.Upsert(inter); err != nil {
		t.Fatalf("insert inter: %v", err)
	}

	echoTxt := txt1
	echo := model.NewClipItem(model.KindText, &echoTxt, nil, "win-1", "Windows PC")
	echo.CreatedAt = model.NewTimestamp(base.Add(20 * time.Second)) // 20s after orig (< 30s)
	echo.UpdatedAt = echo.CreatedAt
	out, err = ms.Upsert(echo)
	if err != nil || out.Status != UpsertIgnoredDuplicate || out.Item.OriginDeviceID != "mac-origin" {
		t.Fatalf("expected cross-device echo within 30s ignored with original creator, got %+v err=%v", out, err)
	}

	// 3. Canonical winner: strictly earlier CreatedAt replaces later Universal Clipboard copy
	raceTxt := "universal clipboard race"
	laterCopy := model.NewClipItem(model.KindText, &raceTxt, nil, "win-1", "Windows PC")
	laterCopy.CreatedAt = model.NewTimestamp(base.Add(40 * time.Second))
	laterCopy.UpdatedAt = laterCopy.CreatedAt
	if _, err := ms.Upsert(laterCopy); err != nil {
		t.Fatalf("insert laterCopy: %v", err)
	}
	earlierOrig := model.NewClipItem(model.KindText, &raceTxt, nil, "iphone-1", "iPhone 16 Pro")
	earlierOrig.CreatedAt = model.NewTimestamp(base.Add(35 * time.Second)) // 5s earlier
	earlierOrig.UpdatedAt = earlierOrig.CreatedAt
	out, err = ms.Upsert(earlierOrig)
	if err != nil || out.Status != UpsertUpdated {
		t.Fatalf("expected earlier canonical item to win, got %+v err=%v", out, err)
	}
	if out.Item.OriginDeviceID != "iphone-1" || out.Item.OriginDeviceName != "iPhone 16 Pro" {
		t.Fatalf("expected iphone-1 to be canonical origin, got %+v", out.Item)
	}

	// 4. Tie-break on equal CreatedAt when non-latest: smaller OriginDeviceID wins
	tieTxt := "tie break text"
	tieB := model.NewClipItem(model.KindText, &tieTxt, nil, "dev-z", "Device Z")
	tieB.CreatedAt = model.NewTimestamp(base.Add(60 * time.Second))
	tieB.UpdatedAt = tieB.CreatedAt
	_, _ = ms.Upsert(tieB)

	spacerTxt := "spacer newest"
	spacer := model.NewClipItem(model.KindText, &spacerTxt, nil, "iphone-1", "iPhone 16 Pro")
	spacer.CreatedAt = model.NewTimestamp(base.Add(65 * time.Second))
	spacer.UpdatedAt = spacer.CreatedAt
	_, _ = ms.Upsert(spacer)

	tieA := model.NewClipItem(model.KindText, &tieTxt, nil, "dev-a", "Device A")
	tieA.CreatedAt = model.NewTimestamp(base.Add(60 * time.Second))
	tieA.UpdatedAt = tieA.CreatedAt
	out, err = ms.Upsert(tieA)
	if err != nil || out.Status != UpsertUpdated || out.Item.OriginDeviceID != "dev-a" {
		t.Fatalf("expected smaller OriginDeviceID dev-a to win equal-timestamp tie-break, got %+v err=%v", out, err)
	}

	// 5. ListFiltered & ListDevices
	iphoneItems, err := ms.ListFiltered(10, "", false, "iphone-1")
	if err != nil || len(iphoneItems) != 2 {
		t.Fatalf("expected 2 iphone-1 items, got %d err=%v", len(iphoneItems), err)
	}
	for _, it := range iphoneItems {
		if it.OriginDeviceID != "iphone-1" {
			t.Fatalf("unexpected device in filtered list: %+v", it)
		}
	}

	devices, err := ms.ListDevices()
	if err != nil {
		t.Fatalf("ListDevices: %v", err)
	}
	if len(devices) != 4 {
		t.Fatalf("expected 4 distinct devices, got %+v", devices)
	}
	if devices[0].DeviceID != "iphone-1" || devices[0].ItemCount != 2 {
		t.Fatalf("expected iphone-1 first (most recent) with count=2, got %+v", devices[0])
	}
}
