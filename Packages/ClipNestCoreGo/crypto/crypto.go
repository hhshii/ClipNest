package crypto

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	MasterKeySize              = 32
	MinimumPassphraseLength    = 8
	PassphrasePBKDF2Iterations = 600_000
	GCMNonceSize               = 12
	GCMTagSize                 = 16
	pbkdf2Salt                 = "clipnest.passphrase.pbkdf2.salt.v2"
)

var (
	ErrInvalidMasterKey           = errors.New("clipnest/crypto: invalid master key (must be 32 bytes)")
	ErrPassphraseTooShort         = errors.New("clipnest/crypto: passphrase too short (minimum 8 characters)")
	ErrEncryptionFailed           = errors.New("clipnest/crypto: encryption failed")
	ErrDecryptionFailed           = errors.New("clipnest/crypto: decryption failed")
	ErrUnsupportedEnvelopeVersion = errors.New("clipnest/crypto: unsupported envelope version")
	ErrReadOnlyKeyProvider        = errors.New("clipnest/crypto: key provider is read-only")
)

type (
	KeyProvider        interface{ LoadOrCreateMasterKey() ([]byte, error) }
	MutableKeyProvider interface {
		KeyProvider
		ReplaceMasterKey(raw []byte) error
	}
	InMemoryKeyProvider struct {
		mu  sync.RWMutex
		key []byte
	}
	FileKeyProvider struct {
		mu       sync.Mutex
		path     string
		cached   []byte
		lastStat os.FileInfo
	}
	SessionCredentials    struct{ RoomID, RoomAuthToken string }
	LANSessionCredentials struct {
		RoomID, RoomTag string
		PreSharedKey    []byte
	}
	TransportCredentials struct {
		RoomID, RoomAuthToken string
		LAN                   LANSessionCredentials
	}
	derivedKeySet struct {
		masterKey                                          [MasterKeySize]byte
		encKey, blobKey, lanPSK                            []byte
		encGCM, blobGCM                                    cipher.AEAD
		roomAuthToken, roomID, roomFingerprint, lanRoomTag string
	}
	E2EECrypto struct {
		provider KeyProvider
		cacheMu  sync.RWMutex
		cache    *derivedKeySet
	}
)

func GenerateMasterKey() ([]byte, error) {
	key := make([]byte, MasterKeySize)
	if _, err := io.ReadFull(rand.Reader, key); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return key, nil
}

func NewInMemoryKeyProvider(rawKey []byte) (*InMemoryKeyProvider, error) {
	if rawKey == nil {
		gen, err := GenerateMasterKey()
		return &InMemoryKeyProvider{key: gen}, err
	}
	if len(rawKey) != MasterKeySize {
		return nil, ErrInvalidMasterKey
	}
	return &InMemoryKeyProvider{key: bytes.Clone(rawKey)}, nil
}

func (p *InMemoryKeyProvider) LoadOrCreateMasterKey() ([]byte, error) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if len(p.key) != MasterKeySize {
		return nil, ErrInvalidMasterKey
	}
	return bytes.Clone(p.key), nil
}

func (p *InMemoryKeyProvider) ReplaceMasterKey(raw []byte) error {
	if len(raw) != MasterKeySize {
		return ErrInvalidMasterKey
	}
	p.mu.Lock()
	p.key = bytes.Clone(raw)
	p.mu.Unlock()
	return nil
}

func NewFileKeyProvider(path string) *FileKeyProvider { return &FileKeyProvider{path: path} }

func (p *FileKeyProvider) LoadOrCreateMasterKey() ([]byte, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if info, err := os.Stat(p.path); err == nil {
		if len(p.cached) == MasterKeySize && model.SameFileStat(p.lastStat, info) {
			return bytes.Clone(p.cached), nil
		}
		data, err := os.ReadFile(p.path)
		if err != nil {
			return nil, err
		}
		raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(data)))
		if err != nil || len(raw) != MasterKeySize {
			return nil, ErrInvalidMasterKey
		}
		p.cached, p.lastStat = bytes.Clone(raw), info
		return raw, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	gen, err := GenerateMasterKey()
	if err != nil {
		return nil, err
	}
	return gen, p.writeLocked(gen)
}

