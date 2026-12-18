package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	// PingFrameText is the application-level keepalive frame handled by Cloudflare DO auto-response.
	PingFrameText = `{"type":"ping"}`

	DefaultPingInterval          = 25 * time.Second
	DefaultInitialReconnectDelay = 1 * time.Second
	DefaultMaxReconnectDelay     = 30 * time.Second
	DefaultDialTimeout           = 15 * time.Second
	DefaultReconnectReplayLimit  = 5
)

var (
	ErrNotConnected = errors.New("clipnest/relay: websocket transport not connected")
)

// IncomingFrameKind classifies parsed WebSocket messages.
type IncomingFrameKind int

const (
	FrameIgnored IncomingFrameKind = iota
	FramePong
	FrameEnvelope
)

// IncomingFrame is the result of parsing a WebSocket frame from the Relay.
type IncomingFrame struct {
	Kind     IncomingFrameKind
	Envelope model.SyncEnvelope
}

// ParseIncomingData parses a WebSocket text or binary frame matching Swift RelayTransport.parseIncomingData.
func ParseIncomingData(data []byte) IncomingFrame {
	var control struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(data, &control); err == nil && control.Type == "pong" {
		return IncomingFrame{Kind: FramePong}
	}
	var env model.SyncEnvelope
	if err := json.Unmarshal(data, &env); err == nil && env.Version > 0 && env.RoomID != "" && len(env.Ciphertext) > 0 {
		return IncomingFrame{Kind: FrameEnvelope, Envelope: env}
	}
	return IncomingFrame{Kind: FrameIgnored}
}

// ReconnectDelay computes capped exponential backoff matching Swift RelayTransport.reconnectDelay.
func ReconnectDelay(attempt int, initial, maxDelay time.Duration) time.Duration {
	if initial <= 0 {
		initial = DefaultInitialReconnectDelay
	}
	if maxDelay < initial {
		maxDelay = initial
	}
	if attempt < 0 {
		attempt = 0
	}
	if attempt > 16 {
		attempt = 16
	}
	delay := initial << uint(attempt)
	if delay <= 0 || delay > maxDelay {
		return maxDelay
	}
	return delay
}

// TransportConfig configures a WebSocket RelayTransport.
type TransportConfig struct {
	BaseURL               string
	RoomID                string
	DeviceID              string
	RoomAuthToken         string
	PingInterval          time.Duration
	InitialReconnectDelay time.Duration
	MaxReconnectDelay     time.Duration
	DialTimeout           time.Duration
	ReplayLimit           int
	InitialSince          *time.Time
	Dialer                *websocket.Dialer
	OnStateChange         func(connected bool)
}

// Transport maintains an authenticated, auto-reconnecting WebSocket connection to the ClipNest Relay.
type Transport struct {
	wsURL                 *url.URL
	roomAuthToken         string
	pingInterval          time.Duration
	initialReconnectDelay time.Duration
	maxReconnectDelay     time.Duration
	replayLimit           int
	dialer                *websocket.Dialer
	onStateChange         func(connected bool)

	mu               sync.Mutex
	writeMu          sync.Mutex
	conn             *websocket.Conn
	running          bool
	connected        bool
	cancel           context.CancelFunc
	doneCh           chan struct{}
	incoming         chan model.SyncEnvelope
	pongCount        atomic.Int64
	reconnectCount   atomic.Int64
	lastPongUnixSec  atomic.Int64
	lastSeenSentAtMs atomic.Int64
}

// NewTransport validates config and returns a ready-to-start Relay WebSocket Transport.
func NewTransport(cfg TransportConfig) (*Transport, error) {
	baseURL, err := ParseBaseURL(cfg.BaseURL)
	if err != nil {
		return nil, err
	}
	wsURL, err := WebSocketURL(baseURL, cfg.RoomID, cfg.DeviceID)
	if err != nil {
		return nil, err
	}
	pingInterval := cfg.PingInterval
	if pingInterval == 0 {
		pingInterval = DefaultPingInterval
	}
	initialDelay := cfg.InitialReconnectDelay
	if initialDelay <= 0 {
		initialDelay = DefaultInitialReconnectDelay
	}
	maxDelay := cfg.MaxReconnectDelay
	if maxDelay <= 0 {
		maxDelay = DefaultMaxReconnectDelay
	}
	dialTimeout := cfg.DialTimeout
	if dialTimeout <= 0 {
		dialTimeout = DefaultDialTimeout
	}
	replayLimit := cfg.ReplayLimit
	if replayLimit <= 0 {
		replayLimit = DefaultReconnectReplayLimit
	}
	dialer := cfg.Dialer
	if dialer == nil {
		dialer = &websocket.Dialer{
			Proxy:            http.ProxyFromEnvironment,
			HandshakeTimeout: dialTimeout,
		}
	}
	tr := &Transport{
		wsURL:                 wsURL,
		roomAuthToken:         strings.TrimSpace(cfg.RoomAuthToken),
		pingInterval:          pingInterval,
		initialReconnectDelay: initialDelay,
		maxReconnectDelay:     maxDelay,
		replayLimit:           replayLimit,
		dialer:                dialer,
		onStateChange:         cfg.OnStateChange,
		incoming:              make(chan model.SyncEnvelope, 64),
	}
	if cfg.InitialSince != nil && !cfg.InitialSince.IsZero() {
		tr.lastSeenSentAtMs.Store(cfg.InitialSince.UTC().UnixMilli())
	}
	return tr, nil
}

