// Run from the ClipNestCoreGo module. Use the same file for both builds.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/coordinator"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/store"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	dir, err := os.MkdirTemp("", "clipnest-duplicate")
	check(err)
	defer os.RemoveAll(dir)
	key, err := crypto.GenerateMasterKey()
	check(err)
	provider, err := crypto.NewInMemoryKeyProvider(key)
	check(err)
	for _, thumbnailBytes := range []int{0, 16 * 1024} {
		history := make([]model.ClipItem, 200)
		path := filepath.Join(dir, fmt.Sprintf("%d.json", thumbnailBytes))
		for i := range history {
			text := fmt.Sprintf("Clipboard text sample %04d", i)
			item := model.NewClipItem(model.KindText, &text, nil, "desk", "Desktop")
			if thumbnailBytes > 0 && i%2 == 0 {
				item.Kind = model.KindImage
				item.ThumbnailData = make([]byte, thumbnailBytes)
				item.ContentHash = model.ComputeHash(item.Kind, &text, nil)
			}
			item.IsPinned = i < 3
			item.CreatedAt = model.NewTimestamp(time.Unix(1750000000+int64(i)*60, 0))
			item.UpdatedAt = item.CreatedAt
			history[i] = item
		}
		original, err := json.Marshal(history)
		check(err)
		check(os.WriteFile(path, original, 0600))
		clips := store.NewFileClipStore(path, 200)
		syncer, err := coordinator.New(coordinator.Config{
			DeviceID: "desk", DeviceName: "Desktop", Store: clips, Crypto: crypto.New(provider),
		})
		check(err)
		rows, err := clips.List(0, "", false)
		check(err)
		if len(rows) != 200 || !rows[0].IsPinned {
			panic("invalid history fixture")
		}
		latest := history[len(history)-1]
		start := time.Now()
		for i := 0; i < 100; i++ {
			report, err := syncer.CaptureLocalText(context.Background(), *latest.Text, nil)
			check(err)
			if report.Item.ID != latest.ID || report.Suppressed || len(report.RealtimeChannelsUsed) != 0 {
				panic("unexpected duplicate capture result")
			}
		}
		elapsed := time.Since(start)
		stored, err := os.ReadFile(path)
		check(err)
		if string(stored) != string(original) {
			panic("duplicate captures changed persistent history")
		}
		fmt.Printf("thumb=%d ops=100 ms=%.6f rows=200 checked=100\n", thumbnailBytes, float64(elapsed.Nanoseconds())/1e6)
	}
}