func (p *FileKeyProvider) ReplaceMasterKey(raw []byte) error {
	if len(raw) != MasterKeySize {
		return ErrInvalidMasterKey
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.writeLocked(raw)
}

func (p *FileKeyProvider) writeLocked(raw []byte) error {
	if err := model.WriteFileAtomic(p.path, []byte(base64.StdEncoding.EncodeToString(raw)+"\n"), 0o600); err != nil {
		return err
	}
	p.cached = bytes.Clone(raw)
	p.lastStat, _ = os.Stat(p.path)
	return nil
}

func New(provider KeyProvider) *E2EECrypto { return &E2EECrypto{provider: provider} }

func DeriveMasterKeyFromPassphrase(passphrase string, iterations int) ([]byte, error) {
	normalized := strings.TrimSpace(passphrase)
	if normalized == "" {
		return nil, ErrInvalidMasterKey
	}
	derived, err := pbkdf2.Key(sha256.New, normalized, []byte(pbkdf2Salt), model.If(iterations <= 0, PassphrasePBKDF2Iterations, iterations), MasterKeySize)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return derived, nil
}

func (c *E2EECrypto) ExportMasterKeyBase64() (string, error) {
	key, err := c.loadMasterKey()
	return base64.StdEncoding.EncodeToString(key), err
}

func (c *E2EECrypto) ExportSyncKey() (string, error) {
	b64, err := c.ExportMasterKeyBase64()
	return model.If(err == nil, model.SyncKeyPrefix+b64, ""), err
}

func (c *E2EECrypto) ImportMasterKeyBase64(input string) error {
	cleaned := strings.TrimSpace(input)
	if n := len(model.SyncKeyPrefix); len(cleaned) >= n && strings.EqualFold(cleaned[:n], model.SyncKeyPrefix) {
		cleaned = strings.TrimSpace(cleaned[n:])
	}
	raw, err := base64.StdEncoding.DecodeString(cleaned)
	if err != nil || len(raw) != MasterKeySize {
		return ErrInvalidMasterKey
	}
	return c.replaceKey(raw)
}

func (c *E2EECrypto) ApplyPassphrase(passphrase string) error {
	trimmed := strings.TrimSpace(passphrase)
	if utf8.RuneCountInString(trimmed) < MinimumPassphraseLength {
		return ErrPassphraseTooShort
	}
	if _, ok := c.provider.(MutableKeyProvider); !ok {
		return ErrReadOnlyKeyProvider
	}
	derived, err := DeriveMasterKeyFromPassphrase(trimmed, PassphrasePBKDF2Iterations)
	if err != nil {
		return err
	}
	return c.replaceKey(derived)
}

func (c *E2EECrypto) replaceKey(raw []byte) error {
	mutable, ok := c.provider.(MutableKeyProvider)
	if !ok {
		return ErrReadOnlyKeyProvider
	}
	if err := mutable.ReplaceMasterKey(raw); err != nil {
		return err
	}
	c.cacheMu.Lock()
	c.cache = nil
	c.cacheMu.Unlock()
	return nil
}

func withDerived[T any](c *E2EECrypto, fn func(*derivedKeySet) (T, error)) (T, error) {
	d, err := c.derived()
	if err != nil {
		var zero T
		return zero, err
	}
	return fn(d)
}

func derivedField[T any](c *E2EECrypto, pick func(*derivedKeySet) T) (T, error) {
	return withDerived(c, func(d *derivedKeySet) (T, error) { return pick(d), nil })
}

func (c *E2EECrypto) DeriveEncryptionKey() ([]byte, error) {
	return derivedField(c, func(d *derivedKeySet) []byte { return bytes.Clone(d.encKey) })
}
func (c *E2EECrypto) DeriveBlobKey() ([]byte, error) {
	return derivedField(c, func(d *derivedKeySet) []byte { return bytes.Clone(d.blobKey) })
}
func (c *E2EECrypto) DeriveRoomAuthToken() (string, error) {
	return derivedField(c, func(d *derivedKeySet) string { return d.roomAuthToken })
}
func (c *E2EECrypto) DeriveRoomID() (string, error) {
	return derivedField(c, func(d *derivedKeySet) string { return d.roomID })
}
func (c *E2EECrypto) LANRoomTag() (string, error) {
	return derivedField(c, func(d *derivedKeySet) string { return d.lanRoomTag })
}
func (c *E2EECrypto) SessionCredentials() (SessionCredentials, error) {
	return derivedField(c, func(d *derivedKeySet) SessionCredentials { return SessionCredentials{d.roomID, d.roomAuthToken} })
}
func (c *E2EECrypto) TransportCredentials() (TransportCredentials, error) {
	return derivedField(c, func(d *derivedKeySet) TransportCredentials {
		return TransportCredentials{d.roomID, d.roomAuthToken, LANSessionCredentials{d.roomID, d.lanRoomTag, bytes.Clone(d.lanPSK)}}
	})
}
func (c *E2EECrypto) RoomFingerprint() string {
	if d, err := c.derived(); err == nil && len(d.roomFingerprint) >= 8 {
		return d.roomFingerprint
	}
	return "KEY-ERR"
}

func DeriveRoomIDFromAuthToken(authToken string) string {
	sum := sha256.Sum256([]byte(strings.ToLower(strings.TrimSpace(authToken))))
	return hex.EncodeToString(sum[:24])
}

func BlobAAD(roomID, blobID string) []byte {
	return []byte("clipnest.blob:" + strings.ToLower(roomID) + ":" + strings.ToLower(blobID))
}

func (c *E2EECrypto) Seal(item model.ClipItem, senderDeviceID string) (model.SyncEnvelope, error) {
	return withDerived(c, func(d *derivedKeySet) (model.SyncEnvelope, error) {
		pt, err := json.Marshal(item)
		if err != nil {
			return model.SyncEnvelope{}, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
		}
		ct, err := sealRandomNonce(d.encGCM, pt, nil)
		return model.SyncEnvelope{
			Version: model.CurrentEnvelopeVersion, MessageID: model.NewUUID(),
			RoomID: d.roomID, SenderDeviceID: senderDeviceID, SentAt: model.NowTimestamp(), Ciphertext: ct,
		}, err
	})
}

func (c *E2EECrypto) Open(envelope model.SyncEnvelope) (model.ClipItem, error) {
	if envelope.Version != model.CurrentEnvelopeVersion {
		return model.ClipItem{}, fmt.Errorf("%w: %d", ErrUnsupportedEnvelopeVersion, envelope.Version)
	}
	return withDerived(c, func(d *derivedKeySet) (model.ClipItem, error) {
		pt, err := openGCM(d.encGCM, envelope.Ciphertext, nil)
		var item model.ClipItem
		if err != nil || json.Unmarshal(pt, &item) != nil {
			return model.ClipItem{}, ErrDecryptionFailed
		}
		return item, nil
	})
}

func (c *E2EECrypto) SealBlob(plaintext, aad []byte) ([]byte, error) {
	return withDerived(c, func(d *derivedKeySet) ([]byte, error) { return sealRandomNonce(d.blobGCM, plaintext, aad) })
}

func (c *E2EECrypto) OpenBlob(ciphertext, aad []byte) ([]byte, error) {
	return withDerived(c, func(d *derivedKeySet) ([]byte, error) { return openGCM(d.blobGCM, ciphertext, aad) })
}

func (c *E2EECrypto) loadMasterKey() ([]byte, error) {
	if c == nil || c.provider == nil {
		return nil, ErrInvalidMasterKey
	}
	key, err := c.provider.LoadOrCreateMasterKey()
	if err != nil {
		return nil, err
	}
	if len(key) != MasterKeySize {
		return nil, ErrInvalidMasterKey
	}
	return key, nil
}

func (c *E2EECrypto) derived() (*derivedKeySet, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return nil, err
	}
	c.cacheMu.RLock()
	if cached := c.cache; cached != nil && bytes.Equal(cached.masterKey[:], masterKey) {
		c.cacheMu.RUnlock()
		return cached, nil
	}
	c.cacheMu.RUnlock()
	d, err := buildDerivedKeySet(masterKey)
	if err == nil {
		c.cacheMu.Lock()
		c.cache = d
		c.cacheMu.Unlock()
	}
	return d, err
}