// Channel returns model.ChannelRelay.
func (t *Transport) Channel() model.SyncChannelKind {
	return model.ChannelRelay
}

// WebSocketEndpoint returns the resolved `/ws?room=...&device=...` URL.
func (t *Transport) WebSocketEndpoint() *url.URL {
	cp := *t.wsURL
	return &cp
}

// LastSeenSince returns the high-water envelope timestamp used for WS reconnect `since` cursors.
func (t *Transport) LastSeenSince() time.Time {
	ms := t.lastSeenSentAtMs.Load()
	if ms <= 0 {
		return time.Time{}
	}
	return time.UnixMilli(ms).UTC()
}

// SetLastSeenSince updates the high-water cursor used for subsequent WS dial `since` queries.
func (t *Transport) SetLastSeenSince(ts time.Time) {
	if ts.IsZero() {
		return
	}
	t.advanceLastSeenMs(ts.UTC().UnixMilli())
}

func (t *Transport) advanceLastSeenMs(ms int64) {
	if ms <= 0 {
		return
	}
	for {
		cur := t.lastSeenSentAtMs.Load()
		if ms <= cur {
			return
		}
		if t.lastSeenSentAtMs.CompareAndSwap(cur, ms) {
			return
		}
	}
}

func (t *Transport) buildDialURL() string {
	u := *t.wsURL
	q := u.Query()
	if t.replayLimit > 0 {
		q.Set("replay_limit", strconv.Itoa(t.replayLimit))
	}
	if sinceMs := t.lastSeenSentAtMs.Load(); sinceMs > 0 {
		q.Set("since", strconv.FormatInt(sinceMs, 10))
	}
	u.RawQuery = q.Encode()
	return u.String()
}

// IsAvailable reports whether the WebSocket is currently connected.
func (t *Transport) IsAvailable() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.connected && t.conn != nil
}

// PongCount returns the total number of keepalive pongs received since Start.
func (t *Transport) PongCount() int64 {
	return t.pongCount.Load()
}

// ReconnectCount returns the number of reconnect attempts initiated after disconnect.
func (t *Transport) ReconnectCount() int64 {
	return t.reconnectCount.Load()
}

// LastPongAt returns the timestamp of the most recent keepalive pong, or zero Time.
func (t *Transport) LastPongAt() time.Time {
	sec := t.lastPongUnixSec.Load()
	if sec == 0 {
		return time.Time{}
	}
	return time.Unix(sec, 0).UTC()
}

// Incoming returns the receive-only channel of incoming SyncEnvelopes.
func (t *Transport) Incoming() <-chan model.SyncEnvelope {
	return t.incoming
}

// Start launches the WebSocket supervisor goroutine (idempotent if already running).
func (t *Transport) Start(ctx context.Context) error {
	t.mu.Lock()
	if t.running {
		t.mu.Unlock()
		return nil
	}
	runCtx, cancel := context.WithCancel(ctx)
	t.running = true
	t.cancel = cancel
	t.doneCh = make(chan struct{})
	t.pongCount.Store(0)
	t.reconnectCount.Store(0)
	t.lastPongUnixSec.Store(0)
	doneCh := t.doneCh
	t.mu.Unlock()

	go t.supervisor(runCtx, doneCh)
	return nil
}

// Stop closes the active WebSocket connection and waits for the supervisor to exit.
func (t *Transport) Stop() {
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return
	}
	t.running = false
	cancel := t.cancel
	doneCh := t.doneCh
	conn := t.conn
	wasConnected := t.connected
	t.conn = nil
	t.connected = false
	t.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if conn != nil {
		t.writeMu.Lock()
		_ = conn.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(websocket.CloseGoingAway, ""),
			time.Now().Add(time.Second),
		)
		t.writeMu.Unlock()
		_ = conn.Close()
	}
	if doneCh != nil {
		<-doneCh
	}
	if wasConnected && t.onStateChange != nil {
		t.onStateChange(false)
	}
}

