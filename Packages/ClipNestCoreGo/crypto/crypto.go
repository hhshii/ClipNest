package crypto

import (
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
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/hhshii/clip-nest/Packages/ClipNestCoreGo/model"
)

const (
	// MasterKeySize is the 256-bit master key byte length.
	MasterKeySize = 32
	// MinimumPassphraseLength matches Swift E2EECrypto.minimumPassphraseLength.
	MinimumPassphraseLength = 8
	// PassphrasePBKDF2Iterations matches Swift E2EECrypto.passphrasePBKDF2Iterations.
	PassphrasePBKDF2Iterations = 600_000
	// GCMNonceSize is the 96-bit AES-GCM nonce length used by Apple CryptoKit.
	GCMNonceSize = 12
	// GCMTagSize is the 128-bit AES-GCM authentication tag length.
	GCMTagSize = 16

	pbkdf2Salt      = "clipnest.passphrase.pbkdf2.salt.v2"
	encKeySalt      = "clipnest.e2ee.salt.v1"
	encKeyInfo      = "clipnest.aesgcm.v1"
	blobKeySalt     = "clipnest.blob.salt.v1"
	blobKeyInfo     = "clipnest.blob.aes256gcm"
	roomAuthSalt    = "clipnest.room.auth.salt.v1"
	roomAuthInfo    = "clipnest.room.auth"
	lanTagSalt      = "clipnest.lan.tag.salt.v1"
	lanTagInfo      = "clipnest.lan.tag"
	lanPSKSalt      = "clipnest.lan.tls-psk.salt.v1"
	lanPSKInfo      = "clipnest.lan.tls-psk.v1"
	lanRoomTagBytes = 6
)

var (
	ErrInvalidMasterKey           = errors.New("clipnest/crypto: invalid master key (must be 32 bytes)")
	ErrPassphraseTooShort         = errors.New("clipnest/crypto: passphrase too short (minimum 8 characters)")
	ErrEncryptionFailed           = errors.New("clipnest/crypto: encryption failed")
	ErrDecryptionFailed           = errors.New("clipnest/crypto: decryption failed")
	ErrUnsupportedEnvelopeVersion = errors.New("clipnest/crypto: unsupported envelope version")
	ErrReadOnlyKeyProvider        = errors.New("clipnest/crypto: key provider is read-only")
)

// KeyProvider loads or creates the 32-byte master key.
type KeyProvider interface {
	LoadOrCreateMasterKey() ([]byte, error)
}

// MutableKeyProvider extends KeyProvider with master key replacement.
type MutableKeyProvider interface {
	KeyProvider
	ReplaceMasterKey(raw []byte) error
}

// GenerateMasterKey generates a cryptographically random 32-byte master key.
func GenerateMasterKey() ([]byte, error) {
	key := make([]byte, MasterKeySize)
	if _, err := io.ReadFull(rand.Reader, key); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return key, nil
}

// InMemoryKeyProvider stores a 32-byte master key safely in memory.
type InMemoryKeyProvider struct {
	mu  sync.RWMutex
	key []byte
}

// NewInMemoryKeyProvider creates an InMemoryKeyProvider.
// If rawKey is nil, a fresh random 256-bit key is generated.
func NewInMemoryKeyProvider(rawKey []byte) (*InMemoryKeyProvider, error) {
	if rawKey == nil {
		gen, err := GenerateMasterKey()
		if err != nil {
			return nil, err
		}
		return &InMemoryKeyProvider{key: gen}, nil
	}
	if len(rawKey) != MasterKeySize {
		return nil, ErrInvalidMasterKey
	}
	cp := make([]byte, MasterKeySize)
	copy(cp, rawKey)
	return &InMemoryKeyProvider{key: cp}, nil
}

func (p *InMemoryKeyProvider) LoadOrCreateMasterKey() ([]byte, error) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if len(p.key) != MasterKeySize {
		return nil, ErrInvalidMasterKey
	}
	cp := make([]byte, MasterKeySize)
	copy(cp, p.key)
	return cp, nil
}

func (p *InMemoryKeyProvider) ReplaceMasterKey(raw []byte) error {
	if len(raw) != MasterKeySize {
		return ErrInvalidMasterKey
	}
	cp := make([]byte, MasterKeySize)
	copy(cp, raw)
	p.mu.Lock()
	p.key = cp
	p.mu.Unlock()
	return nil
}

// FileKeyProvider persists the 32-byte master key (base64-encoded) in a 0600 file
// using atomic write-and-rename.
type FileKeyProvider struct {
	mu   sync.Mutex
	path string
}

