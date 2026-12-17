//go:build rustcore && cgo

package rustbridge

/*
#cgo CFLAGS: -I${SRCDIR}/../../ClipNestCoreRust/crates/clipnest-ffi/include
#cgo LDFLAGS: -L${SRCDIR}/../../ClipNestCoreRust/target/release -lclipnest_ffi
#cgo darwin LDFLAGS: -framework Security -framework Foundation
#cgo linux LDFLAGS: -lm -ldl -lpthread
#cgo windows LDFLAGS: -lws2_32 -lbcrypt -luserenv -lntdll

#include <stddef.h>
#include <stdint.h>
#include "clipnest_core.h"
*/
import "C"

import (
	"encoding/json"
	"fmt"
	"unsafe"
)

func bytePtr(b []byte) *C.uint8_t {
	if len(b) == 0 {
		return nil
	}
	return (*C.uint8_t)(unsafe.Pointer(&b[0]))
}

// Available reports whether the native Rust clipnest_ffi library is linked and operational.
func Available() bool {
	return C.cn_core_version() > 0
}

// CoreVersion returns the native Rust core ABI version (1 when available).
func CoreVersion() int32 {
	return int32(C.cn_core_version())
}

// PBKDF2V1 derives a 32-byte master key using PBKDF2-HMAC-SHA256 (600,000 iterations).
func PBKDF2V1(passphrase []byte) ([32]byte, error) {
	var out [32]byte
	rc := C.cn_pbkdf2_v1(
		bytePtr(passphrase),
		C.size_t(len(passphrase)),
		(*C.uint8_t)(unsafe.Pointer(&out[0])),
	)
	if rc != 0 {
		return [32]byte{}, fmt.Errorf("%w: cn_pbkdf2_v1 returned %d", ErrFFIFailed, int32(rc))
	}
	return out, nil
}

// Argon2idV2 derives a 32-byte master key using Argon2id (RFC 9106).
func Argon2idV2(passphrase, salt []byte, mKiB, tCost, pLanes uint32) ([32]byte, error) {
	var out [32]byte
	rc := C.cn_argon2id_v2(
		bytePtr(passphrase),
		C.size_t(len(passphrase)),
		bytePtr(salt),
		C.size_t(len(salt)),
		C.uint32_t(mKiB),
		C.uint32_t(tCost),
		C.uint32_t(pLanes),
		(*C.uint8_t)(unsafe.Pointer(&out[0])),
	)
	if rc != 0 {
		return [32]byte{}, fmt.Errorf("%w: cn_argon2id_v2 returned %d", ErrFFIFailed, int32(rc))
	}
	return out, nil
}

// DeriveSubkeys derives all ClipNest domain-separated subkeys and room identifiers from a 32-byte master key.
func DeriveSubkeys(masterKey []byte) (Subkeys, error) {
	if len(masterKey) != masterKeySize {
		return Subkeys{}, fmt.Errorf("%w: master key must be %d bytes", ErrInvalidInput, masterKeySize)
	}

	var (
		subkeys      Subkeys
		roomAuthHex  [64]byte
		roomIDHex    [48]byte
		lanTagHex    [12]byte
		fingerprint8 [8]byte
	)

	rc := C.cn_derive_subkeys(
		(*C.uint8_t)(unsafe.Pointer(&masterKey[0])),
		(*C.uint8_t)(unsafe.Pointer(&subkeys.EncKey[0])),
		(*C.uint8_t)(unsafe.Pointer(&subkeys.BlobKey[0])),
		(*C.uint8_t)(unsafe.Pointer(&subkeys.LanPSK[0])),
		(*C.uint8_t)(unsafe.Pointer(&roomAuthHex[0])),
		(*C.uint8_t)(unsafe.Pointer(&roomIDHex[0])),
		(*C.uint8_t)(unsafe.Pointer(&lanTagHex[0])),
		(*C.uint8_t)(unsafe.Pointer(&fingerprint8[0])),
	)
	if rc != 0 {
		return Subkeys{}, fmt.Errorf("%w: cn_derive_subkeys returned %d", ErrFFIFailed, int32(rc))
	}

	subkeys.RoomAuthToken = string(roomAuthHex[:])
	subkeys.RoomID = string(roomIDHex[:])
	subkeys.LanRoomTag = string(lanTagHex[:])
	subkeys.RoomFingerprint = string(fingerprint8[:])
	return subkeys, nil
}

