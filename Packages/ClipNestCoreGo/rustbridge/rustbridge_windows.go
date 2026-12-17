//go:build windows && !cgo

package rustbridge

import (
	"encoding/json"
	"fmt"
	"runtime"
	"sync"
	"syscall"
	"unsafe"
)

// cnByteBuf matches the C-ABI struct:
//
//	typedef struct { uint8_t *ptr; size_t len; } CnByteBuf;
type cnByteBuf struct {
	ptr uintptr
	len uintptr
}

var (
	dllOnce sync.Once
	dllLoad error

	clipnestDLL         = syscall.NewLazyDLL("clipnest_ffi.dll")
	procFreeBuf         = clipnestDLL.NewProc("cn_free_buf")
	procPBKDF2V1        = clipnestDLL.NewProc("cn_pbkdf2_v1")
	procArgon2idV2      = clipnestDLL.NewProc("cn_argon2id_v2")
	procDeriveSubkeys   = clipnestDLL.NewProc("cn_derive_subkeys")
	procAESGCMSeal      = clipnestDLL.NewProc("cn_aes_gcm_seal")
	procAESGCMOpen      = clipnestDLL.NewProc("cn_aes_gcm_open")
	procComputeHash     = clipnestDLL.NewProc("cn_compute_content_hash")
	procClassifyText    = clipnestDLL.NewProc("cn_classify_text")
	procIsExcluded      = clipnestDLL.NewProc("cn_is_excluded_secret")
	procCoreVersion     = clipnestDLL.NewProc("cn_core_version")
)

func ensureLoaded() error {
	dllOnce.Do(func() {
		if err := clipnestDLL.Load(); err != nil {
			dllLoad = err
			return
		}
		for _, p := range []*syscall.LazyProc{
			procFreeBuf,
			procPBKDF2V1,
			procArgon2idV2,
			procDeriveSubkeys,
			procAESGCMSeal,
			procAESGCMOpen,
			procComputeHash,
			procClassifyText,
			procIsExcluded,
			procCoreVersion,
		} {
			if err := p.Find(); err != nil {
				dllLoad = err
				return
			}
		}
	})
	return dllLoad
}

func slicePtr(b []byte) uintptr {
	if len(b) == 0 {
		return 0
	}
	return uintptr(unsafe.Pointer(&b[0]))
}

func copyAndFreeBuf(buf cnByteBuf) []byte {
	if buf.ptr == 0 || buf.len == 0 {
		if buf.ptr != 0 {
			freeNativeBuf(buf)
		}
		return []byte{}
	}
	out := make([]byte, int(buf.len))
	src := unsafe.Slice((*byte)(unsafe.Pointer(buf.ptr)), int(buf.len))
	copy(out, src)
	freeNativeBuf(buf)
	return out
}

func freeNativeBuf(buf cnByteBuf) {
	if buf.ptr == 0 {
		return
	}
	// On Windows x64, 16-byte structs (> 8 bytes) passed by value use a hidden pointer in RCX.
	// On Windows ARM64, 16-byte homogeneous/two-register structs are passed in X0 and X1.
	if runtime.GOARCH == "arm64" {
		_, _, _ = procFreeBuf.Call(buf.ptr, buf.len)
	} else {
		_, _, _ = procFreeBuf.Call(uintptr(unsafe.Pointer(&buf)))
	}
	runtime.KeepAlive(&buf)
}

// Available reports whether clipnest_ffi.dll is present and exports a valid core version.
func Available() bool {
	if err := ensureLoaded(); err != nil {
		return false
	}
	r1, _, _ := procCoreVersion.Call()
	return int32(r1) > 0
}

// CoreVersion returns the native Rust core ABI version, or 0 if clipnest_ffi.dll is unavailable.
func CoreVersion() int32 {
	if err := ensureLoaded(); err != nil {
		return 0
	}
	r1, _, _ := procCoreVersion.Call()
	return int32(r1)
}

