package coordinator

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/store"
)

func TestCoordinatorRemoteTombstoneDeletesOwnItemAndPreventsResurrection(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	pA, _ := crypto.NewInMemoryKeyProvider(key)
	pB, _ := crypto.NewInMemoryKeyProvider(key)
	cA := crypto.New(pA)
	cB := crypto.New(pB)

	lanA := newMockTransport(model.ChannelLAN, true)
	lanB := newMockTransport(model.ChannelLAN, true)
	mediaA, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "mediaA"))
	mediaB, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "mediaB"))
	storeA := store.NewMemoryClipStore()
	storeB := store.NewMemoryClipStore()

	prefs := model.DefaultSyncPreferences()
	prefs.IsLANEnabled = true
	prefs.IsRelayEnabled = false

	coordA, err := New(Config{
		DeviceID:     "win-a",
		DeviceName:   "Windows A",
		Store:        storeA,
		MediaStore:   mediaA,
		Preferences:  &prefs,
		Crypto:       cA,
		LANTransport: lanA,
	})
	if err != nil {
		t.Fatalf("New A: %v", err)
	}
	coordB, err := New(Config{
		DeviceID:     "mac-b",
		DeviceName:   "Mac B",
		Store:        storeB,
		MediaStore:   mediaB,
		Preferences:  &prefs,
		Crypto:       cB,
		LANTransport: lanB,
	})
	if err != nil {
		t.Fatalf("New B: %v", err)
	}

	ctx := context.Background()
	imgBytes := []byte{0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4, 5, 6}
	rep, err := coordA.CaptureLocalImage(ctx, imgBytes, nil, "pic.png", "image/png", nil)
	if err != nil {
		t.Fatalf("CaptureLocalImage: %v", err)
	}
	origEnv := lanA.Sent()[0]

	// B receives A's image and deletes it via DeleteAndSync.
	if got := coordB.HandleIncoming(ctx, origEnv, model.ChannelLAN, true); got == nil {
		t.Fatal("expected B to receive A's image")
	}
	if err := coordB.DeleteAndSync(ctx, rep.Item.ID); err != nil {
		t.Fatalf("DeleteAndSync: %v", err)
	}
	if len(lanB.Sent()) != 1 {
		t.Fatalf("expected 1 tombstone envelope from B, got %d", len(lanB.Sent()))
	}

	// A receives tombstone for its own originally-created item -> must NOT be dropped by originDeviceID==self!
	tombEnv := lanB.Sent()[0]
	deletedOnA := coordA.HandleIncoming(ctx, tombEnv, model.ChannelLAN, true)
	if deletedOnA == nil || !deletedOnA.IsDeleted() {
		t.Fatalf("expected A to apply remote tombstone for own item, got %+v", deletedOnA)
	}
	activeA, _ := storeA.List(10, "", false)
	if len(activeA) != 0 {
		t.Fatalf("expected 0 active items on A after tombstone, got %d", len(activeA))
	}
	if rep.Item.LocalMediaFileName != nil && mediaA.Exists(*rep.Item.LocalMediaFileName) {
		t.Fatal("expected A local media file deleted on tombstone")
	}

	// Replaying stale original envelope on B must NOT resurrect the deleted item.
	if replay := coordB.HandleIncoming(ctx, origEnv, model.ChannelRelay, true); replay != nil {
		t.Fatalf("expected stale replay rejected by tombstone, got %+v", replay)
	}
	activeB, _ := storeB.List(10, "", false)
	if len(activeB) != 0 {
		t.Fatalf("expected 0 active items on B after replay, got %d", len(activeB))
	}
}

