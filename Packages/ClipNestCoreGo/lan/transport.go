package lan

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	// TLSPSKIdentity matches Swift LANTLS PSK identity ("clipnest-lan-v1").
	TLSPSKIdentity = "clipnest-lan-v1"
	// TLSPSKCipherSuiteID matches Apple TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (0xCCAC).
	TLSPSKCipherSuiteID uint16 = 0xCCAC

	maxConnections        = 16
	defaultConnectTimeout = 5 * time.Second
)

var (
	// ErrTLSPSKUnsupported is returned when attempting direct LAN peer transport in pure Go
	// without a TLS 1.2 PSK (TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256) connector.
	//
	// Go's standard library crypto/tls does not implement TLS 1.2 PSK cipher suites.
	// Per ClipNest's security contract, LANTransport NEVER falls back to unauthenticated plaintext TCP.
	ErrTLSPSKUnsupported = errors.New("clipnest/lan: pure-Go crypto/tls lacks TLS 1.2 TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256; refusing plaintext TCP fallback")

	ErrNotConnected = errors.New("clipnest/lan: no authenticated LAN peers connected")
)

// State describes the current lifecycle state of LANTransport.
type State string

const (
	StateOff                State = "off"
	StateDiscovering        State = "discovering"
	StateConnected          State = "connected"
	StateUnsupportedTLSPSK  State = "unsupported_tls_psk"
)

// SecureDialer establishes a mutually authenticated TLS 1.2 PSK stream to a peer.
// Implementations MUST authenticate using TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256
// (identity "clipnest-lan-v1", secret creds.PreSharedKey). Plaintext TCP is forbidden.
type SecureDialer interface {
	DialTLSPSK(ctx context.Context, address string, creds crypto.LANSessionCredentials) (net.Conn, error)
}

// SecureListener accepts mutually authenticated TLS 1.2 PSK peer streams.
type SecureListener interface {
	ListenTLSPSK(ctx context.Context, creds crypto.LANSessionCredentials) (net.Listener, error)
}

// TransportConfig configures a ClipNest LANTransport.
type TransportConfig struct {
	DeviceID       string
	Credentials    crypto.LANSessionCredentials
	MaxFrameSize   int
	EnableMDNS     bool
	SecureDialer   SecureDialer
	SecureListener SecureListener
	OnStateChange  func(State)
}

type peerConn struct {
	conn    net.Conn
	writeMu sync.Mutex
	peerKey string
}

// Transport manages LAN mDNS `_clipnest._tcp` discovery and authenticated length-prefixed
// `SyncEnvelope` framing. Without a TLS-PSK SecureDialer/SecureListener, it runs mDNS discovery
// honestly reporting StateUnsupportedTLSPSK and refuses to send or accept plaintext TCP.
type Transport struct {
	deviceID       string
	creds          crypto.LANSessionCredentials
	maxFrameSize   int
	enableMDNS     bool
	secureDialer   SecureDialer
	secureListener SecureListener
	onStateChange  func(State)

	mu        sync.Mutex
	running   bool
	state     State
	listener  net.Listener
	discovery *MDNSDiscovery
	conns     map[string]*peerConn
	cancel    context.CancelFunc
	incoming  chan model.SyncEnvelope
}

// NewTransport creates a LANTransport with the given configuration.
func NewTransport(cfg TransportConfig) *Transport {
	return &Transport{
		deviceID:       cfg.DeviceID,
		creds:          cfg.Credentials,
		maxFrameSize:   effectiveMaxFrameSize(cfg.MaxFrameSize),
		enableMDNS:     cfg.EnableMDNS,
		secureDialer:   cfg.SecureDialer,
		secureListener: cfg.SecureListener,
		onStateChange:  cfg.OnStateChange,
		state:          StateOff,
		conns:          make(map[string]*peerConn),
		incoming:       make(chan model.SyncEnvelope, 64),
	}
}

// Channel returns model.ChannelLAN.
func (t *Transport) Channel() model.SyncChannelKind {
	return model.ChannelLAN
}

// State returns the current LANTransport state.
func (t *Transport) State() State {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.state
}

// IsAvailable reports whether at least one authenticated LAN peer connection is ready.
func (t *Transport) IsAvailable() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.running && len(t.conns) > 0
}

// ReadyConnectionCount returns the number of active authenticated peer connections.
func (t *Transport) ReadyConnectionCount() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	return len(t.conns)
}

