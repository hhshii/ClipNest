//go:build windows && !cgo

package rustbridge

import (
	"fmt"
	"runtime"
	"sync"
	"syscall"
	"unsafe"
)

type cnByteBuf struct{ ptr, len uintptr }

const (
	pFreeBuf = iota
	pPBKDF2
	pArgon2
	pSubkeys
	pSeal
	pOpen
	pHash
	pClassify
	pExcluded
	pVersion
)

var (
	dllOnce sync.Once
	dllLoad error
	dll     = syscall.NewLazyDLL("clipnest_ffi.dll")
	procs   [10]*syscall.LazyProc
	names   = [10]string{
		"cn_free_buf", "cn_pbkdf2_v1", "cn_argon2id_v2", "cn_derive_subkeys", "cn_aes_gcm_seal",
		"cn_aes_gcm_open", "cn_compute_content_hash", "cn_classify_text", "cn_is_excluded_secret", "cn_core_version",
	}
)

func ensureLoaded() error {
	dllOnce.Do(func() {
		if dllLoad = dll.Load(); dllLoad != nil {
			return
		}
		for i, name := range names {
			procs[i] = dll.NewProc(name)
			if dllLoad = procs[i].Find(); dllLoad != nil {
				return
			}
		}
	})
	return dllLoad
}

func ptrOf(b []byte) uintptr {
	if len(b) == 0 {
		return 0
	}
	return uintptr(unsafe.Pointer(&b[0]))
}

func keepAlive(xs ...any) {
	for _, x := range xs {
		runtime.KeepAlive(x)
	}
}

func checkRC(idx int, r1 uintptr) error {
	if rc := int32(r1); rc != 0 {
		return fmt.Errorf("%w: %s returned %d", ErrFFIFailed, names[idx], rc)
	}
	return nil
}

func copyAndFreeBuf(buf cnByteBuf) []byte {
	if buf.ptr == 0 {
		return []byte{}
	}
	defer func() {
		if runtime.GOARCH == "arm64" {
			_, _, _ = procs[pFreeBuf].Call(buf.ptr, buf.len)
		} else {
			_, _, _ = procs[pFreeBuf].Call(uintptr(unsafe.Pointer(&buf)))
		}
		runtime.KeepAlive(&buf)
	}()
	if buf.len == 0 {
		return []byte{}
	}
	out := make([]byte, int(buf.len))
	copy(out, unsafe.Slice((*byte)(unsafe.Pointer(buf.ptr)), int(buf.len)))
	return out
}

func Available() bool { return CoreVersion() > 0 }
func CoreVersion() int32 {
	if ensureLoaded() != nil {
		return 0
	}
	r1, _, _ := procs[pVersion].Call()
	return int32(r1)
}

func PBKDF2V1(passphrase []byte) ([32]byte, error) {
	if ensureLoaded() != nil {
		return [32]byte{}, ErrUnavailable
	}
	var out [32]byte
	r1, _, _ := procs[pPBKDF2].Call(ptrOf(passphrase), uintptr(len(passphrase)), ptrOf(out[:]))
	keepAlive(passphrase)
	return out, checkRC(pPBKDF2, r1)
}

func Argon2idV2(passphrase, salt []byte, mKiB, tCost, pLanes uint32) ([32]byte, error) {
	if ensureLoaded() != nil {
		return [32]byte{}, ErrUnavailable
	}
	var out [32]byte
	r1, _, _ := procs[pArgon2].Call(ptrOf(passphrase), uintptr(len(passphrase)), ptrOf(salt), uintptr(len(salt)), uintptr(mKiB), uintptr(tCost), uintptr(pLanes), ptrOf(out[:]))
	keepAlive(passphrase, salt)
	return out, checkRC(pArgon2, r1)
}

