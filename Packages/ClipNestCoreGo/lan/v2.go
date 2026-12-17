package lan

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	CNL2Version        byte = 0x02
	CNL2PublicKeyBytes      = 65
	CNL2NonceBytes          = 32
	CNL2MACBytes            = 32
	CNL2HelloBytes          = 4 + 1 + CNL2PublicKeyBytes + CNL2NonceBytes + CNL2MACBytes // 134
	CNL2GCMTagBytes         = 16
	cnl2HandshakeTimeout    = 5 * time.Second
)

var (
	cnl2Magic      = [4]byte{0x43, 0x4E, 0x4C, 0x32}
	cnl2C2SAuth    = []byte("clipnest.lan.v2.c2s")
	cnl2S2CAuth    = []byte("clipnest.lan.v2.s2c")
	cnl2C2SKeyInfo = []byte("clipnest.lan.v2.key.c2s")
	cnl2S2CKeyInfo = []byte("clipnest.lan.v2.key.s2c")
	cnl2C2SIVInfo  = []byte("clipnest.lan.v2.iv.c2s")
	cnl2S2CIVInfo  = []byte("clipnest.lan.v2.iv.s2c")

	ErrCNL2InvalidHello      = errors.New("clipnest/lan: invalid CNL2 hello")
	ErrCNL2AuthFailed        = errors.New("clipnest/lan: CNL2 PSK authentication failed")
	ErrCNL2DecryptionFailed  = errors.New("clipnest/lan: CNL2 record decryption failed")
	ErrCNL2SequenceExhausted = errors.New("clipnest/lan: CNL2 sequence number exhausted")
)

type EnvelopeConn interface {
	net.Conn
	WriteEnvelope(ctx context.Context, env model.SyncEnvelope, maxFrameSize int) error
	ReadEnvelope(maxFrameSize int) (model.SyncEnvelope, error)
}

type CNL2ClientHelloState struct {
	PrivateKey    *ecdh.PrivateKey
	PublicKeyX963 []byte
	ClientNonce   []byte
	WireMessage   []byte
}

type CNL2Session struct {
	sendMu, recvMu               sync.Mutex
	sendAEAD, recvAEAD           cipher.AEAD
	sendNonceBase, recvNonceBase [4]byte
	sendSeq, recvSeq             uint64
}

func MakeCNL2ClientHello(psk []byte) (*CNL2ClientHelloState, error) {
	priv, nonce, err := newEphemeral()
	if err != nil {
		return nil, err
	}
	pub := priv.PublicKey().Bytes()
	if len(pub) != CNL2PublicKeyBytes || pub[0] != 0x04 {
		return nil, ErrCNL2InvalidHello
	}
	mac := cnl2HMAC(psk, cnl2C2SAuth, pub, nonce)
	return &CNL2ClientHelloState{priv, pub, nonce, packCNL2Hello(pub, nonce, mac)}, nil
}

func ProcessCNL2ClientHello(clientHelloWire, psk []byte) ([]byte, *CNL2Session, error) {
	cPub, cNonce, cAuth, err := parseCNL2Hello(clientHelloWire)
	if err != nil {
		return nil, nil, err
	}
	if subtle.ConstantTimeCompare(cAuth, cnl2HMAC(psk, cnl2C2SAuth, cPub, cNonce)) != 1 {
		return nil, nil, ErrCNL2AuthFailed
	}
	peerPub, err := ecdh.P256().NewPublicKey(cPub)
	if err != nil {
		return nil, nil, fmt.Errorf("%w: %v", ErrCNL2InvalidHello, err)
	}
	sPriv, sNonce, err := newEphemeral()
	if err != nil {
		return nil, nil, err
	}
	sPub := sPriv.PublicKey().Bytes()
	transcript := cnl2Transcript(cPub, cNonce, sPub, sNonce)
	shared, err := sPriv.ECDH(peerPub)
	if err != nil {
		return nil, nil, err
	}
	sess, err := deriveCNL2Session(shared, psk, transcript, false)
	if err != nil {
		return nil, nil, err
	}
	return packCNL2Hello(sPub, sNonce, cnl2HMAC(psk, cnl2S2CAuth, transcript)), sess, nil
}

func FinishCNL2ClientHandshake(state *CNL2ClientHelloState, serverHelloWire, psk []byte) (*CNL2Session, error) {
	sPub, sNonce, sAuth, err := parseCNL2Hello(serverHelloWire)
	if err != nil {
		return nil, err
	}
	transcript := cnl2Transcript(state.PublicKeyX963, state.ClientNonce, sPub, sNonce)
	if subtle.ConstantTimeCompare(sAuth, cnl2HMAC(psk, cnl2S2CAuth, transcript)) != 1 {
		return nil, ErrCNL2AuthFailed
	}
	peerPub, err := ecdh.P256().NewPublicKey(sPub)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrCNL2InvalidHello, err)
	}
	shared, err := state.PrivateKey.ECDH(peerPub)
	if err != nil {
		return nil, err
	}
	return deriveCNL2Session(shared, psk, transcript, true)
}

