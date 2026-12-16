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

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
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
