package lan

import (
	"bytes"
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
	"slices"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	CNL2Version          byte = 0x02
	CNL2PublicKeyBytes        = 65
	CNL2NonceBytes            = 32
	CNL2MACBytes              = 32
	CNL2HelloBytes            = 4 + 1 + CNL2PublicKeyBytes + CNL2NonceBytes + CNL2MACBytes
	CNL2GCMTagBytes           = 16
	cnl2HandshakeTimeout      = 5 * time.Second
)

var (
	cnl2Prefix     = []byte{0x43, 0x4E, 0x4C, 0x32, CNL2Version}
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

type (
	EnvelopeConn interface {
		net.Conn
		WriteEnvelope(ctx context.Context, env model.SyncEnvelope, maxFrameSize int) error
		ReadEnvelope(maxFrameSize int) (model.SyncEnvelope, error)
	}
	CNL2ClientHelloState struct {
		PrivateKey                              *ecdh.PrivateKey
		PublicKeyX963, ClientNonce, WireMessage []byte
	}
	CNL2Session struct {
		sendMu, recvMu               sync.Mutex
		sendAEAD, recvAEAD           cipher.AEAD
		sendNonceBase, recvNonceBase [4]byte
		sendSeq, recvSeq             uint64
	}
	CNL2Conn struct {
		net.Conn
		session *CNL2Session
		writeMu sync.Mutex
	}
	CNL2Provider struct{ ListenAddress string }
	cnl2Listener struct {
		net.Listener
		psk      []byte
		accepted chan net.Conn
		closed   chan struct{}
		once     sync.Once
	}
)

func MakeCNL2ClientHello(psk []byte) (*CNL2ClientHelloState, error) {
	priv, nonce, err := newEphemeral()
	if err != nil {
		return nil, err
	}
	pub := priv.PublicKey().Bytes()
	if len(pub) != CNL2PublicKeyBytes || pub[0] != 0x04 {
		return nil, ErrCNL2InvalidHello
	}
	wire := slices.Concat(cnl2Prefix, pub, nonce, cnl2HMAC(psk, cnl2C2SAuth, pub, nonce))
	return &CNL2ClientHelloState{priv, pub, nonce, wire}, nil
}

func ProcessCNL2ClientHello(clientHelloWire, psk []byte) ([]byte, *CNL2Session, error) {
	cPub, cNonce, cAuth, err := parseCNL2Hello(clientHelloWire)
	if err != nil {
		return nil, nil, err
	}
	if subtle.ConstantTimeCompare(cAuth, cnl2HMAC(psk, cnl2C2SAuth, cPub, cNonce)) != 1 {
		return nil, nil, ErrCNL2AuthFailed
	}
	sPriv, sNonce, err := newEphemeral()
	if err != nil {
		return nil, nil, err
	}
	sPub := sPriv.PublicKey().Bytes()
	transcript := slices.Concat(cnl2Prefix, cPub, cNonce, sPub, sNonce)
	sess, err := finishECDH(sPriv, cPub, psk, transcript, false)
	if err != nil {
		return nil, nil, err
	}
	return slices.Concat(cnl2Prefix, sPub, sNonce, cnl2HMAC(psk, cnl2S2CAuth, transcript)), sess, nil
}

func FinishCNL2ClientHandshake(state *CNL2ClientHelloState, serverHelloWire, psk []byte) (*CNL2Session, error) {
	sPub, sNonce, sAuth, err := parseCNL2Hello(serverHelloWire)
	if err != nil {
		return nil, err
	}
	transcript := slices.Concat(cnl2Prefix, state.PublicKeyX963, state.ClientNonce, sPub, sNonce)
	if subtle.ConstantTimeCompare(sAuth, cnl2HMAC(psk, cnl2S2CAuth, transcript)) != 1 {
		return nil, ErrCNL2AuthFailed
	}
	return finishECDH(state.PrivateKey, sPub, psk, transcript, true)
}

func finishECDH(priv *ecdh.PrivateKey, peerPubBytes, psk, transcript []byte, isClient bool) (*CNL2Session, error) {
	peerPub, err := ecdh.P256().NewPublicKey(peerPubBytes)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrCNL2InvalidHello, err)
	}
	shared, err := priv.ECDH(peerPub)
	if err != nil {
		return nil, err
	}
	salt := sha256.Sum256(transcript)
	prk := cnl2HMAC(salt[:], slices.Concat(shared, psk))
	expand := func(info []byte, n int) []byte { return cnl2HMAC(prk, info, []byte{1})[:n] }
	sendKey, recvKey := expand(cnl2C2SKeyInfo, 32), expand(cnl2S2CKeyInfo, 32)
	sendIV, recvIV := expand(cnl2C2SIVInfo, 4), expand(cnl2S2CIVInfo, 4)
	if !isClient {
		sendKey, recvKey, sendIV, recvIV = recvKey, sendKey, recvIV, sendIV
	}
	newGCM := func(k []byte) (cipher.AEAD, error) {
		b, err := aes.NewCipher(k)
		if err != nil {
			return nil, err
		}
		return cipher.NewGCM(b)
	}
	sendAEAD, err := newGCM(sendKey)
	if err != nil {
		return nil, err
	}
	recvAEAD, err := newGCM(recvKey)
	if err != nil {
		return nil, err
	}
	s := &CNL2Session{sendAEAD: sendAEAD, recvAEAD: recvAEAD}
	copy(s.sendNonceBase[:], sendIV)
	copy(s.recvNonceBase[:], recvIV)
	return s, nil
}

