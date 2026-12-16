package service

import (
	"context"
	"strings"
	"testing"

	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/clipboard"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/config"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

type fakeMonitor struct {
	paused    bool
	onCopy    clipboard.Handler
	lastWrite clipboard.WriteRequest
	readText  string
}

func (f *fakeMonitor) Start(onCopy clipboard.Handler) error { f.onCopy = onCopy; return nil }
func (f *fakeMonitor) Stop()                                {}
func (f *fakeMonitor) SetPaused(p bool)                     { f.paused = p }
func (f *fakeMonitor) IsPaused() bool                       { return f.paused }
func (f *fakeMonitor) Write(req clipboard.WriteRequest) error {
	f.lastWrite = req
	if req.Kind == clipboard.KindText {
		f.readText = req.Text
	}
	return nil
}
func (f *fakeMonitor) ReadText() (string, error) { return f.readText, nil }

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