// Send encodes and transmits a SyncEnvelope over the active WebSocket connection.
func (t *Transport) Send(ctx context.Context, envelope model.SyncEnvelope) error {
	t.mu.Lock()
	conn := t.conn
	connected := t.connected
	t.mu.Unlock()
	if !connected || conn == nil {
		return ErrNotConnected
	}

	payload, err := json.Marshal(envelope)
	if err != nil {
		return err
	}

	t.writeMu.Lock()
	deadline := time.Now().Add(15 * time.Second)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = conn.SetWriteDeadline(deadline)
	err = conn.WriteMessage(websocket.BinaryMessage, payload)
	_ = conn.SetWriteDeadline(time.Time{})
	t.writeMu.Unlock()

	if err != nil {
		t.setDisconnected(conn)
		_ = conn.Close()
		return err
	}
	return nil
}

func (t *Transport) makeHeaders() http.Header {
	h := make(http.Header)
	if t.roomAuthToken != "" {
		h.Set(RoomAuthHeader, t.roomAuthToken)
	}
	return h
}

func (t *Transport) setConnected(conn *websocket.Conn) {
	t.mu.Lock()
	changed := !t.connected
	t.conn = conn
	t.connected = true
	cb := t.onStateChange
	t.mu.Unlock()
	if changed && cb != nil {
		cb(true)
	}
}

func (t *Transport) setDisconnected(conn *websocket.Conn) {
	t.mu.Lock()
	changed := false
	if t.conn == conn {
		changed = t.connected
		t.conn = nil
		t.connected = false
	}
	cb := t.onStateChange
	t.mu.Unlock()
	if changed && cb != nil {
		cb(false)
	}
}

func (t *Transport) supervisor(ctx context.Context, doneCh chan struct{}) {
	defer close(doneCh)

	attempt := 0
	firstConnect := true

	for {
		if ctx.Err() != nil {
			return
		}
		if !firstConnect {
			delay := ReconnectDelay(attempt, t.initialReconnectDelay, t.maxReconnectDelay)
			attempt++
			timer := time.NewTimer(delay)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			t.reconnectCount.Add(1)
		}
		firstConnect = false

		dialURL := t.buildDialURL()
		conn, resp, err := t.dialer.DialContext(ctx, dialURL, t.makeHeaders())
		if resp != nil && resp.Body != nil {
			_ = resp.Body.Close()
		}
		if err != nil {
			continue
		}

		connectedAt := time.Now().UTC()
		t.setConnected(conn)

		var unansweredPings atomic.Int32
		stopCloser := make(chan struct{})
		pingDone := make(chan struct{})
		if t.pingInterval > 0 {
			go t.runPingLoop(ctx, conn, &unansweredPings, stopCloser, pingDone)
		} else {
			close(pingDone)
		}

		// Close conn promptly if ctx is cancelled while blocked in ReadMessage.
		go func(c *websocket.Conn) {
			select {
			case <-ctx.Done():
				_ = c.Close()
			case <-stopCloser:
			}
		}(conn)

		// Receive loop
		for {
			_, data, readErr := conn.ReadMessage()
			if readErr != nil {
				break
			}
			unansweredPings.Store(0)
			frame := ParseIncomingData(data)
			switch frame.Kind {
			case FrameEnvelope:
				attempt = 0
				env := frame.Envelope
				if !env.SentAt.Time.IsZero() {
					t.advanceLastSeenMs(env.SentAt.Time.UTC().UnixMilli())
					if !env.IsBackfill && env.SentAt.Time.Before(connectedAt.Add(-2*time.Second)) {
						env.IsBackfill = true
					}
				}
				select {
				case t.incoming <- env:
				case <-ctx.Done():
				}
			case FramePong:
				attempt = 0
				t.pongCount.Add(1)
				t.lastPongUnixSec.Store(time.Now().UTC().Unix())
			case FrameIgnored:
			}
		}

		close(stopCloser)
		t.setDisconnected(conn)
		_ = conn.Close()
		<-pingDone
	}
}

func (t *Transport) runPingLoop(
	ctx context.Context,
	conn *websocket.Conn,
	unanswered *atomic.Int32,
	stop <-chan struct{},
	done chan struct{},
) {
	defer close(done)
	ticker := time.NewTicker(t.pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-stop:
			return
		case <-ticker.C:
			if !t.isActiveConn(conn) {
				return
			}
			if unanswered.Load() >= 2 {
				t.setDisconnected(conn)
				_ = conn.Close()
				return
			}
			unanswered.Add(1)
			t.writeMu.Lock()
			_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
			err := conn.WriteMessage(websocket.TextMessage, []byte(PingFrameText))
			_ = conn.SetWriteDeadline(time.Time{})
			t.writeMu.Unlock()
			if err != nil {
				t.setDisconnected(conn)
				_ = conn.Close()
				return
			}
		}
	}
}

func (t *Transport) isActiveConn(conn *websocket.Conn) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.running && t.connected && t.conn == conn
}