// PBKDF2V1 derives a 32-byte master key using PBKDF2-HMAC-SHA256 (600,000 iterations).
func PBKDF2V1(passphrase []byte) ([32]byte, error) {
	if err := ensureLoaded(); err != nil {
		return [32]byte{}, ErrUnavailable
	}
	var out [32]byte
	r1, _, _ := procPBKDF2V1.Call(
		slicePtr(passphrase),
		uintptr(len(passphrase)),
		uintptr(unsafe.Pointer(&out[0])),
	)
	runtime.KeepAlive(passphrase)
	if rc := int32(r1); rc != 0 {
		return [32]byte{}, fmt.Errorf("%w: cn_pbkdf2_v1 returned %d", ErrFFIFailed, rc)
	}
	return out, nil
}

// Argon2idV2 derives a 32-byte master key using Argon2id (RFC 9106).
func Argon2idV2(passphrase, salt []byte, mKiB, tCost, pLanes uint32) ([32]byte, error) {
	if err := ensureLoaded(); err != nil {
		return [32]byte{}, ErrUnavailable
	}
	var out [32]byte
	r1, _, _ := procArgon2idV2.Call(
		slicePtr(passphrase),
		uintptr(len(passphrase)),
		slicePtr(salt),
		uintptr(len(salt)),
		uintptr(mKiB),
		uintptr(tCost),
		uintptr(pLanes),
		uintptr(unsafe.Pointer(&out[0])),
	)
	runtime.KeepAlive(passphrase)
	runtime.KeepAlive(salt)
	if rc := int32(r1); rc != 0 {
		return [32]byte{}, fmt.Errorf("%w: cn_argon2id_v2 returned %d", ErrFFIFailed, rc)
	}
	return out, nil
}

// DeriveSubkeys derives all ClipNest domain-separated subkeys and room identifiers from a 32-byte master key.
func DeriveSubkeys(masterKey []byte) (Subkeys, error) {
	if err := ensureLoaded(); err != nil {
		return Subkeys{}, ErrUnavailable
	}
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

	r1, _, _ := procDeriveSubkeys.Call(
		uintptr(unsafe.Pointer(&masterKey[0])),
		uintptr(unsafe.Pointer(&subkeys.EncKey[0])),
		uintptr(unsafe.Pointer(&subkeys.BlobKey[0])),
		uintptr(unsafe.Pointer(&subkeys.LanPSK[0])),
		uintptr(unsafe.Pointer(&roomAuthHex[0])),
		uintptr(unsafe.Pointer(&roomIDHex[0])),
		uintptr(unsafe.Pointer(&lanTagHex[0])),
		uintptr(unsafe.Pointer(&fingerprint8[0])),
	)
	runtime.KeepAlive(masterKey)
	if rc := int32(r1); rc != 0 {
		return Subkeys{}, fmt.Errorf("%w: cn_derive_subkeys returned %d", ErrFFIFailed, rc)
	}

	subkeys.RoomAuthToken = string(roomAuthHex[:])
	subkeys.RoomID = string(roomIDHex[:])
	subkeys.LanRoomTag = string(lanTagHex[:])
	subkeys.RoomFingerprint = string(fingerprint8[:])
	return subkeys, nil
}

// AESGCMSeal encrypts plaintext using AES-256-GCM and returns the combined layout (12B nonce || ct || 16B tag).
func AESGCMSeal(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if err := ensureLoaded(); err != nil {
		return nil, ErrUnavailable
	}
	if len(key) != gcmKeySize {
		return nil, fmt.Errorf("%w: AES-256-GCM key must be %d bytes", ErrInvalidInput, gcmKeySize)
	}
	if len(nonce) != 0 && len(nonce) != gcmNonceSize {
		return nil, fmt.Errorf("%w: AES-GCM nonce must be empty or %d bytes", ErrInvalidInput, gcmNonceSize)
	}

	var outBuf cnByteBuf
	r1, _, _ := procAESGCMSeal.Call(
		uintptr(unsafe.Pointer(&key[0])),
		slicePtr(nonce),
		slicePtr(plaintext),
		uintptr(len(plaintext)),
		slicePtr(aad),
		uintptr(len(aad)),
		uintptr(unsafe.Pointer(&outBuf)),
	)
	runtime.KeepAlive(key)
	runtime.KeepAlive(nonce)
	runtime.KeepAlive(plaintext)
	runtime.KeepAlive(aad)
	if rc := int32(r1); rc != 0 {
		return nil, fmt.Errorf("%w: cn_aes_gcm_seal returned %d", ErrFFIFailed, rc)
	}
	return copyAndFreeBuf(outBuf), nil
}

