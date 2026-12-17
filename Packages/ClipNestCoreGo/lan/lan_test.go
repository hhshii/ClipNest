package lan

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

func TestLANFrameMatchesProtocolTestVector(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "test-vectors.json"))
	if err != nil {
		t.Fatalf("read test-vectors.json: %v", err)
	}
	var doc struct {
		TextClipItem struct {
			Envelope struct {
				CanonicalJSON  string `json:"canonicalJSON"`
				LANFrameBase64 string `json:"lanFrameBase64"`
				MessageID      string `json:"messageID"`
				RoomID         string `json:"roomID"`
			} `json:"envelope"`
		} `json:"textClipItem"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}

	wantFrame, err := base64.StdEncoding.DecodeString(doc.TextClipItem.Envelope.LANFrameBase64)
	if err != nil {
		t.Fatalf("decode lanFrameBase64: %v", err)
	}
	gotFrame, err := EncodePayload([]byte(doc.TextClipItem.Envelope.CanonicalJSON), DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("EncodePayload: %v", err)
	}
	if !bytes.Equal(gotFrame, wantFrame) {
		t.Fatalf("LAN frame bytes mismatch")
	}
	decoded, err := DecodeFrame(wantFrame, DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("DecodeFrame: %v", err)
	}
	if decoded.MessageID != doc.TextClipItem.Envelope.MessageID || decoded.RoomID != doc.TextClipItem.Envelope.RoomID {
		t.Fatalf("decoded envelope mismatch: %+v", decoded)
	}
}

func TestLANFrameSafetyCapAndStreamingExtract(t *testing.T) {
	// Exceeding 20 MiB cap must fail on encode and header decode
	var bigHeader [4]byte
	binary.BigEndian.PutUint32(bigHeader[:], uint32(DefaultMaxFrameSize+1))
	if _, err := DecodeHeader(bigHeader[:], DefaultMaxFrameSize); !errors.Is(err, ErrFrameTooLarge) {
		t.Fatalf("expected ErrFrameTooLarge, got %v", err)
	}
	if _, err := EncodePayload([]byte("123456"), 4); !errors.Is(err, ErrFrameTooLarge) {
		t.Fatalf("expected ErrFrameTooLarge on encode, got %v", err)
	}
	if _, err := EncodePayload(nil, DefaultMaxFrameSize); !errors.Is(err, ErrEmptyFrame) {
		t.Fatalf("expected ErrEmptyFrame, got %v", err)
	}

	env1 := model.SyncEnvelope{
		Version:        1,
		MessageID:      model.NewUUID(),
		RoomID:         "914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c",
		SenderDeviceID: "dev-1",
		SentAt:         model.NowTimestamp(),
		Ciphertext:     []byte{1, 2, 3},
	}
	env2 := model.SyncEnvelope{
		Version:        1,
		MessageID:      model.NewUUID(),
		RoomID:         "914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c",
		SenderDeviceID: "dev-1",
		SentAt:         model.NowTimestamp(),
		Ciphertext:     []byte{4, 5, 6},
	}
	f1, err := EncodeEnvelope(env1, DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("EncodeEnvelope 1: %v", err)
	}
	f2, err := EncodeEnvelope(env2, DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("EncodeEnvelope 2: %v", err)
	}

	// Partial + concatenated buffer
	streamBuf := append(append([]byte(nil), f1...), f2[:len(f2)-3]...)
	got, rem, err := ExtractFrames(streamBuf, DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("ExtractFrames partial: %v", err)
	}
	if len(got) != 1 || got[0].MessageID != env1.MessageID {
		t.Fatalf("expected 1 frame, got %d", len(got))
	}
	rem = append(rem, f2[len(f2)-3:]...)
	got2, rem2, err := ExtractFrames(rem, DefaultMaxFrameSize)
	if err != nil {
		t.Fatalf("ExtractFrames remainder: %v", err)
	}
	if len(got2) != 1 || got2[0].MessageID != env2.MessageID || len(rem2) != 0 {
		t.Fatalf("expected 2nd frame with 0 remainder, got %d rem=%d", len(got2), len(rem2))
	}
}

func TestMDNSPacketRoundTripAndRoomTagFiltering(t *testing.T) {
	pkt := BuildMDNSAnnouncement(
		"clipnest-mac12345",
		"macbook.local.",
		49152,
		"2681ba461ae0",
		[]net.IP{net.ParseIP("192.168.1.42")},
		120,
	)

	// Matching roomTag sees peer
	disc := NewMDNSDiscovery("win99999", "2681ba461ae0", 0, nil)
	matched := disc.ProcessPacket(pkt, time.Now().UTC())
	if len(matched) != 1 {
		t.Fatalf("expected 1 matching peer, got %d", len(matched))
	}
	if matched[0].InstanceName != "clipnest-mac12345" || matched[0].Port != 49152 || matched[0].RoomTag != "2681ba461ae0" {
		t.Fatalf("unexpected peer: %+v", matched[0])
	}
	if len(matched[0].Addrs) != 1 || matched[0].Addrs[0].String() != "192.168.1.42" {
		t.Fatalf("unexpected peer addrs: %+v", matched[0].Addrs)
	}

	// Different roomTag ignores peer
	strangerDisc := NewMDNSDiscovery("win99999", "ffffffffffff", 0, nil)
	if got := strangerDisc.ProcessPacket(pkt, time.Now().UTC()); len(got) != 0 {
		t.Fatalf("expected 0 peers for mismatched roomTag, got %d", len(got))
	}

	// Self instance is ignored
	selfDisc := NewMDNSDiscovery("mac12345", "2681ba461ae0", 0, nil)
	if got := selfDisc.ProcessPacket(pkt, time.Now().UTC()); len(got) != 0 {
		t.Fatalf("expected self instance to be ignored, got %d", len(got))
	}
}

func TestLANTransportRefusesPlaintextTCPFallbackWithoutTLSPSK(t *testing.T) {
	prov, _ := crypto.NewInMemoryKeyProvider(nil)
	c := crypto.New(prov)
	creds, err := c.TransportCredentials()
	if err != nil {
		t.Fatalf("TransportCredentials: %v", err)
	}

	tr := NewTransport(TransportConfig{
		DeviceID:    "win-1",
		Credentials: creds.LAN,
		EnableMDNS:  false,
	})
	if err := tr.Start(context.Background()); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer tr.Stop()

	if tr.State() != StateUnsupportedTLSPSK {
		t.Fatalf("expected StateUnsupportedTLSPSK, got %s", tr.State())
	}
	if tr.IsAvailable() {
		t.Fatal("expected IsAvailable() == false without TLS-PSK")
	}
	if err := tr.Connect(context.Background(), "127.0.0.1:9999"); !errors.Is(err, ErrTLSPSKUnsupported) {
		t.Fatalf("expected ErrTLSPSKUnsupported on Connect, got %v", err)
	}
	env := model.SyncEnvelope{
		Version:        1,
		MessageID:      model.NewUUID(),
		RoomID:         creds.RoomID,
		SenderDeviceID: "win-1",
		SentAt:         model.NowTimestamp(),
		Ciphertext:     []byte{1, 2, 3},
	}
	if err := tr.Send(context.Background(), env); !errors.Is(err, ErrTLSPSKUnsupported) {
		t.Fatalf("expected ErrTLSPSKUnsupported on Send, got %v", err)
	}
}

// loopbackTestSecureConnector simulates an authenticated TLS-PSK connector for unit-testing
// the framed bidirectional LANTransport plumbing.
type loopbackTestSecureConnector struct{}

func (loopbackTestSecureConnector) ListenTLSPSK(_ context.Context, _ crypto.LANSessionCredentials) (net.Listener, error) {
	return net.Listen("tcp", "127.0.0.1:0")
}

func (loopbackTestSecureConnector) DialTLSPSK(ctx context.Context, address string, _ crypto.LANSessionCredentials) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, "tcp", address)
}

func TestLANTransportWithPluggableSecureConnector(t *testing.T) {
	prov, _ := crypto.NewInMemoryKeyProvider(nil)
	c := crypto.New(prov)
	creds, _ := c.TransportCredentials()
	conn := loopbackTestSecureConnector{}

	peerA := NewTransport(TransportConfig{
		DeviceID:       "device-a",
		Credentials:    creds.LAN,
		EnableMDNS:     false,
		SecureDialer:   conn,
		SecureListener: conn,
	})
	peerB := NewTransport(TransportConfig{
		DeviceID:       "device-b",
		Credentials:    creds.LAN,
		EnableMDNS:     false,
		SecureDialer:   conn,
		SecureListener: conn,
	})

	ctx := context.Background()
	if err := peerA.Start(ctx); err != nil {
		t.Fatalf("peerA.Start: %v", err)
	}
	defer peerA.Stop()
	if err := peerB.Start(ctx); err != nil {
		t.Fatalf("peerB.Start: %v", err)
	}
	defer peerB.Stop()

	if err := peerA.Connect(ctx, peerB.ListeningAddr().String()); err != nil {
		t.Fatalf("peerA.Connect: %v", err)
	}
	if !peerA.IsAvailable() {
		t.Fatal("expected peerA.IsAvailable() == true")
	}

	text := "LAN frame hello"
	item := model.NewClipItem(model.KindText, &text, nil, "device-a", "Device A")
	env, err := c.Seal(item, "device-a")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}
	if err := peerA.Send(ctx, env); err != nil {
		t.Fatalf("peerA.Send: %v", err)
	}

	select {
	case got := <-peerB.Incoming():
		opened, err := c.Open(got)
		if err != nil {
			t.Fatalf("Open: %v", err)
		}
		if opened.ID != item.ID || opened.Text == nil || *opened.Text != text {
			t.Fatalf("received item mismatch: %+v", opened)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for LAN frame on peerB")
	}
}

func TestCNL2ProviderLoopbackAndAuthRejection(t *testing.T) {
	keyA := make([]byte, 32)
	keyB := make([]byte, 32)
	for i := range keyA {
		keyA[i] = byte(i + 1)
		keyB[i] = byte(i + 99)
	}
	provA, err := crypto.NewInMemoryKeyProvider(keyA)
	if err != nil {
		t.Fatalf("NewInMemoryKeyProvider good: %v", err)
	}
	provB, err := crypto.NewInMemoryKeyProvider(keyB)
	if err != nil {
		t.Fatalf("NewInMemoryKeyProvider bad: %v", err)
	}
	cryptoGood := crypto.New(provA)
	cryptoBad := crypto.New(provB)
	credsGood, err := cryptoGood.TransportCredentials()
	if err != nil {
		t.Fatalf("TransportCredentials good: %v", err)
	}
	credsBad, err := cryptoBad.TransportCredentials()
	if err != nil {
		t.Fatalf("TransportCredentials bad: %v", err)
	}

	provider := NewCNL2Provider()
	peerA := NewTransport(TransportConfig{
		DeviceID:       "win-a",
		Credentials:    credsGood.LAN,
		EnableMDNS:     false,
		SecureDialer:   provider,
		SecureListener: provider,
	})
	peerB := NewTransport(TransportConfig{
		DeviceID:       "win-b",
		Credentials:    credsGood.LAN,
		EnableMDNS:     false,
		SecureDialer:   provider,
		SecureListener: provider,
	})
	peerBad := NewTransport(TransportConfig{
		DeviceID:       "win-bad",
		Credentials:    credsBad.LAN,
		EnableMDNS:     false,
		SecureDialer:   provider,
		SecureListener: provider,
	})

	ctx := context.Background()
	if err := peerA.Start(ctx); err != nil {
		t.Fatalf("peerA.Start: %v", err)
	}
	defer peerA.Stop()
	if err := peerB.Start(ctx); err != nil {
		t.Fatalf("peerB.Start: %v", err)
	}
	defer peerB.Stop()
	if err := peerBad.Start(ctx); err != nil {
		t.Fatalf("peerBad.Start: %v", err)
	}
	defer peerBad.Stop()

	// Wrong PSK must fail authentication immediately
	if err := peerBad.Connect(ctx, peerB.ListeningAddr().String()); err == nil {
		t.Fatal("expected CNL2 handshake with wrong PSK to fail")
	}

	// Matching PSK succeeds and transfers encrypted SyncEnvelopes bidirectionally
	if err := peerA.Connect(ctx, peerB.ListeningAddr().String()); err != nil {
		t.Fatalf("peerA.Connect CNL2: %v", err)
	}

	text := "Hello CNL2 from Go Windows/Desktop!"
	item := model.NewClipItem(model.KindText, &text, nil, "win-a", "Windows")
	env, err := cryptoGood.Seal(item, "win-a")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}
	if err := peerA.Send(ctx, env); err != nil {
		t.Fatalf("peerA.Send CNL2: %v", err)
	}

	select {
	case got := <-peerB.Incoming():
		opened, err := cryptoGood.Open(got)
		if err != nil {
			t.Fatalf("Open: %v", err)
		}
		if opened.ID != item.ID || opened.Text == nil || *opened.Text != text {
			t.Fatalf("CNL2 received mismatch: %+v", opened)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for CNL2 frame on peerB")
	}
}
