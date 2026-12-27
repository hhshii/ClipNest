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
	PingFrameText                = `{"type":"ping"}`
	DefaultPingInterval          = 25 * time.Second
	DefaultInitialReconnectDelay = 1 * time.Second
	DefaultMaxReconnectDelay     = 30 * time.Second
	DefaultDialTimeout           = 15 * time.Second
	DefaultReconnectReplayLimit  = 5
)

var ErrNotConnected = errors.New("clipnest/relay: websocket transport not connected")

type IncomingFrameKind int

const (
	FrameIgnored IncomingFrameKind = iota
	FramePong
	FrameEnvelope
)

type (
	IncomingFrame struct {
		Kind     IncomingFrameKind
		Envelope model.SyncEnvelope
	}
	TransportConfig struct {
		BaseURL, RoomID, DeviceID, RoomAuthToken                            string
		PingInterval, InitialReconnectDelay, MaxReconnectDelay, DialTimeout time.Duration
		ReplayLimit                                                         int
		InitialSince                                                        *time.Time
		Dialer                                                              *websocket.Dialer
		OnStateChange                                                       func(connected bool)
	}
	Transport struct {
		cfg                                                          TransportConfig
		wsURL                                                        *url.URL
		mu, writeMu                                                  sync.Mutex
		conn                                                         *websocket.Conn
		running, connected                                           bool
		cancel                                                       context.CancelFunc
		doneCh                                                       chan struct{}
		incoming                                                     chan model.SyncEnvelope
		pongCount, reconnectCount, lastPongUnixSec, lastSeenSentAtMs atomic.Int64
	}
)

func ParseIncomingData(data []byte) IncomingFrame {
	var control struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(data, &control) == nil && control.Type == "pong" {
		return IncomingFrame{Kind: FramePong}
	}
	var env model.SyncEnvelope
	if json.Unmarshal(data, &env) == nil && env.Version > 0 && env.RoomID != "" && len(env.Ciphertext) > 0 {
		return IncomingFrame{Kind: FrameEnvelope, Envelope: env}
	}
	return IncomingFrame{Kind: FrameIgnored}
}

func ReconnectDelay(attempt int, initial, maxDelay time.Duration) time.Duration {
	if initial <= 0 {
		initial = DefaultInitialReconnectDelay
	}
	maxDelay = max(maxDelay, initial)
	if delay := initial << uint(min(max(attempt, 0), 16)); delay > 0 && delay <= maxDelay {
		return delay
	}
	return maxDelay
}

func defaultDur(v, def time.Duration) time.Duration {
	if v <= 0 {
		return def
	}
	return v
}

func NewTransport(cfg TransportConfig) (*Transport, error) {
	baseURL, err := ParseBaseURL(cfg.BaseURL)
	if err != nil {
		return nil, err
	}
	wsURL, err := WebSocketURL(baseURL, cfg.RoomID, cfg.DeviceID)
	if err != nil {
		return nil, err
	}
	if cfg.PingInterval == 0 {
		cfg.PingInterval = DefaultPingInterval
	}
	if cfg.ReplayLimit <= 0 {
		cfg.ReplayLimit = DefaultReconnectReplayLimit
	}
	cfg.RoomAuthToken = strings.TrimSpace(cfg.RoomAuthToken)
	cfg.InitialReconnectDelay = defaultDur(cfg.InitialReconnectDelay, DefaultInitialReconnectDelay)
	cfg.MaxReconnectDelay = defaultDur(cfg.MaxReconnectDelay, DefaultMaxReconnectDelay)
	if cfg.Dialer == nil {
		cfg.Dialer = &websocket.Dialer{Proxy: http.ProxyFromEnvironment, HandshakeTimeout: defaultDur(cfg.DialTimeout, DefaultDialTimeout)}
	}
	tr := &Transport{cfg: cfg, wsURL: wsURL, incoming: make(chan model.SyncEnvelope, 64)}
	if cfg.InitialSince != nil && !cfg.InitialSince.IsZero() {
		tr.lastSeenSentAtMs.Store(cfg.InitialSince.UTC().UnixMilli())
	}
	return tr, nil
}

func (t *Transport) Channel() model.SyncChannelKind      { return model.ChannelRelay }
func (t *Transport) Incoming() <-chan model.SyncEnvelope { return t.incoming }
func (t *Transport) PongCount() int64                    { return t.pongCount.Load() }
func (t *Transport) ReconnectCount() int64               { return t.reconnectCount.Load() }
func (t *Transport) WebSocketEndpoint() *url.URL         { cp := *t.wsURL; return &cp }
func (t *Transport) IsAvailable() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.connected && t.conn != nil
}
func (t *Transport) LastSeenSince() time.Time {
	if ms := t.lastSeenSentAtMs.Load(); ms > 0 {
		return time.UnixMilli(ms).UTC()
	}
	return time.Time{}
}
func (t *Transport) SetLastSeenSince(ts time.Time) {
	if !ts.IsZero() {
		t.advanceLastSeenMs(ts.UTC().UnixMilli())
	}
}
func (t *Transport) LastPongAt() time.Time {
	if sec := t.lastPongUnixSec.Load(); sec != 0 {
		return time.Unix(sec, 0).UTC()
	}
	return time.Time{}
}

func (t *Transport) advanceLastSeenMs(ms int64) {
	for ms > 0 {
		cur := t.lastSeenSentAtMs.Load()
		if ms <= cur || t.lastSeenSentAtMs.CompareAndSwap(cur, ms) {
			return
		}
	}
}

