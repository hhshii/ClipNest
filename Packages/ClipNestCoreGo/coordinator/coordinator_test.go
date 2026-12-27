package coordinator

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/relay"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/store"
)

type mockTransport struct {
	ch        model.SyncChannelKind
	mu        sync.Mutex
	available bool
	failSend  bool
	sent      []model.SyncEnvelope
	incoming  chan model.SyncEnvelope
}

func newMockTransport(ch model.SyncChannelKind, avail bool) *mockTransport {
	return &mockTransport{
		ch:        ch,
		available: avail,
		incoming:  make(chan model.SyncEnvelope, 16),
	}
}

func (m *mockTransport) Channel() model.SyncChannelKind { return m.ch }
func (m *mockTransport) IsAvailable() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.available
}
func (m *mockTransport) Start(_ context.Context) error { return nil }
func (m *mockTransport) Stop()                         {}
func (m *mockTransport) Send(_ context.Context, env model.SyncEnvelope) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.failSend {
		return errors.New("mock send failure")
	}
	m.sent = append(m.sent, env)
	return nil
}
func (m *mockTransport) Incoming() <-chan model.SyncEnvelope { return m.incoming }
func (m *mockTransport) SentCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.sent)
}
func (m *mockTransport) Sent() []model.SyncEnvelope {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]model.SyncEnvelope(nil), m.sent...)
}

type mockBlobClient struct {
	mu        sync.Mutex
	blobs     map[string][]byte
	published []model.SyncEnvelope
}

func newMockBlobClient() *mockBlobClient {
	return &mockBlobClient{blobs: make(map[string][]byte)}
}

func (b *mockBlobClient) PublishEnvelope(_ context.Context, env model.SyncEnvelope, _ string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.published = append(b.published, env)
	return nil
}
func (b *mockBlobClient) FetchRecent(_ context.Context, _, _, _ string) ([]model.SyncEnvelope, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]model.SyncEnvelope(nil), b.published...), nil
}
func (b *mockBlobClient) UploadBlob(_ context.Context, roomID, blobID string, ct []byte, _ string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.blobs[roomID+"/"+blobID] = append([]byte(nil), ct...)
	return nil
}
func (b *mockBlobClient) DownloadBlob(_ context.Context, roomID, blobID string, _ string) ([]byte, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	data, ok := b.blobs[roomID+"/"+blobID]
	if !ok {
		return nil, errors.New("blob not found")
	}
	return append([]byte(nil), data...), nil
}

