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
	"fmt"
	"unsafe"
)

func bytePtr(b []byte) *C.uint8_t {
	if len(b) == 0 {
		return nil
	}
	return (*C.uint8_t)(unsafe.Pointer(&b[0]))
}

func checkCGO(name string, rc C.int32_t) error {
	if rc != 0 {
		return fmt.Errorf("%w: %s returned %d", ErrFFIFailed, name, int32(rc))
	}
	return nil
}

func goBytesAndFree(buf C.CnByteBuf) []byte {
	defer C.cn_free_buf(buf)
	if buf.ptr == nil || buf.len == 0 {
		return []byte{}
	}
	return C.GoBytes(unsafe.Pointer(buf.ptr), C.int(buf.len))
}

func Available() bool    { return C.cn_core_version() > 0 }
func CoreVersion() int32 { return int32(C.cn_core_version()) }

func PBKDF2V1(passphrase []byte) ([32]byte, error) {
	var out [32]byte
	return out, checkCGO("cn_pbkdf2_v1", C.cn_pbkdf2_v1(bytePtr(passphrase), C.size_t(len(passphrase)), bytePtr(out[:])))
}

func Argon2idV2(passphrase, salt []byte, mKiB, tCost, pLanes uint32) ([32]byte, error) {
	var out [32]byte
	return out, checkCGO("cn_argon2id_v2", C.cn_argon2id_v2(bytePtr(passphrase), C.size_t(len(passphrase)), bytePtr(salt), C.size_t(len(salt)), C.uint32_t(mKiB), C.uint32_t(tCost), C.uint32_t(pLanes), bytePtr(out[:])))
}

func DeriveSubkeys(masterKey []byte) (Subkeys, error) {
	if len(masterKey) != masterKeySize {
		return Subkeys{}, fmt.Errorf("%w: master key must be %d bytes", ErrInvalidInput, masterKeySize)
	}
	var (
		sub  Subkeys
		auth [64]byte
		id   [48]byte
		tag  [12]byte
		fp   [8]byte
	)
	if err := checkCGO("cn_derive_subkeys", C.cn_derive_subkeys(bytePtr(masterKey), bytePtr(sub.EncKey[:]), bytePtr(sub.BlobKey[:]), bytePtr(sub.LanPSK[:]), bytePtr(auth[:]), bytePtr(id[:]), bytePtr(tag[:]), bytePtr(fp[:]))); err != nil {
		return Subkeys{}, err
	}
	sub.RoomAuthToken, sub.RoomID, sub.LanRoomTag, sub.RoomFingerprint = string(auth[:]), string(id[:]), string(tag[:]), string(fp[:])
	return sub, nil
}

func AESGCMSeal(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if err := validateSealArgs(key, nonce); err != nil {
		return nil, err
	}
	var outBuf C.CnByteBuf
	if err := checkCGO("cn_aes_gcm_seal", C.cn_aes_gcm_seal(bytePtr(key), bytePtr(nonce), bytePtr(plaintext), C.size_t(len(plaintext)), bytePtr(aad), C.size_t(len(aad)), &outBuf)); err != nil {
		return nil, err
	}
	return goBytesAndFree(outBuf), nil
}

func AESGCMOpen(key, combined, aad []byte) ([]byte, error) {
	if err := validateOpenArgs(key, combined); err != nil {
		return nil, err
	}
	var outBuf C.CnByteBuf
	if err := checkCGO("cn_aes_gcm_open", C.cn_aes_gcm_open(bytePtr(key), bytePtr(combined), C.size_t(len(combined)), bytePtr(aad), C.size_t(len(aad)), &outBuf)); err != nil {
		return nil, err
	}
	return goBytesAndFree(outBuf), nil
}

func ComputeContentHash(kind string, text *string, payload []byte) (string, error) {
	kindBytes := []byte(kind)
	var textBytes []byte
	if text != nil {
		textBytes = []byte(*text)
	}
	var outHex [64]byte
	if err := checkCGO("cn_compute_content_hash", C.cn_compute_content_hash(bytePtr(kindBytes), C.size_t(len(kindBytes)), bytePtr(textBytes), C.size_t(len(textBytes)), bytePtr(payload), C.size_t(len(payload)), bytePtr(outHex[:]))); err != nil {
		return "", err
	}
	return string(outHex[:]), nil
}

func ClassifyText(text string) (ClassificationResult, error) {
	textBytes := []byte(text)
	var outJSON C.CnByteBuf
	if err := checkCGO("cn_classify_text", C.cn_classify_text(bytePtr(textBytes), C.size_t(len(textBytes)), &outJSON)); err != nil {
		return ClassificationResult{}, err
	}
	return decodeClassification(goBytesAndFree(outJSON))
}

func IsExcludedSecret(text string) (bool, error) {
	textBytes := []byte(text)
	if rc := C.cn_is_excluded_secret(bytePtr(textBytes), C.size_t(len(textBytes))); rc < 0 {
		return false, fmt.Errorf("%w: cn_is_excluded_secret returned %d", ErrFFIFailed, int32(rc))
	} else {
		return rc == 1, nil
	}
}
