package service

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/clipboard"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/config"
	corecrypto "github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/relay"
)

type fakeMonitor struct {
	mu        sync.Mutex
	paused    bool
	onCopy    clipboard.Handler
	lastWrite clipboard.WriteRequest
	writes    []clipboard.WriteRequest
	readText  string
}

func (f *fakeMonitor) Start(onCopy clipboard.Handler) error { f.onCopy = onCopy; return nil }
func (f *fakeMonitor) Stop()                                {}
func (f *fakeMonitor) SetPaused(p bool)                     { f.paused = p }
func (f *fakeMonitor) IsPaused() bool                       { return f.paused }
func (f *fakeMonitor) Write(req clipboard.WriteRequest) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.lastWrite = req
	f.writes = append(f.writes, req)
	if req.Kind == clipboard.KindText {
		f.readText = req.Text
	}
	return nil
}
func (f *fakeMonitor) ReadText() (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.readText, nil
}
func (f *fakeMonitor) WriteCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.writes)
}
func (f *fakeMonitor) ResetWrites() {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.writes = nil
}

type stubTransport struct {
	ch        model.SyncChannelKind
	available bool
	incoming  chan model.SyncEnvelope
	sent      []model.SyncEnvelope
}

func newStubTransport(ch model.SyncChannelKind, available bool) *stubTransport {
	return &stubTransport{ch: ch, available: available, incoming: make(chan model.SyncEnvelope, 4)}
}

func (s *stubTransport) Channel() model.SyncChannelKind         { return s.ch }
func (s *stubTransport) IsAvailable() bool                      { return s.available }
func (s *stubTransport) Start(context.Context) error            { return nil }
func (s *stubTransport) Stop()                                  {}
func (s *stubTransport) Incoming() <-chan model.SyncEnvelope    { return s.incoming }
func (s *stubTransport) Send(_ context.Context, e model.SyncEnvelope) error {
	s.sent = append(s.sent, e)
	return nil
}

