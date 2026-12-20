package store

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

type syncConsistencyVectors struct {
	Version int `json:"version"`
	HashVectors []struct {
		Name                string  `json:"name"`
		Kind                string  `json:"kind"`
		Text                *string `json:"text"`
		PayloadBase64       *string `json:"payloadBase64"`
		ExpectedContentHash string  `json:"expectedContentHash"`
	} `json:"hashVectors"`
	MediaHashMatchVectors []struct {
		Name          string  `json:"name"`
		Kind          string  `json:"kind"`
		Text          *string `json:"text"`
		ContentHash   string  `json:"contentHash"`
		PayloadBase64 string  `json:"payloadBase64"`
		ExpectedMatch bool    `json:"expectedMatch"`
	} `json:"mediaHashMatchVectors"`
	SecretExclusionVectors struct {
		Excluded []string `json:"excluded"`
		Allowed  []string `json:"allowed"`
	} `json:"secretExclusionVectors"`
	HLCOrderVectors []struct {
		Name         string `json:"name"`
		LHS          string `json:"lhs"`
		RHS          string `json:"rhs"`
		ExpectedSign int    `json:"expectedSign"`
	} `json:"hlcOrderVectors"`
	ConvergenceScenarios []struct {
		Name        string `json:"name"`
		Description string `json:"description"`
		Events      map[string]struct {
			ID               string   `json:"id"`
			Kind             string   `json:"kind"`
			Text             *string  `json:"text"`
			ContentHash      string   `json:"contentHash"`
			OriginDeviceID   string   `json:"originDeviceID"`
			OriginDeviceName string   `json:"originDeviceName"`
			IsPinned         bool     `json:"isPinned"`
			Tags             []string `json:"tags"`
			RemoteBlobID     *string  `json:"remoteBlobID"`
			CreatedOffsetSec float64  `json:"createdOffsetSec"`
			UpdatedOffsetSec float64  `json:"updatedOffsetSec"`
			DeletedOffsetSec *float64 `json:"deletedOffsetSec"`
			HLCTimestamp     *string  `json:"hlcTimestamp"`
		} `json:"events"`
		Permutations   [][]string `json:"permutations"`
		ExpectedActive []struct {
			ID               string   `json:"id"`
			OriginDeviceID   string   `json:"originDeviceID"`
			OriginDeviceName string   `json:"originDeviceName"`
			IsPinned         bool     `json:"isPinned"`
			Tags             []string `json:"tags"`
			RemoteBlobID     *string  `json:"remoteBlobID"`
			CreatedOffsetSec float64  `json:"createdOffsetSec"`
		} `json:"expectedActive"`
		ExpectedDeletedIDs []string `json:"expectedDeletedIDs"`
	} `json:"convergenceScenarios"`
}

func loadSyncConsistencyVectors(t *testing.T) syncConsistencyVectors {
	t.Helper()
	_, thisFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("failed to resolve caller path")
	}
	repoRoot := filepath.Clean(filepath.Join(filepath.Dir(thisFile), "..", "..", ".."))
	raw, err := os.ReadFile(filepath.Join(repoRoot, "docs", "sync-consistency-vectors.json"))
	if err != nil {
		t.Fatalf("read vectors: %v", err)
	}
	var vectors syncConsistencyVectors
	if err := json.Unmarshal(raw, &vectors); err != nil {
		t.Fatalf("unmarshal vectors: %v", err)
	}
	return vectors
}

func TestSyncConsistencyHashMediaSecretAndHLCVectors(t *testing.T) {
	vectors := loadSyncConsistencyVectors(t)
	if vectors.Version != 1 {
		t.Fatalf("unexpected version %d", vectors.Version)
	}

	for _, hv := range vectors.HashVectors {
		var payload []byte
		if hv.PayloadBase64 != nil {
			var err error
			payload, err = base64.StdEncoding.DecodeString(*hv.PayloadBase64)
			if err != nil {
				t.Fatalf("decode payload %s: %v", hv.Name, err)
			}
		}
		got := model.ComputeHash(model.ClipContentKind(hv.Kind), hv.Text, payload)
		if got != hv.ExpectedContentHash {
			t.Fatalf("hashVector %s: got %s, want %s", hv.Name, got, hv.ExpectedContentHash)
		}
	}

	for _, mv := range vectors.MediaHashMatchVectors {
		payload, err := base64.StdEncoding.DecodeString(mv.PayloadBase64)
		if err != nil {
			t.Fatalf("decode media payload %s: %v", mv.Name, err)
		}
		item := model.ClipItem{
			ID:               model.NewUUID(),
			Kind:             model.ClipContentKind(mv.Kind),
			Text:             mv.Text,
			ContentHash:      mv.ContentHash,
			OriginDeviceID:   "dev-a",
			OriginDeviceName: "Mac",
			Tags:             []string{},
		}
		if got := item.MatchesMediaHash(payload); got != mv.ExpectedMatch {
			t.Fatalf("mediaHashMatch %s: got %v, want %v", mv.Name, got, mv.ExpectedMatch)
		}
	}

	for _, text := range vectors.SecretExclusionVectors.Excluded {
		if !model.IsExcludedSecretText(text) {
			t.Fatalf("expected secret excluded: %q", text)
		}
	}
	for _, text := range vectors.SecretExclusionVectors.Allowed {
		if model.IsExcludedSecretText(text) {
			t.Fatalf("expected non-secret allowed: %q", text)
		}
	}

	for _, hv := range vectors.HLCOrderVectors {
		if got := model.CompareHLCTimestamps(hv.LHS, hv.RHS); got != hv.ExpectedSign {
			t.Fatalf("hlcOrder %s: got %d, want %d", hv.Name, got, hv.ExpectedSign)
		}
	}
}