func DeriveSubkeys(masterKey []byte) (Subkeys, error) {
	if ensureLoaded() != nil {
		return Subkeys{}, ErrUnavailable
	}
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
	r1, _, _ := procs[pSubkeys].Call(ptrOf(masterKey), ptrOf(sub.EncKey[:]), ptrOf(sub.BlobKey[:]), ptrOf(sub.LanPSK[:]), ptrOf(auth[:]), ptrOf(id[:]), ptrOf(tag[:]), ptrOf(fp[:]))
	keepAlive(masterKey)
	if err := checkRC(pSubkeys, r1); err != nil {
		return Subkeys{}, err
	}
	sub.RoomAuthToken, sub.RoomID, sub.LanRoomTag, sub.RoomFingerprint = string(auth[:]), string(id[:]), string(tag[:]), string(fp[:])
	return sub, nil
}

func AESGCMSeal(key, nonce, plaintext, aad []byte) ([]byte, error) {
	if ensureLoaded() != nil {
		return nil, ErrUnavailable
	}
	if err := validateSealArgs(key, nonce); err != nil {
		return nil, err
	}
	var outBuf cnByteBuf
	r1, _, _ := procs[pSeal].Call(ptrOf(key), ptrOf(nonce), ptrOf(plaintext), uintptr(len(plaintext)), ptrOf(aad), uintptr(len(aad)), uintptr(unsafe.Pointer(&outBuf)))
	keepAlive(key, nonce, plaintext, aad)
	if err := checkRC(pSeal, r1); err != nil {
		return nil, err
	}
	return copyAndFreeBuf(outBuf), nil
}

func AESGCMOpen(key, combined, aad []byte) ([]byte, error) {
	if ensureLoaded() != nil {
		return nil, ErrUnavailable
	}
	if err := validateOpenArgs(key, combined); err != nil {
		return nil, err
	}
	var outBuf cnByteBuf
	r1, _, _ := procs[pOpen].Call(ptrOf(key), ptrOf(combined), uintptr(len(combined)), ptrOf(aad), uintptr(len(aad)), uintptr(unsafe.Pointer(&outBuf)))
	keepAlive(key, combined, aad)
	if err := checkRC(pOpen, r1); err != nil {
		return nil, err
	}
	return copyAndFreeBuf(outBuf), nil
}

func ComputeContentHash(kind string, text *string, payload []byte) (string, error) {
	if ensureLoaded() != nil {
		return "", ErrUnavailable
	}
	kindBytes := []byte(kind)
	var textBytes []byte
	if text != nil {
		textBytes = []byte(*text)
	}
	var outHex [64]byte
	r1, _, _ := procs[pHash].Call(ptrOf(kindBytes), uintptr(len(kindBytes)), ptrOf(textBytes), uintptr(len(textBytes)), ptrOf(payload), uintptr(len(payload)), ptrOf(outHex[:]))
	keepAlive(kindBytes, textBytes, payload)
	if err := checkRC(pHash, r1); err != nil {
		return "", err
	}
	return string(outHex[:]), nil
}

func ClassifyText(text string) (ClassificationResult, error) {
	if ensureLoaded() != nil {
		return ClassificationResult{}, ErrUnavailable
	}
	textBytes := []byte(text)
	var outJSON cnByteBuf
	r1, _, _ := procs[pClassify].Call(ptrOf(textBytes), uintptr(len(textBytes)), uintptr(unsafe.Pointer(&outJSON)))
	keepAlive(textBytes)
	if err := checkRC(pClassify, r1); err != nil {
		return ClassificationResult{}, err
	}
	return decodeClassification(copyAndFreeBuf(outJSON))
}

func IsExcludedSecret(text string) (bool, error) {
	if ensureLoaded() != nil {
		return false, ErrUnavailable
	}
	textBytes := []byte(text)
	r1, _, _ := procs[pExcluded].Call(ptrOf(textBytes), uintptr(len(textBytes)))
	keepAlive(textBytes)
	if rc := int32(r1); rc < 0 {
		return false, fmt.Errorf("%w: cn_is_excluded_secret returned %d", ErrFFIFailed, rc)
	}
	return int32(r1) == 1, nil
}