func TestCoordinatorChannelTogglesFanoutAndUUIDDedup(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	p1, _ := crypto.NewInMemoryKeyProvider(key)
	p2, _ := crypto.NewInMemoryKeyProvider(key)
	c1 := crypto.New(p1)
	c2 := crypto.New(p2)

	lanMock := newMockTransport(model.ChannelLAN, true)
	relayMock := newMockTransport(model.ChannelRelay, true)
	prefsStore := store.NewPreferencesStore(filepath.Join(t.TempDir(), "prefs.json"))

	sender, err := New(Config{
		DeviceID:         "win-1",
		DeviceName:       "Windows PC",
		Store:            store.NewMemoryClipStore(),
		PreferencesStore: prefsStore,
		Crypto:           c1,
		LANTransport:     lanMock,
		RelayTransport:   relayMock,
	})
	if err != nil {
		t.Fatalf("New sender: %v", err)
	}

	ctx := context.Background()
	if err := sender.SetRelayEnabled(ctx, true); err != nil {
		t.Fatalf("SetRelayEnabled(true): %v", err)
	}
	if err := sender.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer sender.Stop()

	// Both LAN & Relay enabled -> fans out to both
	rep, err := sender.CaptureLocalText(ctx, "https://example.com/item?id=9&utm_source=test", nil)
	if err != nil {
		t.Fatalf("CaptureLocalText: %v", err)
	}
	if rep.Item.Text == nil || *rep.Item.Text != "https://example.com/item?id=9" {
		t.Fatalf("expected tracking param cleaned, got %+v", rep.Item.Text)
	}
	if lanMock.SentCount() != 1 || relayMock.SentCount() != 1 {
		t.Fatalf("expected fanout to both channels, got lan=%d relay=%d", lanMock.SentCount(), relayMock.SentCount())
	}

	// Independently toggle LAN off -> only Relay receives next item
	if err := sender.SetLANEnabled(ctx, false); err != nil {
		t.Fatalf("SetLANEnabled(false): %v", err)
	}
	if _, err := sender.CaptureLocalText(ctx, "Relay only message", nil); err != nil {
		t.Fatalf("CaptureLocalText 2: %v", err)
	}
	if lanMock.SentCount() != 1 || relayMock.SentCount() != 2 {
		t.Fatalf("expected only relay send after LAN toggle off, got lan=%d relay=%d", lanMock.SentCount(), relayMock.SentCount())
	}

	if err := sender.SetLANEnabled(ctx, true); err != nil {
		t.Fatal(err)
	}
	image := []byte("inline image payload")
	if _, err := sender.CaptureLocalImage(ctx, image, nil, "capture.jpg", "image/jpeg", nil); err != nil {
		t.Fatal(err)
	}
	lanImage, relayImage := lanMock.Sent()[1], relayMock.Sent()[2]
	if lanImage.MessageID != relayImage.MessageID || !bytes.Equal(lanImage.Ciphertext, relayImage.Ciphertext) {
		t.Fatal("expected both channels to use the same sealed image")
	}
	if opened, err := c2.Open(lanImage); err != nil || !bytes.Equal(opened.PayloadData, image) {
		t.Fatalf("inline image round trip failed: %v", err)
	}

	// Receiver deduplicates identical UUID arriving over both LAN and Relay
	var receivedCount atomic.Int32
	receiver, err := New(Config{
		DeviceID:   "mac-1",
		DeviceName: "MacBook Pro",
		Store:      store.NewMemoryClipStore(),
		Crypto:     c2,
		OnRemoteItemReceived: func(_ model.ClipItem, _ model.SyncChannelKind) {
			receivedCount.Add(1)
		},
	})
	if err != nil {
		t.Fatalf("New receiver: %v", err)
	}

	env := lanMock.Sent()[0]
	receiver.HandleIncoming(ctx, env, model.ChannelLAN, true)
	receiver.HandleIncoming(ctx, env, model.ChannelRelay, true)
	items, err := receiver.RecentItems(10, "", false)
	if err != nil || len(items) != 1 || receivedCount.Load() != 1 {
		t.Fatalf("expected 1 deduplicated item and 1 callback, got items=%d cb=%d err=%v", len(items), receivedCount.Load(), err)
	}
}

