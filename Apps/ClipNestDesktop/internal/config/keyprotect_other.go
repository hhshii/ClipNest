//go:build !windows

package config

import "encoding/base64"

func protectKeyBytes(plain []byte) ([]byte, error) {
	encoded := make([]byte, base64.StdEncoding.EncodedLen(len(plain)))
	base64.StdEncoding.Encode(encoded, plain)
	return encoded, nil
}

func unprotectKeyBytes(blob []byte) ([]byte, error) {
	dst := make([]byte, base64.StdEncoding.DecodedLen(len(blob)))
	n, err := base64.StdEncoding.Decode(dst, blob)
	if err != nil {
		return nil, err
	}
	return dst[:n], nil
}
