//go:build !windows

package config

import "encoding/base64"

func protectKeyBytes(plain []byte) ([]byte, error) {
	return []byte(base64.StdEncoding.EncodeToString(plain)), nil
}

func unprotectKeyBytes(blob []byte) ([]byte, error) {
	return base64.StdEncoding.DecodeString(string(blob))
}