func (t *Transport) buildDialURL() string {
	u := *t.wsURL
	q := u.Query()
	if t.cfg.ReplayLimit > 0 {
		q.Set("replay_limit", strconv.Itoa(t.cfg.ReplayLimit))
	}
	if sinceMs := t.lastSeenSentAtMs.Load(); sinceMs > 0 {
		q.Set("since", strconv.FormatInt(sinceMs, 10))
	}
	u.RawQuery = q.Encode()
	return u.String()
}

func (t *Transport) Start(ctx context.Context) error {
	t.mu.Lock()
	if t.running {
		t.mu.Unlock()
		return nil
	}
	runCtx, cancel := context.WithCancel(ctx)
	t.running, t.cancel, t.doneCh = true, cancel, make(chan struct{})
	t.pongCount.Store(0)
	t.reconnectCount.Store(0)
	t.lastPongUnixSec.Store(0)
	doneCh := t.doneCh
	t.mu.Unlock()
	go t.supervisor(runCtx, doneCh)
	return nil
}

func (t *Transport) Stop() {
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return
	}
	t.running = false
	cancel, doneCh, conn, wasConnected := t.cancel, t.doneCh, t.conn, t.connected
	t.conn, t.connected = nil, false
	t.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		t.writeMu.Lock()
		_ = conn.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseGoingAway, ""), time.Now().Add(time.Second))
		t.writeMu.Unlock()
		_ = conn.Close()
	}
	if doneCh != nil {
		<-doneCh
	}
	if wasConnected && t.cfg.OnStateChange != nil {
		t.cfg.OnStateChange(false)
	}
}

func (t *Transport) writeMessage(conn *websocket.Conn, msgType int, payload []byte, deadline time.Time) error {
	t.writeMu.Lock()
	_ = conn.SetWriteDeadline(deadline)
	err := conn.WriteMessage(msgType, payload)
	_ = conn.SetWriteDeadline(time.Time{})
	t.writeMu.Unlock()
	if err != nil {
		t.dropConn(conn)
	}
	return err
}

func (t *Transport) dropConn(conn *websocket.Conn) {
	t.setConnState(conn, false)
	_ = conn.Close()
}

func (t *Transport) Send(ctx context.Context, envelope model.SyncEnvelope) error {
	t.mu.Lock()
	conn, connected := t.conn, t.connected
	t.mu.Unlock()
	if !connected || conn == nil {
		return ErrNotConnected
	}
	payload, err := json.Marshal(envelope)
	if err != nil {
		return err
	}
	dl := time.Now().Add(15 * time.Second)
	if ctxDL, ok := ctx.Deadline(); ok && ctxDL.Before(dl) {
		dl = ctxDL
	}
	return t.writeMessage(conn, websocket.BinaryMessage, payload, dl)
}

func (t *Transport) setConnState(conn *websocket.Conn, connected bool) {
	t.mu.Lock()
	var changed bool
	if connected {
		changed, t.conn, t.connected = !t.connected, conn, true
	} else if t.conn == conn {
		changed, t.conn, t.connected = t.connected, nil, false
	}
	t.mu.Unlock()
	if changed && t.cfg.OnStateChange != nil {
		t.cfg.OnStateChange(connected)
	}
}

func (t *Transport) supervisor(ctx context.Context, doneCh chan struct{}) {
	defer close(doneCh)
	headers := http.Header{}
	if t.cfg.RoomAuthToken != "" {
		headers.Set(RoomAuthHeader, t.cfg.RoomAuthToken)
	}
	for attempt, first := 0, true; ctx.Err() == nil; first = false {
		if !first {
			timer := time.NewTimer(ReconnectDelay(attempt, t.cfg.InitialReconnectDelay, t.cfg.MaxReconnectDelay))
			attempt++
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			t.reconnectCount.Add(1)
		}
		conn, resp, err := t.cfg.Dialer.DialContext(ctx, t.buildDialURL(), headers)
		if resp != nil && resp.Body != nil {
			_ = resp.Body.Close()
		}
		if err != nil {
			continue
		}
		connectedAt := time.Now().UTC()
		t.setConnState(conn, true)

		var unanswered atomic.Int32
		stop, pingDone := make(chan struct{}), make(chan struct{})
		stopClose := context.AfterFunc(ctx, func() { _ = conn.Close() })
		if t.cfg.PingInterval > 0 {
			go t.runPingLoop(ctx, conn, &unanswered, stop, pingDone)
		} else {
			close(pingDone)
		}
		for {
			_, data, readErr := conn.ReadMessage()
			if readErr != nil {
				break
			}
			unanswered.Store(0)
			switch frame := ParseIncomingData(data); frame.Kind {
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
			}
		}
		stopClose()
		close(stop)
		t.dropConn(conn)
		<-pingDone
	}
}

func (t *Transport) runPingLoop(ctx context.Context, conn *websocket.Conn, unanswered *atomic.Int32, stop <-chan struct{}, done chan struct{}) {
	defer close(done)
	ticker := time.NewTicker(t.cfg.PingInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-stop:
			return
		case <-ticker.C:
			t.mu.Lock()
			active := t.running && t.connected && t.conn == conn
			t.mu.Unlock()
			if !active {
				return
			}
			if unanswered.Load() >= 2 {
				t.dropConn(conn)
				return
			}
			unanswered.Add(1)
			if t.writeMessage(conn, websocket.TextMessage, []byte(PingFrameText), time.Now().Add(5*time.Second)) != nil {
				return
			}
		}
	}
}