func TestServiceCoreGoIntegrationAndVectors(t *testing.T) {
	dir := t.TempDir()
	cfgStore, err := config.NewStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	mon := &fakeMonitor{}
	relayStub := newStubTransport(model.ChannelRelay, true)
	lanStub := newStubTransport(model.ChannelLAN, false)

	var loginEnabled bool
	svc, err := New(cfgStore, mon, PlatformHooks{
		SetOpenAtLogin: func(v bool) error { loginEnabled = v; return nil },
		OpenAtLogin:    func() bool { return loginEnabled },
	}, Options{
		DisableMDNS:    true,
		LANTransport:   lanStub,
		RelayTransport: relayStub,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := svc.Start(); err != nil {
		t.Fatal(err)
	}
	defer svc.Shutdown()

	// 1. Toggle LAN off & verify persistence
	res := svc.SetChannelEnabled("lan", false)
	if !res.OK || res.State.Channels.LANEnabled {
		t.Fatalf("expected LAN disabled: %+v", res)
	}

	// 2. Relay URL validation
	if bad := svc.SetRelayURL("ws://evil.example.com"); bad.OK {
		t.Fatal("expected insecure remote ws:// URL to be rejected")
	}
	if good := svc.SetRelayURL("wss://custom-relay.example.com"); !good.OK || good.State.Settings.RelayURL != "wss://custom-relay.example.com" {
		t.Fatalf("expected custom wss URL applied: %+v", good)
	}
	if reset := svc.ResetRelayURL(); !reset.OK || reset.State.Settings.RelayURL != model.DefaultRelayURLFromEnv() {
		t.Fatalf("expected default Relay URL restored: %+v", reset)
	}
	if enableRelay := svc.SetChannelEnabled("relay", true); !enableRelay.OK || !enableRelay.State.Channels.RelayEnabled {
		t.Fatalf("expected Relay enabled for integration capture test: %+v", enableRelay)
	}

	// 3. Passphrase validation & Swift vector room fingerprint check
	if short := svc.ApplyPassphrase("short"); short.OK {
		t.Fatal("expected <8 char passphrase rejected")
	}
	paired := svc.ApplyPassphrase("clipnest-test-passphrase-2026")
	if !paired.OK || paired.State.RoomFingerprint != "914CE359" {
		t.Fatalf("expected Swift vector room fingerprint 914CE359, got %+v", paired)
	}

	// 4. Concealed sync key export + exclusion from history + re-import
	copyKey := svc.CopySyncKey()
	if !copyKey.OK || !mon.lastWrite.Concealed || !strings.HasPrefix(mon.lastWrite.Text, "clipnest-key:") {
		t.Fatalf("expected concealed clipnest-key export, got %+v", mon.lastWrite)
	}
	exportedKey := mon.lastWrite.Text
	mon.onCopy(clipboard.Event{Kind: clipboard.KindText, Text: exportedKey})
	if len(svc.GetState().Items) != 0 {
		t.Fatal("sync key text must never enter clipboard history")
	}
	if imported := svc.ImportSyncKey(exportedKey); !imported.OK || imported.State.RoomFingerprint != "914CE359" {
		t.Fatalf("re-importing sync key failed: %+v", imported)
	}

	// 5. Capture color & URL -> classified via CoreGo model.ClassifyText
	mon.onCopy(clipboard.Event{Kind: clipboard.KindText, Text: "#3B76F6"})
	mon.onCopy(clipboard.Event{Kind: clipboard.KindText, Text: "https://clipnest.app"})
	st := svc.GetState()
	if len(st.Items) != 2 {
		t.Fatalf("expected 2 captured items, got %d", len(st.Items))
	}
	var colorID, urlID string
	for _, it := range st.Items {
		switch it.Kind {
		case "color":
			colorID = it.ID
		case "url":
			urlID = it.ID
		}
	}
	if colorID == "" || urlID == "" {
		t.Fatalf("expected both color and url items, got %+v", st.Items)
	}
	if len(relayStub.sent) < 2 {
		t.Fatalf("expected CoreGo SyncCoordinator to publish encrypted envelopes over Relay, sent=%d", len(relayStub.sent))
	}

	// 6. Pin, copy back, delete, start-on-login, pause monitoring
	pinRes := svc.TogglePin(colorID)
	if !pinRes.OK || !pinRes.State.Items[0].IsPinned || pinRes.State.Items[0].ID != colorID {
		t.Fatalf("expected pinned item sorted to top: %+v", pinRes.State.Items)
	}
	if cp := svc.CopyItem(colorID); !cp.OK || mon.lastWrite.Text != "#3B76F6" {
		t.Fatalf("CopyItem failed: %+v", cp)
	}
	if del := svc.DeleteItem(colorID); !del.OK || len(del.State.Items) != 1 {
		t.Fatalf("DeleteItem failed: %+v", del)
	}
	if login := svc.SetStartOnLogin(true); !login.OK || !loginEnabled {
		t.Fatalf("SetStartOnLogin failed: %+v", login)
	}
	if paused := svc.SetMonitoringPaused(true); !paused.OK || !mon.IsPaused() {
		t.Fatalf("SetMonitoringPaused failed: %+v", paused)
	}
}

type stubBlobClient struct {
	mu        sync.Mutex
	envelopes []model.SyncEnvelope
	lastOpts  relay.FetchRecentOptions
}

func (b *stubBlobClient) PublishEnvelope(_ context.Context, env model.SyncEnvelope, _ string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.envelopes = append(b.envelopes, env)
	return nil
}

func (b *stubBlobClient) FetchRecent(_ context.Context, _, _, _ string) ([]model.SyncEnvelope, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]model.SyncEnvelope(nil), b.envelopes...), nil
}

func (b *stubBlobClient) FetchRecentWithOptions(_ context.Context, _, _, _ string, opts relay.FetchRecentOptions) ([]model.SyncEnvelope, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.lastOpts = opts
	return append([]model.SyncEnvelope(nil), b.envelopes...), nil
}

func (b *stubBlobClient) UploadBlob(_ context.Context, _, _ string, _ []byte, _ string) error {
	return nil
}

func (b *stubBlobClient) DownloadBlob(_ context.Context, _, _ string, _ string) ([]byte, error) {
	return nil, nil
}

