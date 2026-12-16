package crypto

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/hhshii/clip-nest/Packages/ClipNestCoreGo/model"
)

type protocolVectors struct {
	Version int `json:"version"`
	KDF     struct {
		Passphrase       string `json:"passphrase"`
		PBKDF2Salt       string `json:"pbkdf2Salt"`
		PBKDF2Iterations int    `json:"pbkdf2Iterations"`
		MasterKeyHex     string `json:"masterKeyHex"`
		MasterKeyBase64  string `json:"masterKeyBase64"`
		EncKeyHex        string `json:"encKeyHex"`
		BlobKeyHex       string `json:"blobKeyHex"`
		RoomAuthToken    string `json:"roomAuthToken"`
		RoomID           string `json:"roomID"`
		RoomFingerprint  string `json:"roomFingerprint"`
		LANRoomTag       string `json:"lanRoomTag"`
		LANPSKHex        string `json:"lanPSKHex"`
	} `json:"kdf"`
	TextClipItem struct {
		ID               string   `json:"id"`
		Kind             string   `json:"kind"`
		Text             string   `json:"text"`
		OriginDeviceID   string   `json:"originDeviceID"`
		OriginDeviceName string   `json:"originDeviceName"`
		IsPinned         bool     `json:"isPinned"`
		Tags             []string `json:"tags"`
		CreatedAt        string   `json:"createdAt"`
		UpdatedAt        string   `json:"updatedAt"`
		ContentHash      string   `json:"contentHash"`
		CanonicalJSON    string   `json:"canonicalJSON"`
		Envelope         struct {
			Version          int    `json:"version"`
			MessageID        string `json:"messageID"`
			RoomID           string `json:"roomID"`
			SenderDeviceID   string `json:"senderDeviceID"`
			SentAt           string `json:"sentAt"`
			NonceHex         string `json:"nonceHex"`
			CiphertextBase64 string `json:"ciphertextBase64"`
			CanonicalJSON    string `json:"canonicalJSON"`
		} `json:"envelope"`
	} `json:"textClipItem"`
	MediaBlob struct {
		ItemID           string `json:"itemID"`
		Kind             string `json:"kind"`
		MediaFileName    string `json:"mediaFileName"`
		MediaMimeType    string `json:"mediaMimeType"`
		BlobID           string `json:"blobID"`
		PlaintextBase64  string `json:"plaintextBase64"`
		ContentHash      string `json:"contentHash"`
		AADUTF8          string `json:"aadUTF8"`
		NonceHex         string `json:"nonceHex"`
		CiphertextBase64 string `json:"ciphertextBase64"`
	} `json:"mediaBlob"`
	SecretExclusion struct {
		Excluded []string `json:"excluded"`
		Allowed  []string `json:"allowed"`
	} `json:"secretExclusion"`
}

func loadVectors(t *testing.T) protocolVectors {
	t.Helper()
	path := filepath.Join("..", "..", "..", "docs", "test-vectors.json")
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read test-vectors.json: %v", err)
	}
	var v protocolVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatalf("unmarshal test-vectors.json: %v", err)
	}
	return v
}