// NewFileKeyProvider returns a FileKeyProvider storing the master key at path.
func NewFileKeyProvider(path string) *FileKeyProvider {
	return &FileKeyProvider{path: path}
}

func (p *FileKeyProvider) LoadOrCreateMasterKey() ([]byte, error) {
	p.mu.Lock()
	defer p.mu.Unlock()

	if data, err := os.ReadFile(p.path); err == nil {
		raw, decErr := base64.StdEncoding.DecodeString(strings.TrimSpace(string(data)))
		if decErr != nil || len(raw) != MasterKeySize {
			return nil, ErrInvalidMasterKey
		}
		return raw, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	gen, err := GenerateMasterKey()
	if err != nil {
		return nil, err
	}
	if err := p.writeLocked(gen); err != nil {
		return nil, err
	}
	return gen, nil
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
	dir := filepath.Dir(p.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".clipnest-key-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	encoded := base64.StdEncoding.EncodeToString(raw) + "\n"
	if _, err := tmp.WriteString(encoded); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, p.path); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// SessionCredentials bundles roomID and roomAuthToken derived from one master key snapshot.
type SessionCredentials struct {
	RoomID        string
	RoomAuthToken string
}

// LANSessionCredentials bundles LAN discovery and TLS-PSK parameters derived from one master key snapshot.
type LANSessionCredentials struct {
	RoomID       string
	RoomTag      string
	PreSharedKey []byte
}

// TransportCredentials bundles Relay and LAN credentials from one master key snapshot.
type TransportCredentials struct {
	RoomID        string
	RoomAuthToken string
	LAN           LANSessionCredentials
}

// E2EECrypto implements ClipNest's Swift-compatible E2EE protocol.
type E2EECrypto struct {
	provider KeyProvider
}

// New creates an E2EECrypto instance backed by provider.
func New(provider KeyProvider) *E2EECrypto {
	return &E2EECrypto{provider: provider}
}

// DeriveMasterKeyFromPassphrase derives a 32-byte master key using PBKDF2-HMAC-SHA256.
// If iterations <= 0, PassphrasePBKDF2Iterations (600,000) is used.
func DeriveMasterKeyFromPassphrase(passphrase string, iterations int) ([]byte, error) {
	normalized := strings.TrimSpace(passphrase)
	if normalized == "" {
		return nil, ErrInvalidMasterKey
	}
	if iterations <= 0 {
		iterations = PassphrasePBKDF2Iterations
	}
	derived, err := pbkdf2.Key(sha256.New, normalized, []byte(pbkdf2Salt), iterations, MasterKeySize)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return derived, nil
}

// ExportMasterKeyBase64 returns the standard Base64 encoding of the 32-byte master key.
func (c *E2EECrypto) ExportMasterKeyBase64() (string, error) {
	key, err := c.loadMasterKey()
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(key), nil
}

// ExportSyncKey returns "clipnest-key:<base64>".
func (c *E2EECrypto) ExportSyncKey() (string, error) {
	b64, err := c.ExportMasterKeyBase64()
	if err != nil {
		return "", err
	}
	return model.SyncKeyPrefix + b64, nil
}

// ImportMasterKeyBase64 replaces the master key from a Base64 string (optionally prefixed with "clipnest-key:").
func (c *E2EECrypto) ImportMasterKeyBase64(input string) error {
	cleaned := strings.TrimSpace(input)
	if len(cleaned) >= len(model.SyncKeyPrefix) && strings.EqualFold(cleaned[:len(model.SyncKeyPrefix)], model.SyncKeyPrefix) {
		cleaned = strings.TrimSpace(cleaned[len(model.SyncKeyPrefix):])
	}
	raw, err := base64.StdEncoding.DecodeString(cleaned)
	if err != nil || len(raw) != MasterKeySize {
		return ErrInvalidMasterKey
	}
	mutable, ok := c.provider.(MutableKeyProvider)
	if !ok {
		return ErrReadOnlyKeyProvider
	}
	return mutable.ReplaceMasterKey(raw)
}

// ApplyPassphrase validates minimum length (8 characters), derives the master key via PBKDF2-HMAC-SHA256
// (600,000 iterations), and stores it in the key provider.
func (c *E2EECrypto) ApplyPassphrase(passphrase string) error {
	trimmed := strings.TrimSpace(passphrase)
	if utf8.RuneCountInString(trimmed) < MinimumPassphraseLength {
		return ErrPassphraseTooShort
	}
	mutable, ok := c.provider.(MutableKeyProvider)
	if !ok {
		return ErrReadOnlyKeyProvider
	}
	derived, err := DeriveMasterKeyFromPassphrase(trimmed, PassphrasePBKDF2Iterations)
	if err != nil {
		return err
	}
	return mutable.ReplaceMasterKey(derived)
}

// DeriveEncryptionKey derives the 32-byte AES-256-GCM envelope key via HKDF-SHA256.
func (c *E2EECrypto) DeriveEncryptionKey() ([]byte, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return nil, err
	}
	return deriveEncryptionKey(masterKey)
}

// DeriveBlobKey derives the 32-byte AES-256-GCM media blob key via HKDF-SHA256.
func (c *E2EECrypto) DeriveBlobKey() ([]byte, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return nil, err
	}
	return deriveBlobKey(masterKey)
}