func TestCoordinatorFastPeerClockDoesNotReverseOutOfOrderUpdates(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	p, _ := crypto.NewInMemoryKeyProvider(key)
	c := crypto.New(p)

	st := store.NewMemoryClipStore()
	coord, err := New(Config{
		DeviceID:   "win-local",
		DeviceName: "Win",
		Store:      st,
		Crypto:     c,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	ctx := context.Background()
	id := model.NewUUID()
	txt := "fast clock item"
	hash := model.ComputeHash(model.KindText, &txt, nil)
	futureBase := time.Now().UTC().Truncate(time.Second).Add(10 * time.Minute)

	// v2 (newer, pinned=true) arrives FIRST; v1 (older, pinned=false) arrives SECOND.
	v2 := model.ClipItem{
		ID:               id,
		Kind:             model.KindText,
		Text:             &txt,
		ContentHash:      hash,
		OriginDeviceID:   "fast-peer",
		OriginDeviceName: "Fast Peer",
		IsPinned:         true,
		Tags:             []string{},
		CreatedAt:        model.NewTimestamp(futureBase),
		UpdatedAt:        model.NewTimestamp(futureBase.Add(5 * time.Second)),
	}
	v1 := v2.Clone()
	v1.IsPinned = false
	v1.UpdatedAt = model.NewTimestamp(futureBase)

	env2, _ := c.Seal(v2, "fast-peer")
	env1, _ := c.Seal(v1, "fast-peer")

	coord.HandleIncoming(ctx, env2, model.ChannelRelay, true)
	time.Sleep(1100 * time.Millisecond)
	coord.HandleIncoming(ctx, env1, model.ChannelRelay, true)

	items, _ := st.List(10, "", false)
	if len(items) != 1 || !items[0].IsPinned {
		t.Fatalf("older v1 must not overwrite newer v2 from fast peer clock: %+v", items)
	}
}

func TestCoordinatorTogglePinAndSyncConvergesBackToOriginAndPreservesLocalMedia(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	pA, _ := crypto.NewInMemoryKeyProvider(key)
	pB, _ := crypto.NewInMemoryKeyProvider(key)
	cA := crypto.New(pA)
	cB := crypto.New(pB)

	lanA := newMockTransport(model.ChannelLAN, true)
	lanB := newMockTransport(model.ChannelLAN, true)
	mediaA, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "mediaPinA"))
	mediaB, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "mediaPinB"))
	storeA := store.NewMemoryClipStore()
	storeB := store.NewMemoryClipStore()

	prefs := model.DefaultSyncPreferences()
	prefs.IsLANEnabled = true
	prefs.IsRelayEnabled = false

	var lastSource ReceiveSource
	coordA, _ := New(Config{
		DeviceID:     "win-a",
		DeviceName:   "Windows A",
		Store:        storeA,
		MediaStore:   mediaA,
		Preferences:  &prefs,
		Crypto:       cA,
		LANTransport: lanA,
		OnRemoteItemReceivedWithSource: func(_ model.ClipItem, _ model.SyncChannelKind, src ReceiveSource) {
			lastSource = src
		},
	})
	coordB, _ := New(Config{
		DeviceID:     "mac-b",
		DeviceName:   "Mac B",
		Store:        storeB,
		MediaStore:   mediaB,
		Preferences:  &prefs,
		Crypto:       cB,
		LANTransport: lanB,
	})

	ctx := context.Background()
	imgBytes := []byte{0x89, 0x50, 0x4E, 0x47, 9, 8, 7, 6, 5, 4}
	capRep, err := coordA.CaptureLocalImage(ctx, imgBytes, nil, "pic.png", "image/png", nil)
	if err != nil || capRep.Item.LocalMediaFileName == nil {
		t.Fatalf("CaptureLocalImage failed: %+v err=%v", capRep, err)
	}
	localMediaA := *capRep.Item.LocalMediaFileName
	coordB.HandleIncoming(ctx, lanA.Sent()[0], model.ChannelLAN, true)

	// B pins A's item
	pinnedB, err := coordB.TogglePinAndSync(ctx, capRep.Item.ID)
	if err != nil || pinnedB == nil || !pinnedB.IsPinned {
		t.Fatalf("TogglePinAndSync pin failed: %+v err=%v", pinnedB, err)
	}
	pinEnv := lanB.Sent()[len(lanB.Sent())-1]
	if !pinEnv.IsBackfill {
		t.Fatal("expected pin update envelope tagged isBackfill=true")
	}

	gotPinA := coordA.HandleIncoming(ctx, pinEnv, model.ChannelLAN, true)
	if gotPinA == nil || !gotPinA.IsPinned || gotPinA.OriginDeviceID != "win-a" ||
		gotPinA.LocalMediaFileName == nil || *gotPinA.LocalMediaFileName != localMediaA {
		t.Fatalf("A failed to converge pin while preserving local media: %+v", gotPinA)
	}
	if lastSource != ReceiveSourceBackfill {
		t.Fatalf("expected backfill source for pin update, got %s", lastSource)
	}

	// B unpins in the same second -> HLC strictly advances -> A converges unpinned
	unpinnedB, err := coordB.TogglePinAndSync(ctx, capRep.Item.ID)
	if err != nil || unpinnedB == nil || unpinnedB.IsPinned {
		t.Fatalf("TogglePinAndSync unpin failed: %+v err=%v", unpinnedB, err)
	}
	unpinEnv := lanB.Sent()[len(lanB.Sent())-1]
	gotUnpinA := coordA.HandleIncoming(ctx, unpinEnv, model.ChannelLAN, true)
	if gotUnpinA == nil || gotUnpinA.IsPinned ||
		gotUnpinA.LocalMediaFileName == nil || *gotUnpinA.LocalMediaFileName != localMediaA {
		t.Fatalf("A failed to converge unpin while preserving local media: %+v", gotUnpinA)
	}
}
