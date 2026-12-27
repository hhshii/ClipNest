//go:build !(rustcore && cgo) && !(windows && !cgo)

package rustbridge

func Available() bool                                                  { return false }
func CoreVersion() int32                                               { return 0 }
func PBKDF2V1(_ []byte) ([32]byte, error)                              { return [32]byte{}, ErrUnavailable }
func Argon2idV2(_, _ []byte, _, _, _ uint32) ([32]byte, error)         { return [32]byte{}, ErrUnavailable }
func DeriveSubkeys(_ []byte) (Subkeys, error)                          { return Subkeys{}, ErrUnavailable }
func AESGCMSeal(_, _, _, _ []byte) ([]byte, error)                     { return nil, ErrUnavailable }
func AESGCMOpen(_, _, _ []byte) ([]byte, error)                        { return nil, ErrUnavailable }
func ComputeContentHash(_ string, _ *string, _ []byte) (string, error) { return "", ErrUnavailable }
func ClassifyText(_ string) (ClassificationResult, error) {
	return ClassificationResult{}, ErrUnavailable
}
func IsExcludedSecret(_ string) (bool, error) { return false, ErrUnavailable }
