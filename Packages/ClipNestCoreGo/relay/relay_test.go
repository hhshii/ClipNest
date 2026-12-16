package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/hhshii/clip-nest/Packages/ClipNestCoreGo/model"
)

func TestEndpointValidationMatchesSwiftSecurityRules(t *testing.T) {
	rejected := []string{
		"http://relay.example.test",
		"ws://192.168.1.10:8787",
		"http://0.0.0.0:8787",
		"http://127.0.0.1.example.test",
		"http://localhost.example.test",
		"http://127.1",
		"wss://user:@relay.example.test",
		"https://@relay.example.test",
		"http://localhost@127.0.0.1:8787",
		"https:///missing-host",
		"ftp://relay.example.test",
		"",
	}
	for _, raw := range rejected {
		if u, err := ParseBaseURL(raw); err == nil {
			t.Fatalf("expected endpoint %q to be rejected, got %v", raw, u)
		}
	}

	accepted := []struct {
		raw        string
		wantHTTP   string
		wantWS     string
	}{
		{"https://relay.example.test", "https", "wss"},
		{"WSS://relay.example.test", "https", "wss"},
		{"  http://localhost:8787\n", "http", "ws"},
		{"ws://127.0.0.1:8787", "http", "ws"},
		{"http://127.0.0.2:8787", "http", "ws"},
		{"ws://[::1]:8787", "http", "ws"},
	}
	for _, tc := range accepted {
		u, err := ParseBaseURL(tc.raw)
		if err != nil {
			t.Fatalf("expected endpoint %q to be accepted, got err %v", tc.raw, err)
		}
		httpU, err := HTTPBaseURL(u)
		if err != nil || httpU.Scheme != tc.wantHTTP {
			t.Fatalf("HTTPBaseURL(%q) = %v, %v; want scheme %s", tc.raw, httpU, err, tc.wantHTTP)
		}
		wsU, err := WebSocketURL(u, "room123", "dev1")
		if err != nil || wsU.Scheme != tc.wantWS || wsU.Path != "/ws" {
			t.Fatalf("WebSocketURL(%q) = %v, %v; want scheme %s", tc.raw, wsU, err, tc.wantWS)
		}
	}
}

func TestAllowsRedirectPolicy(t *testing.T) {
	mustURL := func(s string) *url.URL {
		u, err := url.Parse(s)
		if err != nil {
			t.Fatalf("url.Parse(%q): %v", s, err)
		}
		return u
	}

	secure := mustURL("wss://relay.example.test/ws")
	if !AllowsRedirect(secure, mustURL("https://RELAY.example.test:443/next")) {
		t.Fatal("expected same-origin default-port redirect to be allowed")
	}
	for _, bad := range []string{
		"https://other.example.test/next",
		"https://relay.example.test:444/next",
		"http://relay.example.test/next",
		"https://user@relay.example.test/next",
	} {
		if AllowsRedirect(secure, mustURL(bad)) {
			t.Fatalf("expected redirect to %q to be blocked", bad)
		}
	}
}

func TestHTTPClientPublishRecentBlobAndCrossOriginRedirectBlock(t *testing.T) {
	const authToken = "acaa56c603c20619b06037676ae9cebe91eaccd562d3ec3596cf885f91e218c5"
	const roomID = "914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c"

	var foreignHits atomic.Int32
	foreign := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		foreignHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer foreign.Close()

	var mu sync.Mutex
	var storedEnvelopes []model.SyncEnvelope
	blobs := map[string][]byte{}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/recent" && r.URL.Query().Get("room") == "cross-origin" {
			http.Redirect(w, r, foreign.URL+"/steal", http.StatusTemporaryRedirect)
			return
		}
		if r.URL.Path == "/recent" && r.URL.Query().Get("room") == "same-origin" {
			http.Redirect(w, r, "/recent-target", http.StatusTemporaryRedirect)
			return
		}
		if r.Header.Get(RoomAuthHeader) != authToken {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch {
		case r.URL.Path == "/recent-target":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "envelopes": []model.SyncEnvelope{}})
		case r.Method == http.MethodPost && r.URL.Path == "/publish":
			var env model.SyncEnvelope
			if err := json.NewDecoder(r.Body).Decode(&env); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			mu.Lock()
			storedEnvelopes = append(storedEnvelopes, env)
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "delivered": 1})
		case r.Method == http.MethodGet && r.URL.Path == "/recent":
			mu.Lock()
			list := append([]model.SyncEnvelope(nil), storedEnvelopes...)
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "envelopes": list})
		case r.Method == http.MethodPut && r.URL.Path == "/blob/"+roomID+"/blob-1":
			data, _ := io.ReadAll(r.Body)
			mu.Lock()
			blobs["blob-1"] = data
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case r.Method == http.MethodGet && r.URL.Path == "/blob/"+roomID+"/blob-1":
			mu.Lock()
			data, ok := blobs["blob-1"]
			mu.Unlock()
			if !ok {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.Header().Set("Content-Type", "application/octet-stream")
			_, _ = w.Write(data)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	client, err := NewClient(srv.URL, authToken, nil)
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}

	ctx := context.Background()
	env := model.SyncEnvelope{
		Version:        model.CurrentEnvelopeVersion,
		MessageID:      model.NewUUID(),
		RoomID:         roomID,
		SenderDeviceID: "win-1",
		SentAt:         model.NowTimestamp(),
		Ciphertext:     []byte{1, 2, 3, 4},
	}
	if err := client.PublishEnvelope(ctx, env, ""); err != nil {
		t.Fatalf("PublishEnvelope: %v", err)
	}
	recent, err := client.FetchRecent(ctx, roomID, "mac-1", "")
	if err != nil {
		t.Fatalf("FetchRecent: %v", err)
	}
	if len(recent) != 1 || recent[0].MessageID != env.MessageID {
		t.Fatalf("unexpected recent envelopes: %+v", recent)
	}

	blobBytes := []byte("encrypted-media-payload")
	if err := client.UploadBlob(ctx, roomID, "blob-1", blobBytes, ""); err != nil {
		t.Fatalf("UploadBlob: %v", err)
	}
	gotBlob, err := client.DownloadBlob(ctx, roomID, "blob-1", "")
	if err != nil {
		t.Fatalf("DownloadBlob: %v", err)
	}
	if !bytes.Equal(gotBlob, blobBytes) {
		t.Fatalf("blob mismatch")
	}

	// Same-origin redirect preserves auth and succeeds
	if _, err := client.FetchRecent(ctx, "same-origin", "mac-1", ""); err != nil {
		t.Fatalf("same-origin redirect failed: %v", err)
	}

	// Cross-origin redirect must stop without hitting foreign server
	_, err = client.FetchRecent(ctx, "cross-origin", "mac-1", "")
	var httpErr *HTTPError
	if !errors.As(err, &httpErr) || httpErr.StatusCode != http.StatusTemporaryRedirect {
		t.Fatalf("expected 307 HTTPError on cross-origin redirect, got %v", err)
	}
	if foreignHits.Load() != 0 {
		t.Fatalf("foreign server received %d requests on cross-origin redirect", foreignHits.Load())
	}
}

