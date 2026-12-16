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

	// Concurrent upserts remain race-free
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			txt := fmt.Sprintf("concurrent-%d", idx)
			it := model.NewClipItem(model.KindText, &txt, nil, "win-1", "Win")
			_, _ = fs.Upsert(it)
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
	if unpinned > 5 {
		t.Fatalf("expected <=5 unpinned items after pruning, got %d", unpinned)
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