func TestCoordinatorLargeMediaBlobOffloadAndEncryptedDownload(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	p1, _ := crypto.NewInMemoryKeyProvider(key)
	p2, _ := crypto.NewInMemoryKeyProvider(key)
	c1 := crypto.New(p1)
	c2 := crypto.New(p2)

	blobClient := newMockBlobClient()
	relayMock := newMockTransport(model.ChannelRelay, true)

	ms1, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "media1"))
	ms2, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "media2"))

	prefs := model.DefaultSyncPreferences()
	prefs.IsLANEnabled = false
	prefs.IsRelayEnabled = true

	sender, err := New(Config{
		DeviceID:       "win-1",
		DeviceName:     "Windows",
		Store:          store.NewMemoryClipStore(),
		MediaStore:     ms1,
		Preferences:    &prefs,
		Crypto:         c1,
		RelayTransport: relayMock,
		BlobClient:     blobClient,
	})
	if err != nil {
		t.Fatalf("New sender: %v", err)
	}

	receiver, err := New(Config{
		DeviceID:    "mac-1",
		DeviceName:  "Mac",
		Store:       store.NewMemoryClipStore(),
		MediaStore:  ms2,
		Preferences: &prefs,
		Crypto:      c2,
		BlobClient:  blobClient,
	})
	if err != nil {
		t.Fatalf("New receiver: %v", err)
	}

	// Create 400 KiB image (> 384 KiB threshold) so it offloads to encrypted blob storage
	largeImage := bytes.Repeat([]byte{0xAB, 0xCD, 0xEF, 0x01}, 102400) // 409,600 bytes
	ctx := context.Background()
	report, err := sender.CaptureLocalImage(ctx, largeImage, nil, "screenshot.png", "image/png", nil)
	if err != nil {
		t.Fatalf("CaptureLocalImage: %v", err)
	}
	if len(report.RealtimeChannelsUsed) != 1 || report.RealtimeChannelsUsed[0] != model.ChannelRelay {
		t.Fatalf("expected relay delivery, got %+v", report.RealtimeChannelsUsed)
	}
	if relayMock.SentCount() != 1 {
		t.Fatalf("expected 1 relay envelope, got %d", relayMock.SentCount())
	}

	// Verify wire envelope omitted PayloadData and set RemoteBlobID
	wireEnv := relayMock.Sent()[0]
	wireItem, err := c2.Open(wireEnv)
	if err != nil {
		t.Fatalf("Open wire envelope: %v", err)
	}
	if len(wireItem.PayloadData) != 0 || wireItem.RemoteBlobID == nil || *wireItem.RemoteBlobID == "" {
		t.Fatalf("expected offloaded blob pointer, got payload=%d blobID=%v", len(wireItem.PayloadData), wireItem.RemoteBlobID)
	}

	// Receiver handles envelope and downloads + decrypts + verifies contentHash
	saved := receiver.HandleIncoming(ctx, wireEnv, model.ChannelRelay, false)
	if saved == nil {
		t.Fatal("expected receiver to accept offloaded media envelope")
	}
	localPath, err := receiver.EnsureLocalMediaPath(ctx, *saved)
	if err != nil {
		t.Fatalf("EnsureLocalMediaPath: %v", err)
	}
	diskBytes, err := os.ReadFile(localPath)
	if err != nil {
		t.Fatalf("ReadFile(%s): %v", localPath, err)
	}
	if !bytes.Equal(diskBytes, largeImage) {
		t.Fatal("downloaded decrypted media bytes mismatch")
	}

	// Foreign room envelopes are silently dropped without triggering decryptionFailed
	strangerProv, _ := crypto.NewInMemoryKeyProvider(nil)
	strangerCrypto := crypto.New(strangerProv)
	txt := "stranger secret"
	strangerEnv, _ := strangerCrypto.Seal(model.NewClipItem(model.KindText, &txt, nil, "stranger", "Stranger"), "stranger")
	var diagCount atomic.Int32
	receiver.SetOnDiagnosticEvent(func(ev DiagnosticEvent) {
		if ev.Kind == DiagDecryptionFailed {
			diagCount.Add(1)
		}
	})
	if res := receiver.HandleIncoming(ctx, strangerEnv, model.ChannelRelay, true); res != nil {
		t.Fatalf("expected foreign room envelope dropped, got %+v", res)
	}
	if diagCount.Load() != 0 {
		t.Fatalf("expected 0 decryptionFailed events for foreign room, got %d", diagCount.Load())
	}
}