func TestWebSocketTransportPingPongSendReceiveAndReconnect(t *testing.T) {
	const authToken = "acaa56c603c20619b06037676ae9cebe91eaccd562d3ec3596cf885f91e218c5"
	const roomID = "914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c"

	upgrader := websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return true }}
	var connCount atomic.Int32
	var sawAuth atomic.Bool

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(RoomAuthHeader) == authToken {
			sawAuth.Store(true)
		}
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()
		n := connCount.Add(1)

		for {
			msgType, data, err := conn.ReadMessage()
			if err != nil {
				return
			}
			if string(data) == PingFrameText {
				_ = conn.WriteMessage(websocket.TextMessage, []byte(`{"type":"pong"}`))
				if n == 1 {
					// Force disconnect after first pong to test auto-reconnect!
					_ = conn.Close()
					return
				}
				continue
			}
			// Echo envelopes back
			_ = conn.WriteMessage(msgType, data)
		}
	}))
	defer srv.Close()

	tr, err := NewTransport(TransportConfig{
		BaseURL:               srv.URL,
		RoomID:                roomID,
		DeviceID:              "win-1",
		RoomAuthToken:         authToken,
		PingInterval:          40 * time.Millisecond,
		InitialReconnectDelay: 25 * time.Millisecond,
		MaxReconnectDelay:     100 * time.Millisecond,
	})
	if err != nil {
		t.Fatalf("NewTransport: %v", err)
	}

	ctx := context.Background()
	if err := tr.Start(ctx); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer tr.Stop()

	// Wait until connected, pong received, and reconnected at least once.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if tr.IsAvailable() && tr.PongCount() >= 2 && tr.ReconnectCount() >= 1 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if !sawAuth.Load() {
		t.Fatal("server did not observe X-ClipNest-Room-Auth header")
	}
	if tr.PongCount() < 2 || tr.ReconnectCount() < 1 {
		t.Fatalf("expected >=2 pongs and >=1 reconnect, got pongs=%d reconnects=%d", tr.PongCount(), tr.ReconnectCount())
	}

	env := model.SyncEnvelope{
		Version:        model.CurrentEnvelopeVersion,
		MessageID:      model.NewUUID(),
		RoomID:         roomID,
		SenderDeviceID: "win-1",
		SentAt:         model.NowTimestamp(),
		Ciphertext:     []byte{9, 8, 7, 6},
	}
	if err := tr.Send(ctx, env); err != nil {
		t.Fatalf("Send: %v", err)
	}

	select {
	case got := <-tr.Incoming():
		if got.MessageID != env.MessageID || !bytes.Equal(got.Ciphertext, env.Ciphertext) {
			t.Fatalf("received envelope mismatch: %+v", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for echoed envelope")
	}
}

func TestReconnectDelayBackoff(t *testing.T) {
	if got := ReconnectDelay(0, time.Second, 30*time.Second); got != time.Second {
		t.Fatalf("attempt 0 = %v, want 1s", got)
	}
	if got := ReconnectDelay(3, time.Second, 30*time.Second); got != 8*time.Second {
		t.Fatalf("attempt 3 = %v, want 8s", got)
	}
	if got := ReconnectDelay(10, time.Second, 30*time.Second); got != 30*time.Second {
		t.Fatalf("attempt 10 = %v, want 30s", got)
	}
}