// AESGCMOpen decrypts a combined AES-256-GCM payload (12B nonce || ct || 16B tag) with optional AAD.
func AESGCMOpen(key, combined, aad []byte) ([]byte, error) {
	if err := ensureLoaded(); err != nil {
		return nil, ErrUnavailable
	}
	if len(key) != gcmKeySize {
		return nil, fmt.Errorf("%w: AES-256-GCM key must be %d bytes", ErrInvalidInput, gcmKeySize)
	}
	if len(combined) < gcmMinSize {
		return nil, fmt.Errorf("%w: AES-GCM combined payload must be at least %d bytes", ErrInvalidInput, gcmMinSize)
	}

	var outBuf cnByteBuf
	r1, _, _ := procAESGCMOpen.Call(
		uintptr(unsafe.Pointer(&key[0])),
		uintptr(unsafe.Pointer(&combined[0])),
		uintptr(len(combined)),
		slicePtr(aad),
		uintptr(len(aad)),
		uintptr(unsafe.Pointer(&outBuf)),
	)
	runtime.KeepAlive(key)
	runtime.KeepAlive(combined)
	runtime.KeepAlive(aad)
	if rc := int32(r1); rc != 0 {
		return nil, fmt.Errorf("%w: cn_aes_gcm_open returned %d", ErrFFIFailed, rc)
	}
	return copyAndFreeBuf(outBuf), nil
}

// ComputeContentHash computes the 64-character lowercase hex SHA-256 content hash for a clipboard item.
func ComputeContentHash(kind string, text *string, payload []byte) (string, error) {
	if err := ensureLoaded(); err != nil {
		return "", ErrUnavailable
	}

	kindBytes := []byte(kind)
	var textBytes []byte
	var textPtr uintptr
	if text != nil {
		textBytes = []byte(*text)
		textPtr = slicePtr(textBytes)
	}

	var outHex [64]byte
	r1, _, _ := procComputeHash.Call(
		slicePtr(kindBytes),
		uintptr(len(kindBytes)),
		textPtr,
		uintptr(len(textBytes)),
		slicePtr(payload),
		uintptr(len(payload)),
		uintptr(unsafe.Pointer(&outHex[0])),
	)
	runtime.KeepAlive(kindBytes)
	runtime.KeepAlive(textBytes)
	runtime.KeepAlive(payload)
	if rc := int32(r1); rc != 0 {
		return "", fmt.Errorf("%w: cn_compute_content_hash returned %d", ErrFFIFailed, rc)
	}
	return string(outHex[:]), nil
}

// ClassifyText runs the Rust single-pass content classifier and decodes the JSON result.
func ClassifyText(text string) (ClassificationResult, error) {
	if err := ensureLoaded(); err != nil {
		return ClassificationResult{}, ErrUnavailable
	}

	textBytes := []byte(text)
	var outJSON cnByteBuf
	r1, _, _ := procClassifyText.Call(
		slicePtr(textBytes),
		uintptr(len(textBytes)),
		uintptr(unsafe.Pointer(&outJSON)),
	)
	runtime.KeepAlive(textBytes)
	if rc := int32(r1); rc != 0 {
		return ClassificationResult{}, fmt.Errorf("%w: cn_classify_text returned %d", ErrFFIFailed, rc)
	}
	raw := copyAndFreeBuf(outJSON)
	if len(raw) == 0 {
		return ClassificationResult{}, fmt.Errorf("%w: cn_classify_text returned empty JSON", ErrFFIFailed)
	}
	var res ClassificationResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return ClassificationResult{}, fmt.Errorf("%w: decode classify JSON: %v", ErrFFIFailed, err)
	}
	return res, nil
}

// IsExcludedSecret reports whether text matches a ClipNest secret prefix that must never sync.
func IsExcludedSecret(text string) (bool, error) {
	if err := ensureLoaded(); err != nil {
		return false, ErrUnavailable
	}
	textBytes := []byte(text)
	r1, _, _ := procIsExcluded.Call(
		slicePtr(textBytes),
		uintptr(len(textBytes)),
	)
	runtime.KeepAlive(textBytes)
	rc := int32(r1)
	if rc < 0 {
		return false, fmt.Errorf("%w: cn_is_excluded_secret returned %d", ErrFFIFailed, rc)
	}
	return rc == 1, nil
}