func TestProtocolVectorsMatchByteForByte(t *testing.T) {
	v := loadVectors(t)
	if v.Version != 1 {
		t.Fatalf("unexpected vector version: %d", v.Version)
	}

	masterKey, err := DeriveMasterKeyFromPassphrase(v.KDF.Passphrase, v.KDF.PBKDF2Iterations)
	if err != nil {
		t.Fatalf("DeriveMasterKeyFromPassphrase: %v", err)
	}
	if got := hex.EncodeToString(masterKey); got != v.KDF.MasterKeyHex {
		t.Fatalf("masterKeyHex mismatch: got %s want %s", got, v.KDF.MasterKeyHex)
	}
	if got := base64.StdEncoding.EncodeToString(masterKey); got != v.KDF.MasterKeyBase64 {
		t.Fatalf("masterKeyBase64 mismatch: got %s want %s", got, v.KDF.MasterKeyBase64)
	}

	provider, err := NewInMemoryKeyProvider(masterKey)
	if err != nil {
		t.Fatalf("NewInMemoryKeyProvider: %v", err)
	}
	c := New(provider)

	encKey, err := c.DeriveEncryptionKey()
	if err != nil {
		t.Fatalf("DeriveEncryptionKey: %v", err)
	}
	if got := hex.EncodeToString(encKey); got != v.KDF.EncKeyHex {
		t.Fatalf("encKeyHex mismatch: got %s want %s", got, v.KDF.EncKeyHex)
	}

	blobKey, err := c.DeriveBlobKey()
	if err != nil {
		t.Fatalf("DeriveBlobKey: %v", err)
	}
	if got := hex.EncodeToString(blobKey); got != v.KDF.BlobKeyHex {
		t.Fatalf("blobKeyHex mismatch: got %s want %s", got, v.KDF.BlobKeyHex)
	}

	creds, err := c.TransportCredentials()
	if err != nil {
		t.Fatalf("TransportCredentials: %v", err)
	}
	if creds.RoomAuthToken != v.KDF.RoomAuthToken {
		t.Fatalf("roomAuthToken mismatch: got %s want %s", creds.RoomAuthToken, v.KDF.RoomAuthToken)
	}
	if creds.RoomID != v.KDF.RoomID {
		t.Fatalf("roomID mismatch: got %s want %s", creds.RoomID, v.KDF.RoomID)
	}
	if got := c.RoomFingerprint(); got != v.KDF.RoomFingerprint {
		t.Fatalf("roomFingerprint mismatch: got %s want %s", got, v.KDF.RoomFingerprint)
	}
	if creds.LAN.RoomTag != v.KDF.LANRoomTag {
		t.Fatalf("lanRoomTag mismatch: got %s want %s", creds.LAN.RoomTag, v.KDF.LANRoomTag)
	}
	if got := hex.EncodeToString(creds.LAN.PreSharedKey); got != v.KDF.LANPSKHex {
		t.Fatalf("lanPSKHex mismatch: got %s want %s", got, v.KDF.LANPSKHex)
	}

	// Text item hash & deterministic envelope
	textVal := v.TextClipItem.Text
	if got := model.ComputeHash(model.ClipContentKind(v.TextClipItem.Kind), &textVal, nil); got != v.TextClipItem.ContentHash {
		t.Fatalf("text contentHash mismatch: got %s want %s", got, v.TextClipItem.ContentHash)
	}

	envNonce, err := hex.DecodeString(v.TextClipItem.Envelope.NonceHex)
	if err != nil {
		t.Fatalf("decode env nonce: %v", err)
	}
	sealedEnv, err := sealCombinedWithNonce(encKey, envNonce, []byte(v.TextClipItem.CanonicalJSON), nil)
	if err != nil {
		t.Fatalf("sealCombinedWithNonce: %v", err)
	}
	if got := base64.StdEncoding.EncodeToString(sealedEnv); got != v.TextClipItem.Envelope.CiphertextBase64 {
		t.Fatalf("envelope ciphertext mismatch: got %s want %s", got, v.TextClipItem.Envelope.CiphertextBase64)
	}

	var env model.SyncEnvelope
	if err := json.Unmarshal([]byte(v.TextClipItem.Envelope.CanonicalJSON), &env); err != nil {
		t.Fatalf("unmarshal envelope: %v", err)
	}
	openedItem, err := c.Open(env)
	if err != nil {
		t.Fatalf("Open(vectorEnvelope): %v", err)
	}
	if openedItem.ID != v.TextClipItem.ID || openedItem.Text == nil || *openedItem.Text != v.TextClipItem.Text || !openedItem.IsPinned {
		t.Fatalf("opened item mismatch: %+v", openedItem)
	}

	// Media blob hash, AAD, deterministic seal & open
	blobPlain, err := base64.StdEncoding.DecodeString(v.MediaBlob.PlaintextBase64)
	if err != nil {
		t.Fatalf("decode blob plaintext: %v", err)
	}
	if got := model.ComputeHash(model.ClipContentKind(v.MediaBlob.Kind), nil, blobPlain); got != v.MediaBlob.ContentHash {
		t.Fatalf("blob contentHash mismatch: got %s want %s", got, v.MediaBlob.ContentHash)
	}
	aad := BlobAAD(v.KDF.RoomID, v.MediaBlob.BlobID)
	if string(aad) != v.MediaBlob.AADUTF8 {
		t.Fatalf("blob AAD mismatch: got %q want %q", string(aad), v.MediaBlob.AADUTF8)
	}
	blobNonce, err := hex.DecodeString(v.MediaBlob.NonceHex)
	if err != nil {
		t.Fatalf("decode blob nonce: %v", err)
	}
	sealedBlob, err := sealCombinedWithNonce(blobKey, blobNonce, blobPlain, aad)
	if err != nil {
		t.Fatalf("seal blob: %v", err)
	}
	if got := base64.StdEncoding.EncodeToString(sealedBlob); got != v.MediaBlob.CiphertextBase64 {
		t.Fatalf("blob ciphertext mismatch: got %s want %s", got, v.MediaBlob.CiphertextBase64)
	}
	openedBlob, err := c.OpenBlob(sealedBlob, aad)
	if err != nil {
		t.Fatalf("OpenBlob: %v", err)
	}
	if !bytes.Equal(openedBlob, blobPlain) {
		t.Fatalf("opened blob bytes mismatch")
	}
	if _, err := c.OpenBlob(sealedBlob, BlobAAD(v.KDF.RoomID, "wrong-blob-id")); !errors.Is(err, ErrDecryptionFailed) {
		t.Fatalf("expected ErrDecryptionFailed for wrong AAD, got %v", err)
	}

	// Secret exclusion
	for _, s := range v.SecretExclusion.Excluded {
		if !model.IsExcludedSecretText(s) {
			t.Fatalf("expected excluded secret text: %q", s)
		}
	}
	for _, s := range v.SecretExclusion.Allowed {
		if model.IsExcludedSecretText(s) {
			t.Fatalf("expected allowed text: %q", s)
		}
	}
}