// DeriveRoomAuthToken derives the 64-char lowercase hex Relay authentication token.
func (c *E2EECrypto) DeriveRoomAuthToken() (string, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return "", err
	}
	return deriveRoomAuthToken(masterKey)
}

// DeriveRoomID derives the 48-char lowercase hex self-verifying roomID.
func (c *E2EECrypto) DeriveRoomID() (string, error) {
	authToken, err := c.DeriveRoomAuthToken()
	if err != nil {
		return "", err
	}
	return DeriveRoomIDFromAuthToken(authToken), nil
}

// DeriveRoomIDFromAuthToken computes hex(SHA256(UTF8(authToken))[0:24]).
func DeriveRoomIDFromAuthToken(authToken string) string {
	sum := sha256.Sum256([]byte(strings.ToLower(strings.TrimSpace(authToken))))
	return hex.EncodeToString(sum[:24])
}

// RoomFingerprint returns the first 8 uppercase hex chars of roomID, or "KEY-ERR" on failure.
func (c *E2EECrypto) RoomFingerprint() string {
	roomID, err := c.DeriveRoomID()
	if err != nil || len(roomID) < 8 {
		return "KEY-ERR"
	}
	return strings.ToUpper(roomID[:8])
}

// LANRoomTag derives the 12-char lowercase hex mDNS TXT discovery tag.
func (c *E2EECrypto) LANRoomTag() (string, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return "", err
	}
	return deriveLANRoomTag(masterKey)
}

// SessionCredentials derives (roomID, roomAuthToken) atomically from a single master key snapshot.
func (c *E2EECrypto) SessionCredentials() (SessionCredentials, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return SessionCredentials{}, err
	}
	authToken, err := deriveRoomAuthToken(masterKey)
	if err != nil {
		return SessionCredentials{}, err
	}
	return SessionCredentials{
		RoomID:        DeriveRoomIDFromAuthToken(authToken),
		RoomAuthToken: authToken,
	}, nil
}

// TransportCredentials derives Relay and LAN credentials atomically from a single master key snapshot.
func (c *E2EECrypto) TransportCredentials() (TransportCredentials, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return TransportCredentials{}, err
	}
	authToken, err := deriveRoomAuthToken(masterKey)
	if err != nil {
		return TransportCredentials{}, err
	}
	roomID := DeriveRoomIDFromAuthToken(authToken)
	lanTag, err := deriveLANRoomTag(masterKey)
	if err != nil {
		return TransportCredentials{}, err
	}
	lanPSK, err := deriveLANPSK(masterKey)
	if err != nil {
		return TransportCredentials{}, err
	}
	return TransportCredentials{
		RoomID:        roomID,
		RoomAuthToken: authToken,
		LAN: LANSessionCredentials{
			RoomID:       roomID,
			RoomTag:      lanTag,
			PreSharedKey: lanPSK,
		},
	}, nil
}