// DiscoveredPeers returns peers currently seen on `_clipnest._tcp` matching `lanRoomTag`.
func (t *Transport) DiscoveredPeers() []Peer {
	t.mu.Lock()
	disc := t.discovery
	t.mu.Unlock()
	if disc == nil {
		return nil
	}
	return disc.Peers()
}

// ListeningAddr returns the bound listener address if a SecureListener is active.
func (t *Transport) ListeningAddr() net.Addr {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.listener == nil {
		return nil
	}
	return t.listener.Addr()
}

// Incoming returns the receive-only channel of validated incoming SyncEnvelopes.
func (t *Transport) Incoming() <-chan model.SyncEnvelope {
	return t.incoming
}

// Start begins mDNS discovery and (if a SecureListener is configured) accepts authenticated TLS-PSK peers.
// If no TLS-PSK provider is supplied, Start succeeds in discovery-only mode with StateUnsupportedTLSPSK
// and NEVER opens or dials plaintext TCP connections.
func (t *Transport) Start(ctx context.Context) error {
	t.mu.Lock()
	if t.running {
		t.mu.Unlock()
		return nil
	}
	runCtx, cancel := context.WithCancel(ctx)
	t.running = true
	t.cancel = cancel
	t.mu.Unlock()

	var advertisePort uint16
	if t.secureListener != nil {
		ln, err := t.secureListener.ListenTLSPSK(runCtx, t.creds)
		if err != nil {
			t.Stop()
			return err
		}
		t.mu.Lock()
		t.listener = ln
		t.mu.Unlock()
		if tcpAddr, ok := ln.Addr().(*net.TCPAddr); ok && tcpAddr.Port > 0 {
			advertisePort = uint16(tcpAddr.Port)
		}
		go t.acceptLoop(runCtx, ln)
		t.setState(StateDiscovering)
	} else {
		t.setState(StateUnsupportedTLSPSK)
	}

	if t.enableMDNS {
		disc := NewMDNSDiscovery(t.deviceID, t.creds.RoomTag, advertisePort, func(peer Peer) {
			t.handleDiscoveredPeer(runCtx, peer)
		})
		t.mu.Lock()
		t.discovery = disc
		t.mu.Unlock()
		// Multicast UDP may be unavailable in restricted sandboxes/CI; fail softly on browse.
		_ = disc.Start(runCtx)
	}

	return nil
}

// Stop closes all peer connections, listener, and mDNS discovery cleanly.
func (t *Transport) Stop() {
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return
	}
	t.running = false
	cancel := t.cancel
	ln := t.listener
	disc := t.discovery
	conns := t.conns
	t.cancel = nil
	t.listener = nil
	t.discovery = nil
	t.conns = make(map[string]*peerConn)
	t.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if disc != nil {
		disc.Stop()
	}
	if ln != nil {
		_ = ln.Close()
	}
	for _, pc := range conns {
		_ = pc.conn.Close()
	}
	t.setState(StateOff)
}

// Connect dials a specific peer address using the configured TLS 1.2 PSK SecureDialer.
// Returns ErrTLSPSKUnsupported if no SecureDialer is configured (never falls back to plaintext TCP).
func (t *Transport) Connect(ctx context.Context, address string) error {
	if t.secureDialer == nil {
		return ErrTLSPSKUnsupported
	}
	peerKey := "out:" + strings.TrimSpace(address)
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return ErrNotConnected
	}
	if _, exists := t.conns[peerKey]; exists {
		t.mu.Unlock()
		return nil
	}
	if len(t.conns) >= maxConnections {
		t.mu.Unlock()
		return errors.New("clipnest/lan: maximum peer connections reached")
	}
	t.mu.Unlock()

	dialCtx, cancel := context.WithTimeout(ctx, defaultConnectTimeout)
	defer cancel()
	conn, err := t.secureDialer.DialTLSPSK(dialCtx, address, t.creds)
	if err != nil {
		return err
	}
	t.registerConn(peerKey, conn)
	return nil
}