func TestCoordinatorPassphraseRelayURLAndPullRecent(t *testing.T) {
	p1, _ := crypto.NewInMemoryKeyProvider(nil)
	c1 := crypto.New(p1)
	blob := newMockBlobClient()
	prefsStore := store.NewPreferencesStore(filepath.Join(t.TempDir(), "prefs.json"))

	coord, err := New(Config{
		DeviceID:         "win-1",
		DeviceName:       "Windows",
		Store:            store.NewMemoryClipStore(),
		PreferencesStore: prefsStore,
		Crypto:           c1,
		BlobClient:       blob,
		DisableMDNS:      true,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	ctx := context.Background()
	if err := coord.ApplyPassphrase(ctx, "clipnest-test-passphrase-2026"); err != nil {
		t.Fatalf("ApplyPassphrase: %v", err)
	}
	if fp := coord.RoomFingerprint(); fp != "914CE359" {
		t.Fatalf("expected roomFingerprint 914CE359, got %s", fp)
	}
	if err := coord.SetRelayURL(ctx, "http://relay.example.test"); err == nil {
		t.Fatal("expected insecure non-loopback http:// relay URL to be rejected")
	}
	if err := coord.SetRelayURL(ctx, "wss://relay.example.test"); err != nil {
		t.Fatalf("SetRelayURL valid wss: %v", err)
	}
	if coord.Preferences().RelayBaseURLString != "wss://relay.example.test" {
		t.Fatalf("unexpected relay URL: %s", coord.Preferences().RelayBaseURLString)
	}
	if err := coord.ResetRelayURL(ctx); err != nil {
		t.Fatalf("ResetRelayURL: %v", err)
	}
	if coord.Preferences().RelayBaseURLString != model.DefaultRelayURLFromEnv() {
		t.Fatalf("expected default relay URL, got %s", coord.Preferences().RelayBaseURLString)
	}

	// Simulate another device publishing an envelope, then PullRecent fetches and decrypts it.
	txt := "pulled from recent"
	remoteItem := model.NewClipItem(model.KindText, &txt, nil, "iphone-1", "iPhone")
	env, err := c1.Seal(remoteItem, "iphone-1")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}
	_ = blob.PublishEnvelope(ctx, env, "")

	pulled, err := coord.PullRecent(ctx)
	if err != nil || len(pulled) != 1 || pulled[0].ID != remoteItem.ID {
		t.Fatalf("PullRecent mismatch: pulled=%+v err=%v", pulled, err)
	}
}

type optionsMockBlobClient struct {
	mockBlobClient
	lastOpts relay.FetchRecentOptions
}

func (b *optionsMockBlobClient) FetchRecentWithOptions(
	_ context.Context,
	_, _, _ string,
	opts relay.FetchRecentOptions,
) ([]model.SyncEnvelope, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.lastOpts = opts
	return append([]model.SyncEnvelope(nil), b.published...), nil
}

func TestCoordinatorEchoSuppressionClockSkewBatchBackfillAndDevices(t *testing.T) {
	key, _ := crypto.GenerateMasterKey()
	p1, _ := crypto.NewInMemoryKeyProvider(key)
	c1 := crypto.New(p1)

	relayMock := newMockTransport(model.ChannelRelay, true)
	blobMock := &optionsMockBlobClient{mockBlobClient: *newMockBlobClient()}
	ms, _ := store.NewMediaFileStore(filepath.Join(t.TempDir(), "media"))
	prefs := model.DefaultSyncPreferences()
	prefs.IsLANEnabled = false
	prefs.IsRelayEnabled = true

	var mu sync.Mutex
	var callbacks []struct {
		id     string
		source ReceiveSource
	}

	coord, err := New(Config{
		DeviceID:       "win-local",
		DeviceName:     "Windows Local",
		Store:          store.NewMemoryClipStore(),
		MediaStore:     ms,
		Preferences:    &prefs,
		Crypto:         c1,
		RelayTransport: relayMock,
		BlobClient:     blobMock,
		DisableMDNS:    true,
		OnRemoteItemReceivedWithSource: func(item model.ClipItem, _ model.SyncChannelKind, src ReceiveSource) {
			mu.Lock()
			callbacks = append(callbacks, struct {
				id     string
				source ReceiveSource
			}{id: item.ID, source: src})
			mu.Unlock()
		},
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	ctx := context.Background()

	// 1. Clock-skew clamping on remote ingest + auto echo suppression
	futureText := "hello from fast peer"
	futureItem := model.NewClipItem(model.KindText, &futureText, nil, "mac-peer", "MacBook Pro")
	futureTS := model.NewTimestamp(time.Now().UTC().Add(10 * time.Minute))
	futureItem.CreatedAt = futureTS
	futureItem.UpdatedAt = futureTS
	envFuture, err := c1.Seal(futureItem, "mac-peer")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}
	saved := coord.HandleIncoming(ctx, envFuture, model.ChannelRelay, true)
	if saved == nil {
		t.Fatal("expected remote item saved")
	}
	if saved.CreatedAt.Time.After(time.Now().UTC().Add(6 * time.Second)) {
		t.Fatalf("expected remote CreatedAt clamped to <= now+5s, got %v", saved.CreatedAt.Time)
	}

	// Re-capturing the remote text locally (even with whitespace/CRLF drift) must be suppressed and not broadcast!
	rep, err := coord.CaptureLocalText(ctx, "  hello from fast peer\r\n", nil)
	if err != nil {
		t.Fatalf("CaptureLocalText echo: %v", err)
	}
	if !rep.Suppressed || relayMock.SentCount() != 0 {
		t.Fatalf("expected local text echo suppressed without broadcast, suppressed=%v sent=%d", rep.Suppressed, relayMock.SentCount())
	}

	// 2. Explicit SuppressLocalEcho on media suppresses CaptureLocalMedia BEFORE saving file or broadcasting
	imgBytes := []byte{0x89, 0x50, 0x4E, 0x47, 10, 20, 30, 40}
	imgItem := model.NewClipItem(model.KindImage, nil, imgBytes, "iphone-peer", "iPhone")
	coord.SuppressLocalEcho(imgItem)
	mediaRep, err := coord.CaptureLocalImage(ctx, imgBytes, nil, "shot.png", "image/png", nil)
	if err != nil {
		t.Fatalf("CaptureLocalImage echo: %v", err)
	}
	if !mediaRep.Suppressed || relayMock.SentCount() != 0 {
		t.Fatalf("expected local media echo suppressed without broadcast, suppressed=%v sent=%d", mediaRep.Suppressed, relayMock.SentCount())
	}

	// 3. PullRecent routes through HandleIncomingBatch as ReceiveSourceBackfill and notifies AT MOST ONCE for newest item
	mu.Lock()
	callbacks = nil
	mu.Unlock()

	base := time.Now().UTC().Truncate(time.Second).Add(-2 * time.Minute)
	var newestID string
	for i := 0; i < 4; i++ {
		txt := "backfill item " + string(rune('A'+i))
		it := model.NewClipItem(model.KindText, &txt, nil, "iphone-peer", "iPhone 16")
		it.CreatedAt = model.NewTimestamp(base.Add(time.Duration(i*10) * time.Second))
		it.UpdatedAt = it.CreatedAt
		if i == 3 {
			newestID = it.ID
		}
		env, err := c1.Seal(it, "iphone-peer")
		if err != nil {
			t.Fatalf("Seal backfill %d: %v", i, err)
		}
		_ = blobMock.PublishEnvelope(ctx, env, "")
	}

	pulled, err := coord.PullRecent(ctx)
	if err != nil || len(pulled) != 4 {
		t.Fatalf("expected 4 pulled items, got %d err=%v", len(pulled), err)
	}
	if blobMock.lastOpts.Limit != relay.DefaultPullRecentLimit {
		t.Fatalf("expected default pull limit %d, got %d", relay.DefaultPullRecentLimit, blobMock.lastOpts.Limit)
	}
	mu.Lock()
	if len(callbacks) != 1 || callbacks[0].id != newestID || callbacks[0].source != ReceiveSourceBackfill {
		t.Fatalf("expected exactly 1 backfill callback for newest item %s, got %+v", newestID, callbacks)
	}
	mu.Unlock()

	// 4. RecentItemsFiltered & KnownDevices
	filtered, err := coord.RecentItemsFiltered(20, "", false, "iphone-peer")
	if err != nil || len(filtered) != 4 {
		t.Fatalf("expected 4 items for iphone-peer, got %d err=%v", len(filtered), err)
	}
	devices, err := coord.KnownDevices()
	if err != nil || len(devices) != 2 {
		t.Fatalf("expected 2 known devices, got %+v err=%v", devices, err)
	}
}