// AESGCMSeal encrypts plaintext using AES-256-GCM and returns the combined layout (12B nonce || ct || 16B tag).
// If nonce is empty/nil, the Rust core generates a cryptographically random 12-byte nonce.
func AESGCMSeal(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if len(key) != gcmKeySize {
		return nil, fmt.Errorf("%w: AES-256-GCM key must be %d bytes", ErrInvalidInput, gcmKeySize)
	}
	if len(nonce) != 0 && len(nonce) != gcmNonceSize {
		return nil, fmt.Errorf("%w: AES-GCM nonce must be empty or %d bytes", ErrInvalidInput, gcmNonceSize)
	}

	var outBuf C.CnByteBuf
	rc := C.cn_aes_gcm_seal(
		(*C.uint8_t)(unsafe.Pointer(&key[0])),
		bytePtr(nonce),
		bytePtr(plaintext),
		C.size_t(len(plaintext)),
		bytePtr(aad),
		C.size_t(len(aad)),
		&outBuf,
	)
	if rc != 0 {
		return nil, fmt.Errorf("%w: cn_aes_gcm_seal returned %d", ErrFFIFailed, int32(rc))
	}
	defer C.cn_free_buf(outBuf)

	if outBuf.ptr == nil || outBuf.len == 0 {
		return []byte{}, nil
	}
	return C.GoBytes(unsafe.Pointer(outBuf.ptr), C.int(outBuf.len)), nil
}

// AESGCMOpen decrypts a combined AES-256-GCM payload (12B nonce || ct || 16B tag) with optional AAD.
func AESGCMOpen(key, combined, aad []byte) ([]byte, error) {
	if len(key) != gcmKeySize {
		return nil, fmt.Errorf("%w: AES-256-GCM key must be %d bytes", ErrInvalidInput, gcmKeySize)
	}
	if len(combined) < gcmMinSize {
		return nil, fmt.Errorf("%w: AES-GCM combined payload must be at least %d bytes", ErrInvalidInput, gcmMinSize)
	}

	var outBuf C.CnByteBuf
	rc := C.cn_aes_gcm_open(
		(*C.uint8_t)(unsafe.Pointer(&key[0])),
		(*C.uint8_t)(unsafe.Pointer(&combined[0])),
		C.size_t(len(combined)),
		bytePtr(aad),
		C.size_t(len(aad)),
		&outBuf,
	)
	if rc != 0 {
		return nil, fmt.Errorf("%w: cn_aes_gcm_open returned %d", ErrFFIFailed, int32(rc))
	}
	defer C.cn_free_buf(outBuf)

	if outBuf.ptr == nil || outBuf.len == 0 {
		return []byte{}, nil
	}
	return C.GoBytes(unsafe.Pointer(outBuf.ptr), C.int(outBuf.len)), nil
}

// ComputeContentHash computes the 64-character lowercase hex SHA-256 content hash for a clipboard item.
func ComputeContentHash(kind string, text *string, payload []byte) (string, error) {
	kindBytes := []byte(kind)
	var textBytes []byte
	var textPtr *C.uint8_t
	if text != nil {
		textBytes = []byte(*text)
		textPtr = bytePtr(textBytes)
	}

	var outHex [64]byte
	rc := C.cn_compute_content_hash(
		bytePtr(kindBytes),
		C.size_t(len(kindBytes)),
		textPtr,
		C.size_t(len(textBytes)),
		bytePtr(payload),
		C.size_t(len(payload)),
		(*C.uint8_t)(unsafe.Pointer(&outHex[0])),
	)
	if rc != 0 {
		return "", fmt.Errorf("%w: cn_compute_content_hash returned %d", ErrFFIFailed, int32(rc))
	}
	return string(outHex[:]), nil
}

// ClassifyText runs the Rust single-pass content classifier and decodes the JSON result.
func ClassifyText(text string) (ClassificationResult, error) {
	textBytes := []byte(text)
	var outJSON C.CnByteBuf
	rc := C.cn_classify_text(
		bytePtr(textBytes),
		C.size_t(len(textBytes)),
		&outJSON,
	)
	if rc != 0 {
		return ClassificationResult{}, fmt.Errorf("%w: cn_classify_text returned %d", ErrFFIFailed, int32(rc))
	}
	defer C.cn_free_buf(outJSON)

	if outJSON.ptr == nil || outJSON.len == 0 {
		return ClassificationResult{}, fmt.Errorf("%w: cn_classify_text returned empty JSON", ErrFFIFailed)
	}
	raw := C.GoBytes(unsafe.Pointer(outJSON.ptr), C.int(outJSON.len))
	var res ClassificationResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return ClassificationResult{}, fmt.Errorf("%w: decode classify JSON: %v", ErrFFIFailed, err)
	}
	return res, nil
}

// IsExcludedSecret reports whether text matches a ClipNest secret prefix that must never sync.
func IsExcludedSecret(text string) (bool, error) {
	textBytes := []byte(text)
	rc := C.cn_is_excluded_secret(
		bytePtr(textBytes),
		C.size_t(len(textBytes)),
	)
	if rc < 0 {
		return false, fmt.Errorf("%w: cn_is_excluded_secret returned %d", ErrFFIFailed, int32(rc))
	}
	return rc == 1, nil
}