func newEphemeral() (*ecdh.PrivateKey, []byte, error) {
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	nonce := make([]byte, CNL2NonceBytes)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, nil, err
	}
	return priv, nonce, nil
}

func packCNL2Hello(pub, nonce, mac []byte) []byte {
	wire := make([]byte, CNL2HelloBytes)
	copy(wire[0:4], cnl2Magic[:])
	wire[4] = CNL2Version
	copy(wire[5:70], pub)
	copy(wire[70:102], nonce)
	copy(wire[102:134], mac)
	return wire
}

func parseCNL2Hello(wire []byte) (pub, nonce, mac []byte, err error) {
	if len(wire) != CNL2HelloBytes || wire[0] != cnl2Magic[0] || wire[1] != cnl2Magic[1] ||
		wire[2] != cnl2Magic[2] || wire[3] != cnl2Magic[3] || wire[4] != CNL2Version || wire[5] != 0x04 {
		return nil, nil, nil, ErrCNL2InvalidHello
	}
	return wire[5:70], wire[70:102], wire[102:134], nil
}

func cnl2HMAC(key []byte, parts ...[]byte) []byte {
	h := hmac.New(sha256.New, key)
	for _, p := range parts {
		_, _ = h.Write(p)
	}
	return h.Sum(nil)
}

func cnl2Transcript(cPub, cNonce, sPub, sNonce []byte) []byte {
	out := make([]byte, 0, 5+2*(CNL2PublicKeyBytes+CNL2NonceBytes))
	out = append(out, cnl2Magic[:]...)
	out = append(out, CNL2Version)
	out = append(out, cPub...)
	out = append(out, cNonce...)
	out = append(out, sPub...)
	return append(out, sNonce...)
}

func deriveCNL2Session(shared, psk, transcript []byte, isClient bool) (*CNL2Session, error) {
	ikm := append(append(make([]byte, 0, len(shared)+len(psk)), shared...), psk...)
	salt := sha256.Sum256(transcript)
	prk := cnl2HMAC(salt[:], ikm)
	expand := func(info []byte, n int) []byte {
		return cnl2HMAC(prk, info, []byte{1})[:n]
	}
	c2sKey, s2cKey := expand(cnl2C2SKeyInfo, 32), expand(cnl2S2CKeyInfo, 32)
	c2sIV, s2cIV := expand(cnl2C2SIVInfo, 4), expand(cnl2S2CIVInfo, 4)
	if !isClient {
		c2sKey, s2cKey = s2cKey, c2sKey
		c2sIV, s2cIV = s2cIV, c2sIV
	}
	newGCM := func(k []byte) (cipher.AEAD, error) {
		b, err := aes.NewCipher(k)
		if err != nil {
			return nil, err
		}
		return cipher.NewGCM(b)
	}
	sendAEAD, err := newGCM(c2sKey)
	if err != nil {
		return nil, err
	}
	recvAEAD, err := newGCM(s2cKey)
	if err != nil {
		return nil, err
	}
	s := &CNL2Session{sendAEAD: sendAEAD, recvAEAD: recvAEAD}
	copy(s.sendNonceBase[:], c2sIV)
	copy(s.recvNonceBase[:], s2cIV)
	return s, nil
}

func (s *CNL2Session) SealFramedRecord(plaintext []byte, maxFrameSize int) ([]byte, error) {
	if len(plaintext) == 0 || len(plaintext) > effectiveMaxFrameSize(maxFrameSize) {
		return nil, ErrFrameTooLarge
	}
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	if s.sendSeq == math.MaxUint64 {
		return nil, ErrCNL2SequenceExhausted
	}
	seq := s.sendSeq
	s.sendSeq++

	var nonce, aad [12]byte
	copy(nonce[0:4], s.sendNonceBase[:])
	binary.BigEndian.PutUint64(nonce[4:12], seq)
	binary.BigEndian.PutUint64(aad[0:8], seq)
	binary.BigEndian.PutUint32(aad[8:12], uint32(len(plaintext)))

	bodyLen := len(plaintext) + CNL2GCMTagBytes
	frame := make([]byte, HeaderByteCount, HeaderByteCount+bodyLen)
	binary.BigEndian.PutUint32(frame[0:4], uint32(bodyLen))
	return s.sendAEAD.Seal(frame, nonce[:], plaintext, aad[:]), nil
}

func (s *CNL2Session) OpenRecordBody(body []byte, maxFrameSize int) ([]byte, error) {
	if len(body) <= CNL2GCMTagBytes || len(body) > effectiveMaxFrameSize(maxFrameSize)+CNL2GCMTagBytes {
		return nil, ErrFrameTooLarge
	}
	s.recvMu.Lock()
	defer s.recvMu.Unlock()
	if s.recvSeq == math.MaxUint64 {
		return nil, ErrCNL2SequenceExhausted
	}
	seq := s.recvSeq
	s.recvSeq++

	var nonce, aad [12]byte
	copy(nonce[0:4], s.recvNonceBase[:])
	binary.BigEndian.PutUint64(nonce[4:12], seq)
	binary.BigEndian.PutUint64(aad[0:8], seq)
	binary.BigEndian.PutUint32(aad[8:12], uint32(len(body)-CNL2GCMTagBytes))

	plaintext, err := s.recvAEAD.Open(nil, nonce[:], body, aad[:])
	if err != nil {
		return nil, ErrCNL2DecryptionFailed
	}
	return plaintext, nil
}

