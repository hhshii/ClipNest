package rustbridge

import (
	"encoding/json"
	"errors"
	"fmt"
)

const (
	DefaultArgon2MemoryKiB   uint32 = 65536
	DefaultArgon2TimeCost    uint32 = 3
	DefaultArgon2Parallelism uint32 = 1
	masterKeySize                   = 32
	gcmKeySize                      = 32
	gcmNonceSize                    = 12
	gcmMinSize                      = gcmNonceSize + 16
)

var (
	ErrUnavailable  = errors.New("clipnest/rustbridge: native Rust core library is not available")
	ErrInvalidInput = errors.New("clipnest/rustbridge: invalid input")
	ErrFFIFailed    = errors.New("clipnest/rustbridge: native FFI call failed")
)

type (
	Subkeys struct {
		EncKey, BlobKey, LanPSK                            [32]byte
		RoomAuthToken, RoomID, LanRoomTag, RoomFingerprint string
	}
	ClassificationResult struct {
		Kind        string   `json:"kind"`
		CleanedText string   `json:"cleanedText"`
		Tags        []string `json:"tags"`
	}
)

func validateSealArgs(key, nonce []byte) error {
	if len(key) != gcmKeySize || (len(nonce) != 0 && len(nonce) != gcmNonceSize) {
		return fmt.Errorf("%w: invalid AES-GCM seal args", ErrInvalidInput)
	}
	return nil
}

func validateOpenArgs(key, combined []byte) error {
	if len(key) != gcmKeySize || len(combined) < gcmMinSize {
		return fmt.Errorf("%w: invalid AES-GCM open args", ErrInvalidInput)
	}
	return nil
}

func decodeClassification(raw []byte) (ClassificationResult, error) {
	var res ClassificationResult
	if len(raw) == 0 || json.Unmarshal(raw, &res) != nil {
		return ClassificationResult{}, fmt.Errorf("%w: invalid classify JSON", ErrFFIFailed)
	}
	return res, nil
}