// Seal encrypts a ClipItem into a SyncEnvelope using AES-256-GCM combined format (12B nonce || ct || 16B tag).
func (c *E2EECrypto) Seal(item model.ClipItem, senderDeviceID string) (model.SyncEnvelope, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	encKey, err := deriveEncryptionKey(masterKey)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	authToken, err := deriveRoomAuthToken(masterKey)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	roomID := DeriveRoomIDFromAuthToken(authToken)

	plaintext, err := json.Marshal(item)
	if err != nil {
		return model.SyncEnvelope{}, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	combined, err := sealCombinedRandomNonce(encKey, plaintext, nil)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	return model.SyncEnvelope{
		Version:        model.CurrentEnvelopeVersion,
		MessageID:      model.NewUUID(),
		RoomID:         roomID,
		SenderDeviceID: senderDeviceID,
		SentAt:         model.NowTimestamp(),
		Ciphertext:     combined,
	}, nil
}

// Open decrypts and decodes a SyncEnvelope back into a ClipItem.
func (c *E2EECrypto) Open(envelope model.SyncEnvelope) (model.ClipItem, error) {
	if envelope.Version != model.CurrentEnvelopeVersion {
		return model.ClipItem{}, fmt.Errorf("%w: %d", ErrUnsupportedEnvelopeVersion, envelope.Version)
	}
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return model.ClipItem{}, err
	}
	encKey, err := deriveEncryptionKey(masterKey)
	if err != nil {
		return model.ClipItem{}, err
	}
	plaintext, err := openCombined(encKey, envelope.Ciphertext, nil)
	if err != nil {
		return model.ClipItem{}, err
	}
	var item model.ClipItem
	if err := json.Unmarshal(plaintext, &item); err != nil {
		return model.ClipItem{}, ErrDecryptionFailed
	}
	return item, nil
}

// SealBlob encrypts raw media bytes using the domain-separated blobKey and optional AAD.
func (c *E2EECrypto) SealBlob(plaintext []byte, aad []byte) ([]byte, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return nil, err
	}
	blobKey, err := deriveBlobKey(masterKey)
	if err != nil {
		return nil, err
	}
	return sealCombinedRandomNonce(blobKey, plaintext, aad)
}

// OpenBlob decrypts AES-256-GCM combined media ciphertext using blobKey and optional AAD.
func (c *E2EECrypto) OpenBlob(ciphertext []byte, aad []byte) ([]byte, error) {
	masterKey, err := c.loadMasterKey()
	if err != nil {
		return nil, err
	}
	blobKey, err := deriveBlobKey(masterKey)
	if err != nil {
		return nil, err
	}
	return openCombined(blobKey, ciphertext, aad)
}

// BlobAAD returns UTF8("clipnest.blob:<lowercase roomID>:<lowercase blobID>").
func BlobAAD(roomID, blobID string) []byte {
	return []byte("clipnest.blob:" + strings.ToLower(roomID) + ":" + strings.ToLower(blobID))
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

func deriveEncryptionKey(masterKey []byte) ([]byte, error) {
	return hkdf.Key(sha256.New, masterKey, []byte(encKeySalt), encKeyInfo, 32)
}

func deriveBlobKey(masterKey []byte) ([]byte, error) {
	return hkdf.Key(sha256.New, masterKey, []byte(blobKeySalt), blobKeyInfo, 32)
}

func deriveRoomAuthToken(masterKey []byte) (string, error) {
	raw, err := hkdf.Key(sha256.New, masterKey, []byte(roomAuthSalt), roomAuthInfo, 32)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}

func deriveLANRoomTag(masterKey []byte) (string, error) {
	raw, err := hkdf.Key(sha256.New, masterKey, []byte(lanTagSalt), lanTagInfo, lanRoomTagBytes)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}

func deriveLANPSK(masterKey []byte) ([]byte, error) {
	return hkdf.Key(sha256.New, masterKey, []byte(lanPSKSalt), lanPSKInfo, 32)
}

func sealCombinedRandomNonce(key, plaintext, aad []byte) ([]byte, error) {
	nonce := make([]byte, GCMNonceSize)
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	return sealCombinedWithNonce(key, nonce, plaintext, aad)
}

func sealCombinedWithNonce(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if len(nonce) != GCMNonceSize {
		return nil, ErrEncryptionFailed
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrEncryptionFailed, err)
	}
	out := make([]byte, GCMNonceSize, GCMNonceSize+len(plaintext)+gcm.Overhead())
	copy(out, nonce)
	if len(aad) == 0 {
		aad = nil
	}
	return gcm.Seal(out, nonce, plaintext, aad), nil
}

func openCombined(key, combined, aad []byte) ([]byte, error) {
	if len(combined) < GCMNonceSize+GCMTagSize {
		return nil, ErrDecryptionFailed
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, ErrDecryptionFailed
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, ErrDecryptionFailed
	}
	nonce := combined[:GCMNonceSize]
	ciphertextAndTag := combined[GCMNonceSize:]
	if len(aad) == 0 {
		aad = nil
	}
	plaintext, err := gcm.Open(nil, nonce, ciphertextAndTag, aad)
	if err != nil {
		return nil, ErrDecryptionFailed
	}
	return plaintext, nil
}