type CNL2Conn struct {
	net.Conn
	session *CNL2Session
	writeMu sync.Mutex
}

func (c *CNL2Conn) WriteEnvelope(ctx context.Context, env model.SyncEnvelope, maxFrameSize int) error {
	payload, err := json.Marshal(env)
	if err != nil {
		return err
	}
	framed, err := c.session.SealFramedRecord(payload, maxFrameSize)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	dl := time.Now().Add(10 * time.Second)
	if ctxDL, ok := ctx.Deadline(); ok && ctxDL.Before(dl) {
		dl = ctxDL
	}
	_ = c.Conn.SetWriteDeadline(dl)
	_, err = c.Conn.Write(framed)
	_ = c.Conn.SetWriteDeadline(time.Time{})
	return err
}

func (c *CNL2Conn) ReadEnvelope(maxFrameSize int) (model.SyncEnvelope, error) {
	var hdr [HeaderByteCount]byte
	if _, err := io.ReadFull(c.Conn, hdr[:]); err != nil {
		return model.SyncEnvelope{}, err
	}
	n := int(binary.BigEndian.Uint32(hdr[:]))
	if n <= CNL2GCMTagBytes || n > effectiveMaxFrameSize(maxFrameSize)+CNL2GCMTagBytes {
		return model.SyncEnvelope{}, ErrFrameTooLarge
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(c.Conn, body); err != nil {
		return model.SyncEnvelope{}, err
	}
	pt, err := c.session.OpenRecordBody(body, maxFrameSize)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	var env model.SyncEnvelope
	return env, json.Unmarshal(pt, &env)
}

type CNL2Provider struct{ ListenAddress string }

func NewCNL2Provider() *CNL2Provider { return &CNL2Provider{ListenAddress: ":0"} }

func tuneTCP(c net.Conn) {
	if tcp, ok := c.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
		_ = tcp.SetKeepAlive(true)
		_ = tcp.SetKeepAlivePeriod(15 * time.Second)
	}
}

func (p *CNL2Provider) DialTLSPSK(ctx context.Context, address string, creds crypto.LANSessionCredentials) (net.Conn, error) {
	raw, err := (&net.Dialer{}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	tuneTCP(raw)
	dl := time.Now().Add(cnl2HandshakeTimeout)
	if ctxDL, ok := ctx.Deadline(); ok && ctxDL.Before(dl) {
		dl = ctxDL
	}
	_ = raw.SetDeadline(dl)
	state, err := MakeCNL2ClientHello(creds.PreSharedKey)
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	serverHello := make([]byte, CNL2HelloBytes)
	if _, err = raw.Write(state.WireMessage); err == nil {
		_, err = io.ReadFull(raw, serverHello)
	}
	var sess *CNL2Session
	if err == nil {
		sess, err = FinishCNL2ClientHandshake(state, serverHello, creds.PreSharedKey)
	}
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	_ = raw.SetDeadline(time.Time{})
	return &CNL2Conn{Conn: raw, session: sess}, nil
}

func (p *CNL2Provider) ListenTLSPSK(_ context.Context, creds crypto.LANSessionCredentials) (net.Listener, error) {
	addr := p.ListenAddress
	if addr == "" {
		addr = ":0"
	}
	rawLn, err := net.Listen("tcp", addr)
	if err != nil {
		return nil, err
	}
	ln := &cnl2Listener{Listener: rawLn, psk: append([]byte(nil), creds.PreSharedKey...), accepted: make(chan net.Conn, 16), closed: make(chan struct{})}
	go func() {
		for {
			c, err := ln.Listener.Accept()
			if err != nil {
				ln.once.Do(func() { close(ln.closed) })
				return
			}
			go ln.handshakeInbound(c)
		}
	}()
	return ln, nil
}

type cnl2Listener struct {
	net.Listener
	psk      []byte
	accepted chan net.Conn
	closed   chan struct{}
	once     sync.Once
}

func (l *cnl2Listener) handshakeInbound(raw net.Conn) {
	tuneTCP(raw)
	_ = raw.SetDeadline(time.Now().Add(cnl2HandshakeTimeout))
	clientHello := make([]byte, CNL2HelloBytes)
	if _, err := io.ReadFull(raw, clientHello); err != nil {
		_ = raw.Close()
		return
	}
	serverHello, sess, err := ProcessCNL2ClientHello(clientHello, l.psk)
	if err != nil {
		_ = raw.Close()
		return
	}
	if _, err := raw.Write(serverHello); err != nil {
		_ = raw.Close()
		return
	}
	_ = raw.SetDeadline(time.Time{})
	conn := &CNL2Conn{Conn: raw, session: sess}
	select {
	case l.accepted <- conn:
	case <-l.closed:
		_ = conn.Close()
	}
}

func (l *cnl2Listener) Accept() (net.Conn, error) {
	select {
	case c := <-l.accepted:
		return c, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *cnl2Listener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return l.Listener.Close()
}
