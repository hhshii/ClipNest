//go:build !(rustcore && cgo) && !(windows && !cgo)

package rustbridge

// Available always returns false in pure-Go builds without the Rust shared core.
func Available() bool {
	return false
}

// CoreVersion always returns 0 when the Rust shared core is not linked.
func CoreVersion() int32 {
	return 0
}

// PBKDF2V1 returns ErrUnavailable in stub builds.
func PBKDF2V1(_ []byte) ([32]byte, error) {
	return [32]byte{}, ErrUnavailable
}

// Argon2idV2 returns ErrUnavailable in stub builds.
func Argon2idV2(_, _ []byte, _, _, _ uint32) ([32]byte, error) {
	return [32]byte{}, ErrUnavailable
}

// DeriveSubkeys returns ErrUnavailable in stub builds.
func DeriveSubkeys(_ []byte) (Subkeys, error) {
	return Subkeys{}, ErrUnavailable
}

// AESGCMSeal returns ErrUnavailable in stub builds.
func AESGCMSeal(_, _, _, _ []byte) ([]byte, error) {
	return nil, ErrUnavailable
}

// AESGCMOpen returns ErrUnavailable in stub builds.
func AESGCMOpen(_, _, _ []byte) ([]byte, error) {
	return nil, ErrUnavailable
}

// ComputeContentHash returns ErrUnavailable in stub builds.
func ComputeContentHash(_ string, _ *string, _ []byte) (string, error) {
	return "", ErrUnavailable
}

// ClassifyText returns ErrUnavailable in stub builds.
func ClassifyText(_ string) (ClassificationResult, error) {
	return ClassificationResult{}, ErrUnavailable
}

// IsExcludedSecret returns ErrUnavailable in stub builds.
func IsExcludedSecret(_ string) (bool, error) {
	return false, ErrUnavailable
}