func TestRoundTripImportExportAndFileKeyProvider(t *testing.T) {
	tmpDir := t.TempDir()
	fp := NewFileKeyProvider(filepath.Join(tmpDir, "master.key"))
	c1 := New(fp)

	keyB64, err := c1.ExportMasterKeyBase64()
	if err != nil {
		t.Fatalf("ExportMasterKeyBase64: %v", err)
	}
	syncKey, err := c1.ExportSyncKey()
	if err != nil {
		t.Fatalf("ExportSyncKey: %v", err)
	}

	// Reload from disk using second provider instance
	c2 := New(NewFileKeyProvider(filepath.Join(tmpDir, "master.key")))
	keyB64Reloaded, err := c2.ExportMasterKeyBase64()
	if err != nil || keyB64Reloaded != keyB64 {
		t.Fatalf("reloaded key mismatch: %v", err)
	}

	// Import with clipnest-key: prefix into an in-memory provider
	mem, err := NewInMemoryKeyProvider(nil)
	if err != nil {
		t.Fatalf("NewInMemoryKeyProvider: %v", err)
	}
	c3 := New(mem)
	if err := c3.ImportMasterKeyBase64(syncKey); err != nil {
		t.Fatalf("ImportMasterKeyBase64: %v", err)
	}

	text := "Hello from Go"
	item := model.NewClipItem(model.KindText, &text, nil, "win-1", "Windows PC")
	env, err := c1.Seal(item, "win-1")
	if err != nil {
		t.Fatalf("Seal: %v", err)
	}
	opened, err := c3.Open(env)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	if opened.ID != item.ID || opened.Text == nil || *opened.Text != text {
		t.Fatalf("round-trip mismatch: %+v", opened)
	}

	// Short passphrase rejected
	if err := c3.ApplyPassphrase("short"); !errors.Is(err, ErrPassphraseTooShort) {
		t.Fatalf("expected ErrPassphraseTooShort, got %v", err)
	}

	// Unsupported version rejected
	env.Version = 99
	if _, err := c3.Open(env); !errors.Is(err, ErrUnsupportedEnvelopeVersion) {
		t.Fatalf("expected ErrUnsupportedEnvelopeVersion, got %v", err)
	}
}
