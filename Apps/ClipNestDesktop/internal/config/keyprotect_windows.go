//go:build windows

package config

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var dpapiEntropy = []byte("app.fawen.clipnest.desktop.masterkey.v1")

func dpapiCall(src []byte, protect bool) ([]byte, error) {
	if len(src) == 0 {
		return nil, fmt.Errorf("empty key")
	}
	in := windows.DataBlob{Size: uint32(len(src)), Data: &src[0]}
	entropy := windows.DataBlob{Size: uint32(len(dpapiEntropy)), Data: &dpapiEntropy[0]}
	var out windows.DataBlob
	var err error
	if protect {
		err = windows.CryptProtectData(&in, nil, &entropy, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &out)
	} else {
		err = windows.CryptUnprotectData(&in, nil, &entropy, 0, nil, windows.CRYPTPROTECT_UI_FORBIDDEN, &out)
	}
	if err != nil {
		return nil, err
	}
	defer windows.LocalFree(windows.Handle(unsafe.Pointer(out.Data)))
	return append([]byte(nil), unsafe.Slice(out.Data, out.Size)...), nil
}

func protectKeyBytes(plain []byte) ([]byte, error)  { return dpapiCall(plain, true) }
func unprotectKeyBytes(blob []byte) ([]byte, error) { return dpapiCall(blob, false) }