// Send frames and fans out a SyncEnvelope to all authenticated LAN peers.
func (t *Transport) Send(ctx context.Context, env model.SyncEnvelope) error {
	if !strings.EqualFold(env.RoomID, t.creds.RoomID) {
		return ErrNotConnected
	}
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return ErrNotConnected
	}
	if t.secureDialer == nil && t.secureListener == nil {
		t.mu.Unlock()
		return ErrTLSPSKUnsupported
	}
	peers := make([]*peerConn, 0, len(t.conns))
	for _, pc := range t.conns {
		peers = append(peers, pc)
	}
	t.mu.Unlock()

	if len(peers) == 0 {
		return ErrNotConnected
	}

	var framed []byte
	var delivered int
	var lastErr error
	for _, pc := range peers {
		var wErr error
		if envConn, ok := pc.conn.(EnvelopeConn); ok {
			wErr = envConn.WriteEnvelope(ctx, env, t.maxFrameSize)
		} else {
			if framed == nil {
				var encErr error
				framed, encErr = EncodeEnvelope(env, t.maxFrameSize)
				if encErr != nil {
					return encErr
				}
			}
			pc.writeMu.Lock()
			deadline := time.Now().Add(10 * time.Second)
			if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
				deadline = dl
			}
			_ = pc.conn.SetWriteDeadline(deadline)
			_, wErr = pc.conn.Write(framed)
			_ = pc.conn.SetWriteDeadline(time.Time{})
			pc.writeMu.Unlock()
		}
		if wErr != nil {
			lastErr = wErr
			t.removeConn(pc.peerKey, pc.conn)
		} else {
			delivered++
		}
	}
	if delivered == 0 {
		if lastErr != nil {
			return lastErr
		}
		return ErrNotConnected
	}
	return nil
}

func (t *Transport) handleDiscoveredPeer(ctx context.Context, peer Peer) {
	if t.secureDialer == nil || len(peer.Addrs) == 0 {
		return
	}
	targetPort := peer.Port
	if _, isCNL2 := t.secureDialer.(*CNL2Provider); isCNL2 {
		if peer.V2Port == 0 {
			return
		}
		targetPort = peer.V2Port
	}
	if targetPort == 0 {
		return
	}
	addr := net.JoinHostPort(peer.Addrs[0].String(), fmt.Sprintf("%d", targetPort))
	go func() {
		_ = t.Connect(ctx, addr)
	}()
}

func (t *Transport) acceptLoop(ctx context.Context, ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		peerKey := "in:" + conn.RemoteAddr().String()
		t.mu.Lock()
		running := t.running
		atLimit := len(t.conns) >= maxConnections
		t.mu.Unlock()
		if !running || atLimit || ctx.Err() != nil {
			_ = conn.Close()
			continue
		}
		t.registerConn(peerKey, conn)
	}
}

func (t *Transport) registerConn(peerKey string, conn net.Conn) {
	pc := &peerConn{conn: conn, peerKey: peerKey}
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		_ = conn.Close()
		return
	}
	t.conns[peerKey] = pc
	t.mu.Unlock()
	t.setState(StateConnected)

	go t.readLoop(pc)
}

func (t *Transport) removeConn(peerKey string, conn net.Conn) {
	t.mu.Lock()
	if cur, ok := t.conns[peerKey]; ok && cur.conn == conn {
		delete(t.conns, peerKey)
	}
	remaining := len(t.conns)
	running := t.running
	hasTLS := t.secureListener != nil || t.secureDialer != nil
	t.mu.Unlock()

	_ = conn.Close()
	if !running {
		return
	}
	if remaining == 0 {
		if hasTLS {
			t.setState(StateDiscovering)
		} else {
			t.setState(StateUnsupportedTLSPSK)
		}
	}
}

func (t *Transport) readLoop(pc *peerConn) {
	defer t.removeConn(pc.peerKey, pc.conn)
	envConn, isEnvelopeConn := pc.conn.(EnvelopeConn)
	for {
		var env model.SyncEnvelope
		var err error
		if isEnvelopeConn {
			env, err = envConn.ReadEnvelope(t.maxFrameSize)
		} else {
			env, err = ReadFrame(pc.conn, t.maxFrameSize)
		}
		if err != nil {
			return
		}
		if !strings.EqualFold(env.RoomID, t.creds.RoomID) {
			return
		}
		t.mu.Lock()
		running := t.running
		t.mu.Unlock()
		if !running {
			return
		}
		select {
		case t.incoming <- env:
		default:
			// Drop oldest if consumer stalled to avoid blocking reader indefinitely.
		}
	}
}

func (t *Transport) setState(next State) {
	t.mu.Lock()
	changed := t.state != next
	t.state = next
	cb := t.onStateChange
	t.mu.Unlock()
	if changed && cb != nil {
		cb(next)
	}
}
