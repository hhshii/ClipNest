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
	TLSPSKIdentity               = "clipnest-lan-v1"
	TLSPSKCipherSuiteID   uint16 = 0xCCAC
	maxConnections               = 16
	defaultConnectTimeout        = 5 * time.Second
)

var (
	ErrTLSPSKUnsupported = errors.New("clipnest/lan: pure-Go crypto/tls lacks TLS 1.2 TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256; refusing plaintext TCP fallback")
	ErrNotConnected      = errors.New("clipnest/lan: no authenticated LAN peers connected")
)

type State string

const (
	StateOff               State = "off"
	StateDiscovering       State = "discovering"
	StateConnected         State = "connected"
	StateUnsupportedTLSPSK State = "unsupported_tls_psk"
)

type (
	SecureDialer interface {
		DialTLSPSK(ctx context.Context, address string, creds crypto.LANSessionCredentials) (net.Conn, error)
	}
	SecureListener interface {
		ListenTLSPSK(ctx context.Context, creds crypto.LANSessionCredentials) (net.Listener, error)
	}
	TransportConfig struct {
		DeviceID       string
		Credentials    crypto.LANSessionCredentials
		MaxFrameSize   int
		EnableMDNS     bool
		SecureDialer   SecureDialer
		SecureListener SecureListener
		OnStateChange  func(State)
	}
	peerConn struct {
		conn    net.Conn
		writeMu sync.Mutex
		peerKey string
	}
	Transport struct {
		cfg       TransportConfig
		mu        sync.Mutex
		running   bool
		state     State
		listener  net.Listener
		discovery *MDNSDiscovery
		conns     map[string]*peerConn
		cancel    context.CancelFunc
		incoming  chan model.SyncEnvelope
	}
)

func NewTransport(cfg TransportConfig) *Transport {
	cfg.MaxFrameSize = effectiveMaxFrameSize(cfg.MaxFrameSize)
	return &Transport{cfg: cfg, state: StateOff, conns: map[string]*peerConn{}, incoming: make(chan model.SyncEnvelope, 64)}
}

func (t *Transport) Channel() model.SyncChannelKind      { return model.ChannelLAN }
func (t *Transport) Incoming() <-chan model.SyncEnvelope { return t.incoming }
func (t *Transport) State() State                        { t.mu.Lock(); defer t.mu.Unlock(); return t.state }
func (t *Transport) ReadyConnectionCount() int           { t.mu.Lock(); defer t.mu.Unlock(); return len(t.conns) }
func (t *Transport) IsAvailable() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.running && len(t.conns) > 0
}
func (t *Transport) DiscoveredPeers() []Peer {
	t.mu.Lock()
	disc := t.discovery
	t.mu.Unlock()
	if disc == nil {
		return nil
	}
	return disc.Peers()
}
func (t *Transport) ListeningAddr() net.Addr {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.listener == nil {
		return nil
	}
	return t.listener.Addr()
}

func (t *Transport) Start(ctx context.Context) error {
	t.mu.Lock()
	if t.running {
		t.mu.Unlock()
		return nil
	}
	runCtx, cancel := context.WithCancel(ctx)
	t.running, t.cancel = true, cancel
	t.mu.Unlock()

	var advertisePort uint16
	if t.cfg.SecureListener != nil {
		ln, err := t.cfg.SecureListener.ListenTLSPSK(runCtx, t.cfg.Credentials)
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
	if t.cfg.EnableMDNS {
		disc := NewMDNSDiscovery(t.cfg.DeviceID, t.cfg.Credentials.RoomTag, advertisePort, func(p Peer) { t.handleDiscoveredPeer(runCtx, p) })
		t.mu.Lock()
		t.discovery = disc
		t.mu.Unlock()
		_ = disc.Start(runCtx)
	}
	return nil
}

func (t *Transport) Stop() {
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return
	}
	t.running = false
	cancel, ln, disc, conns := t.cancel, t.listener, t.discovery, t.conns
	t.cancel, t.listener, t.discovery, t.conns = nil, nil, nil, map[string]*peerConn{}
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

func (t *Transport) Connect(ctx context.Context, address string) error {
	if t.cfg.SecureDialer == nil {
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
	conn, err := t.cfg.SecureDialer.DialTLSPSK(dialCtx, address, t.cfg.Credentials)
	if err != nil {
		return err
	}
	t.registerConn(peerKey, conn)
	return nil
}

func (t *Transport) Send(ctx context.Context, env model.SyncEnvelope) error {
	if !strings.EqualFold(env.RoomID, t.cfg.Credentials.RoomID) {
		return ErrNotConnected
	}
	t.mu.Lock()
	if !t.running {
		t.mu.Unlock()
		return ErrNotConnected
	}
	if t.cfg.SecureDialer == nil && t.cfg.SecureListener == nil {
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
			wErr = envConn.WriteEnvelope(ctx, env, t.cfg.MaxFrameSize)
		} else {
			if framed == nil {
				if framed, wErr = EncodeEnvelope(env, t.cfg.MaxFrameSize); wErr != nil {
					return wErr
				}
			}
			pc.writeMu.Lock()
			_ = pc.conn.SetWriteDeadline(writeDeadline(ctx, 10*time.Second))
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

func writeDeadline(ctx context.Context, d time.Duration) time.Time {
	dl := time.Now().Add(d)
	if ctxDL, ok := ctx.Deadline(); ok && ctxDL.Before(dl) {
		return ctxDL
	}
	return dl
}

func (t *Transport) handleDiscoveredPeer(ctx context.Context, peer Peer) {
	if t.cfg.SecureDialer == nil || len(peer.Addrs) == 0 {
		return
	}
	port := peer.Port
	if _, isCNL2 := t.cfg.SecureDialer.(*CNL2Provider); isCNL2 {
		port = peer.V2Port
	}
	if port != 0 {
		addr := net.JoinHostPort(peer.Addrs[0].String(), fmt.Sprintf("%d", port))
		go func() { _ = t.Connect(ctx, addr) }()
	}
}

func (t *Transport) acceptLoop(ctx context.Context, ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		t.mu.Lock()
		ok := t.running && len(t.conns) < maxConnections && ctx.Err() == nil
		t.mu.Unlock()
		if !ok {
			_ = conn.Close()
			continue
		}
		t.registerConn("in:"+conn.RemoteAddr().String(), conn)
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
	remaining, running := len(t.conns), t.running
	t.mu.Unlock()
	_ = conn.Close()
	if running && remaining == 0 {
		if t.cfg.SecureListener != nil || t.cfg.SecureDialer != nil {
			t.setState(StateDiscovering)
		} else {
			t.setState(StateUnsupportedTLSPSK)
		}
	}
}

func (t *Transport) readLoop(pc *peerConn) {
	defer t.removeConn(pc.peerKey, pc.conn)
	envConn, isEnvConn := pc.conn.(EnvelopeConn)
	for {
		var env model.SyncEnvelope
		var err error
		if isEnvConn {
			env, err = envConn.ReadEnvelope(t.cfg.MaxFrameSize)
		} else {
			env, err = ReadFrame(pc.conn, t.cfg.MaxFrameSize)
		}
		if err != nil || !strings.EqualFold(env.RoomID, t.cfg.Credentials.RoomID) {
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
			select {
			case <-t.incoming:
			default:
			}
			select {
			case t.incoming <- env:
			default:
			}
		}
	}
}

func (t *Transport) setState(next State) {
	t.mu.Lock()
	changed := t.state != next
	t.state = next
	t.mu.Unlock()
	if changed && t.cfg.OnStateChange != nil {
		t.cfg.OnStateChange(next)
	}
}