func buildDerivedKeySet(masterKey []byte) (*derivedKeySet, error) {
	var err error
	derive := func(salt, info string, n int) (out []byte) {
		if err == nil {
			out, err = hkdf.Key(sha256.New, masterKey, []byte(salt), info, n)
		}
		return out
	}
	encKey := derive("clipnest.e2ee.salt.v1", "clipnest.aesgcm.v1", 32)
	blobKey := derive("clipnest.blob.salt.v1", "clipnest.blob.aes256gcm", 32)
	authRaw := derive("clipnest.room.auth.salt.v1", "clipnest.room.auth", 32)
	tagRaw := derive("clipnest.lan.tag.salt.v1", "clipnest.lan.tag", 6)
	lanPSK := derive("clipnest.lan.tls-psk.salt.v1", "clipnest.lan.tls-psk.v1", 32)
	var encGCM, blobGCM cipher.AEAD
	if err == nil {
		encGCM, err = newAESGCM(encKey)
	}
	if err == nil {
		blobGCM, err = newAESGCM(blobKey)
	}
	if err != nil {
		return nil, err
	}
	authToken := hex.EncodeToString(authRaw)
	roomID := DeriveRoomIDFromAuthToken(authToken)
	d := &derivedKeySet{
		encKey: encKey, blobKey: blobKey, lanPSK: lanPSK, encGCM: encGCM, blobGCM: blobGCM,
		roomAuthToken: authToken, roomID: roomID, roomFingerprint: strings.ToUpper(roomID[:8]), lanRoomTag: hex.EncodeToString(tagRaw),
	}
	copy(d.masterKey[:], masterKey)
	return d, nil
}

