package rustbridge

import "errors"

const (
	// DefaultArgon2MemoryKiB is the RFC 9106 / ClipNest v2 Argon2id memory parameter (64 MiB).
	DefaultArgon2MemoryKiB uint32 = 65536
	// DefaultArgon2TimeCost is the RFC 9106 / ClipNest v2 Argon2id iteration count.
	DefaultArgon2TimeCost uint32 = 3
	// DefaultArgon2Parallelism is the RFC 9106 / ClipNest v2 Argon2id parallelism lanes.
	DefaultArgon2Parallelism uint32 = 1

	masterKeySize = 32
	gcmKeySize    = 32
	gcmNonceSize  = 12
	gcmTagSize    = 16
	gcmMinSize    = gcmNonceSize + gcmTagSize
)

var (
	// ErrUnavailable is returned when the native Rust shared core library is not loaded.
	ErrUnavailable = errors.New("clipnest/rustbridge: native Rust core library is not available")
	// ErrInvalidInput is returned when caller arguments do not satisfy C-ABI preconditions.
	ErrInvalidInput = errors.New("clipnest/rustbridge: invalid input")
	// ErrFFIFailed is returned when a native clipnest_ffi call returns a non-zero error code.
	ErrFFIFailed = errors.New("clipnest/rustbridge: native FFI call failed")
)

// Subkeys holds all domain-separated keys and identifiers derived from a 32-byte master key
// via HKDF-SHA256 in the Rust shared core.
type Subkeys struct {
	EncKey          [32]byte
	BlobKey         [32]byte
	LanPSK          [32]byte
	RoomAuthToken   string // 64 lowercase hex characters
	RoomID          string // 48 lowercase hex characters
	LanRoomTag      string // 12 lowercase hex characters
	RoomFingerprint string // 8 uppercase hex characters
}

// ClassificationResult mirrors the UTF-8 JSON returned by cn_classify_text:
// {"kind":"...","cleanedText":"...","tags":[...]}.
type ClassificationResult struct {
	Kind        string   `json:"kind"`
	CleanedText string   `json:"cleanedText"`
	Tags        []string `json:"tags"`
}