func TestSyncConsistencyConvergenceVectorsAcrossAllGoStores(t *testing.T) {
	vectors := loadSyncConsistencyVectors(t)
	base := time.Now().UTC().Truncate(time.Second).Add(-10 * time.Minute)

	for _, sc := range vectors.ConvergenceScenarios {
		for _, perm := range sc.Permutations {
			tmp := t.TempDir()
			stores := []struct {
				name  string
				store ClipStore
			}{
				{"Memory", NewMemoryClipStore()},
				{"File", NewFileClipStore(filepath.Join(tmp, "clips-v1.json"), 200)},
			}

			for _, entry := range stores {
				ctx := sc.Name + " [" + strings.Join(perm, ",") + "] on " + entry.name
				for _, key := range perm {
					ev, ok := sc.Events[key]
					if !ok {
						t.Fatalf("missing event %s in %s", key, ctx)
					}
					var delTS *model.Timestamp
					if ev.DeletedOffsetSec != nil {
						ts := model.NewTimestamp(base.Add(time.Duration(*ev.DeletedOffsetSec) * time.Second))
						delTS = &ts
					}
					item := model.ClipItem{
						ID:               ev.ID,
						Kind:             model.ClipContentKind(ev.Kind),
						Text:             ev.Text,
						RemoteBlobID:     ev.RemoteBlobID,
						ContentHash:      ev.ContentHash,
						OriginDeviceID:   ev.OriginDeviceID,
						OriginDeviceName: ev.OriginDeviceName,
						IsPinned:         ev.IsPinned,
						Tags:             ev.Tags,
						CreatedAt:        model.NewTimestamp(base.Add(time.Duration(ev.CreatedOffsetSec) * time.Second)),
						UpdatedAt:        model.NewTimestamp(base.Add(time.Duration(ev.UpdatedOffsetSec) * time.Second)),
						DeletedAt:        delTS,
						HLCTimestamp:     ev.HLCTimestamp,
					}
					if _, err := entry.store.Upsert(item); err != nil {
						t.Fatalf("upsert failed in %s: %v", ctx, err)
					}
				}

				gotList, err := entry.store.List(0, "", false)
				if err != nil {
					t.Fatalf("list failed in %s: %v", ctx, err)
				}
				if len(gotList) != len(sc.ExpectedActive) {
					t.Fatalf("active count mismatch in %s: got %d, want %d (%+v)", ctx, len(gotList), len(sc.ExpectedActive), gotList)
				}
				for i, exp := range sc.ExpectedActive {
					got := gotList[i]
					if !strings.EqualFold(got.ID, exp.ID) {
						t.Fatalf("id mismatch in %s[%d]: got %s, want %s", ctx, i, got.ID, exp.ID)
					}
					if got.OriginDeviceID != exp.OriginDeviceID || got.OriginDeviceName != exp.OriginDeviceName {
						t.Fatalf("origin mismatch in %s[%d]: got (%s,%s), want (%s,%s)", ctx, i, got.OriginDeviceID, got.OriginDeviceName, exp.OriginDeviceID, exp.OriginDeviceName)
					}
					if got.IsPinned != exp.IsPinned {
						t.Fatalf("isPinned mismatch in %s[%d]: got %v, want %v", ctx, i, got.IsPinned, exp.IsPinned)
					}
					if len(got.Tags) != len(exp.Tags) {
						t.Fatalf("tags length mismatch in %s[%d]: got %v, want %v", ctx, i, got.Tags, exp.Tags)
					}
					for ti := range exp.Tags {
						if got.Tags[ti] != exp.Tags[ti] {
							t.Fatalf("tag mismatch in %s[%d]: got %v, want %v", ctx, i, got.Tags, exp.Tags)
						}
					}
					if !equalStringPtr(got.RemoteBlobID, exp.RemoteBlobID) {
						t.Fatalf("remoteBlobID mismatch in %s[%d]: got %v, want %v", ctx, i, got.RemoteBlobID, exp.RemoteBlobID)
					}
					expCreated := base.Add(time.Duration(exp.CreatedOffsetSec) * time.Second)
					if !got.CreatedAt.Time.Equal(expCreated) {
						t.Fatalf("createdAt mismatch in %s[%d]: got %v, want %v", ctx, i, got.CreatedAt.Time, expCreated)
					}
				}

				for _, delID := range sc.ExpectedDeletedIDs {
					activeItem, err := entry.store.Item(delID, false)
					if err != nil || activeItem != nil {
						t.Fatalf("expected active item nil for deleted %s in %s, got %+v err=%v", delID, ctx, activeItem, err)
					}
					tomb, err := entry.store.Item(delID, true)
					if err != nil || tomb == nil || !tomb.IsDeleted() {
						t.Fatalf("expected persisted tombstone for %s in %s, got %+v err=%v", delID, ctx, tomb, err)
					}
				}
			}
		}
	}
}