func newEphemeral() (*ecdh.PrivateKey, []byte, error) {
	priv, err := ecdh.P256().GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	nonce := make([]byte, CNL2NonceBytes)
	_, err = io.ReadFull(rand.Reader, nonce)
	return priv, nonce, err
}

func parseCNL2Hello(wire []byte) (pub, nonce, mac []byte, err error) {
	if len(wire) != CNL2HelloBytes || !bytes.Equal(wire[:5], cnl2Prefix) || wire[5] != 0x04 {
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

func nextNonceAAD(seq *uint64, base [4]byte, ptLen int) (nonce, aad [12]byte, err error) {
	if *seq == math.MaxUint64 {
		return nonce, aad, ErrCNL2SequenceExhausted
	}
	s := *seq
	*seq++
	copy(nonce[0:4], base[:])
	binary.BigEndian.PutUint64(nonce[4:12], s)
	binary.BigEndian.PutUint64(aad[0:8], s)
	binary.BigEndian.PutUint32(aad[8:12], uint32(ptLen))
	return nonce, aad, nil
}

func (s *CNL2Session) SealFramedRecord(plaintext []byte, maxFrameSize int) ([]byte, error) {
	if len(plaintext) == 0 || len(plaintext) > effectiveMaxFrameSize(maxFrameSize) {
		return nil, ErrFrameTooLarge
	}
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	nonce, aad, err := nextNonceAAD(&s.sendSeq, s.sendNonceBase, len(plaintext))
	if err != nil {
		return nil, err
	}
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
	nonce, aad, err := nextNonceAAD(&s.recvSeq, s.recvNonceBase, len(body)-CNL2GCMTagBytes)
	if err != nil {
		return nil, err
	}
	pt, err := s.recvAEAD.Open(nil, nonce[:], body, aad[:])
	if err != nil {
		return nil, ErrCNL2DecryptionFailed
	}
	return pt, nil
}

func (c *CNL2Conn) WriteEnvelope(ctx context.Context, env model.SyncEnvelope, maxFrameSize int) error {
	payload, err := json.Marshal(env)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	framed, err := c.session.SealFramedRecord(payload, maxFrameSize)
	if err != nil {
		return err
	}
	_ = c.Conn.SetWriteDeadline(writeDeadline(ctx, 10*time.Second))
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

func NewCNL2Provider() *CNL2Provider { return &CNL2Provider{ListenAddress: ":0"} }

func wrapCNL2Conn(raw net.Conn, deadline time.Time, handshake func() (*CNL2Session, error)) (*CNL2Conn, error) {
	if tcp, ok := raw.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
		_ = tcp.SetKeepAlive(true)
		_ = tcp.SetKeepAlivePeriod(15 * time.Second)
	}
	_ = raw.SetDeadline(deadline)
	sess, err := handshake()
	if err != nil {
		_ = raw.Close()
		return nil, err
	}
	_ = raw.SetDeadline(time.Time{})
	return &CNL2Conn{Conn: raw, session: sess}, nil
}

func (p *CNL2Provider) DialTLSPSK(ctx context.Context, address string, creds crypto.LANSessionCredentials) (net.Conn, error) {
	raw, err := (&net.Dialer{}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	return wrapCNL2Conn(raw, writeDeadline(ctx, cnl2HandshakeTimeout), func() (*CNL2Session, error) {
		state, err := MakeCNL2ClientHello(creds.PreSharedKey)
		if err != nil {
			return nil, err
		}
		if _, err := raw.Write(state.WireMessage); err != nil {
			return nil, err
		}
		serverHello := make([]byte, CNL2HelloBytes)
		if _, err := io.ReadFull(raw, serverHello); err != nil {
			return nil, err
		}
		return FinishCNL2ClientHandshake(state, serverHello, creds.PreSharedKey)
	})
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
	ln := &cnl2Listener{Listener: rawLn, psk: bytes.Clone(creds.PreSharedKey), accepted: make(chan net.Conn, 16), closed: make(chan struct{})}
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

func (l *cnl2Listener) handshakeInbound(raw net.Conn) {
	conn, err := wrapCNL2Conn(raw, time.Now().Add(cnl2HandshakeTimeout), func() (*CNL2Session, error) {
		clientHello := make([]byte, CNL2HelloBytes)
		if _, err := io.ReadFull(raw, clientHello); err != nil {
			return nil, err
		}
		serverHello, sess, err := ProcessCNL2ClientHello(clientHello, l.psk)
		if err != nil {
			return nil, err
		}
		_, err = raw.Write(serverHello)
		return sess, err
	})
	if err != nil {
		return
	}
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