func TestServiceBackfillSafetyManualPullEchoSuppressionAndDeviceFilter(t *testing.T) {
	dir := t.TempDir()
	cfgStore, err := config.NewStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	mon := &fakeMonitor{}
	relayStub := newStubTransport(model.ChannelRelay, true)
	lanStub := newStubTransport(model.ChannelLAN, false)
	blobStub := &stubBlobClient{}

	svc, err := New(cfgStore, mon, PlatformHooks{}, Options{
		DisableMDNS:    true,
		LANTransport:   lanStub,
		RelayTransport: relayStub,
		BlobClient:     blobStub,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := svc.Start(); err != nil {
		t.Fatal(err)
	}
	defer svc.Shutdown()

	if res := svc.SetChannelEnabled("relay", true); !res.OK {
		t.Fatalf("enable relay: %+v", res)
	}

	// Capture one fresh local clip first
	mon.onCopy(clipboard.Event{Kind: clipboard.KindText, Text: "fresh local clip"})
	sentBefore := len(relayStub.sent)
	mon.ResetWrites()

	// Build a peer crypto sharing the same master key
	peerCrypto := corecrypto.New(cfgStore)

	// 1. Automatic WS backfill burst of 4 stale items (> 2m old) must NOT overwrite clipboard
	staleBase := time.Now().UTC().Truncate(time.Second).Add(-10 * time.Minute)
	for i := 0; i < 4; i++ {
		txt := "stale backfill " + string(rune('1'+i))
		it := model.NewClipItem(model.KindText, &txt, nil, "mac-peer", "MacBook Pro")
		it.CreatedAt = model.NewTimestamp(staleBase.Add(time.Duration(i*5) * time.Second))
		it.UpdatedAt = it.CreatedAt
		env, err := peerCrypto.Seal(it, "mac-peer")
		if err != nil {
			t.Fatal(err)
		}
		env.IsBackfill = true
		relayStub.incoming <- env
	}

	// Wait for coalesced backfill batch to land in store
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if len(svc.GetState().Items) >= 5 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if len(svc.GetState().Items) != 5 {
		t.Fatalf("expected 5 total items after stale backfill, got %d", len(svc.GetState().Items))
	}
	if mon.WriteCount() != 0 {
		t.Fatalf("stale automatic backfill must NOT overwrite clipboard, got %d writes", mon.WriteCount())
	}

	// 2. Manual PullRecent fetches a multi-item batch as backfill, writes AT MOST ONCE (newest), and shows 1 consolidated message
	pullBase := time.Now().UTC().Truncate(time.Second).Add(-5 * time.Minute)
	for i := 0; i < 3; i++ {
		txt := "manual pull " + string(rune('A'+i))
		it := model.NewClipItem(model.KindText, &txt, nil, "iphone-peer", "iPhone 16 Pro")
		it.CreatedAt = model.NewTimestamp(pullBase.Add(time.Duration(i*5) * time.Second))
		it.UpdatedAt = it.CreatedAt
		env, err := peerCrypto.Seal(it, "iphone-peer")
		if err != nil {
			t.Fatal(err)
		}
		_ = blobStub.PublishEnvelope(context.Background(), env, "")
	}

	pullRes := svc.PullRecent()
	if !pullRes.OK {
		t.Fatalf("PullRecent failed: %+v", pullRes)
	}
	if !strings.Contains(pullRes.Message, "3") {
		t.Fatalf("expected consolidated pull message mentioning 3 items, got %q", pullRes.Message)
	}
	if mon.WriteCount() != 1 || mon.lastWrite.Text != "manual pull C" {
		t.Fatalf("expected exactly 1 clipboard write for newest pulled item 'manual pull C', got count=%d last=%q", mon.WriteCount(), mon.lastWrite.Text)
	}

	// 3. CopyItem on a remote history item suppresses echo: re-capturing does NOT re-push or clobber origin
	var remoteID string
	for _, it := range pullRes.State.Items {
		if it.OriginDeviceID == "mac-peer" {
			remoteID = it.ID
			break
		}
	}
	if remoteID == "" {
		t.Fatal("expected mac-peer item in state")
	}
	cpRes := svc.CopyItem(remoteID)
	if !cpRes.OK {
		t.Fatalf("CopyItem failed: %+v", cpRes)
	}
	copiedText := mon.lastWrite.Text
	// Simulate OS clipboard echoing the copied history text back
	mon.onCopy(clipboard.Event{Kind: clipboard.KindText, Text: copiedText})
	if len(relayStub.sent) != sentBefore {
		t.Fatalf("CopyItem echo must NOT re-push to relay: before=%d after=%d", sentBefore, len(relayStub.sent))
	}
	for _, it := range svc.GetState().Items {
		if it.ID == remoteID && it.OriginDeviceID != "mac-peer" {
			t.Fatalf("CopyItem echo clobbered originDeviceID: %+v", it)
		}
	}

	// 4. Devices summary & originDeviceID filtering
	st := svc.GetState()
	if len(st.Devices) != 3 {
		t.Fatalf("expected 3 devices in AppStateDTO, got %+v", st.Devices)
	}
	macOnly := svc.GetItems("", false, "mac-peer")
	if len(macOnly) != 4 {
		t.Fatalf("expected 4 mac-peer items, got %d", len(macOnly))
	}
	filteredState := svc.GetStateFiltered("iphone-peer")
	if len(filteredState.Items) != 3 {
		t.Fatalf("expected 3 iphone-peer items in filtered state, got %d", len(filteredState.Items))
	}
}