func newAESGCM(key []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(key)
	if err == nil {
		var gcm cipher.AEAD
		if gcm, err = cipher.NewGCM(b); err == nil {
			return gcm, nil
		}
	}
	return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
}

func sealRandomNonce(gcm cipher.AEAD, plaintext, aad []byte) ([]byte, error) {
	nonce := make([]byte, GCMNonceSize)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return sealGCM(gcm, nonce, plaintext, aad), nil
}

func sealGCM(gcm cipher.AEAD, nonce, plaintext, aad []byte) []byte {
	out := append(make([]byte, 0, GCMNonceSize+len(plaintext)+gcm.Overhead()), nonce...)
	return gcm.Seal(out, nonce, plaintext, model.If(len(aad) == 0, nil, aad))
}

func sealCombinedWithNonce(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if len(nonce) != GCMNonceSize {
		return nil, ErrEncryptionFailed
	}
	gcm, err := newAESGCM(key)
	if err != nil {
		return nil, err
	}
	return sealGCM(gcm, nonce, plaintext, aad), nil
}

func openGCM(gcm cipher.AEAD, combined, aad []byte) ([]byte, error) {
	if len(combined) < GCMNonceSize+GCMTagSize {
		return nil, ErrDecryptionFailed
	}
	pt, err := gcm.Open(nil, combined[:GCMNonceSize], combined[GCMNonceSize:], model.If(len(aad) == 0, nil, aad))
	if err != nil {
		return nil, ErrDecryptionFailed
	}
	return pt, nil
}
