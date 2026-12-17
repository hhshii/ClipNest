package rustbridge

import (
	"encoding/json"
	"errors"
	"testing"
)

func TestFallbackWhenUnavailable(t *testing.T) {
	if Available() {
		t.Skip("native Rust core is available in this build; skipping unavailable fallback checks")
	}

	if v := CoreVersion(); v != 0 {
		t.Fatalf("expected CoreVersion() == 0 when unavailable, got %d", v)
	}

	if _, err := PBKDF2V1([]byte("clipnest-passphrase")); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("PBKDF2V1: expected ErrUnavailable, got %v", err)
	}

	if _, err := Argon2idV2(
		[]byte("clipnest-passphrase"),
		[]byte("clipnest-salt-16b"),
		DefaultArgon2MemoryKiB,
		DefaultArgon2TimeCost,
		DefaultArgon2Parallelism,
	); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("Argon2idV2: expected ErrUnavailable, got %v", err)
	}

	master := make([]byte, 32)
	if _, err := DeriveSubkeys(master); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("DeriveSubkeys: expected ErrUnavailable, got %v", err)
	}

	if _, err := AESGCMSeal(master, nil, []byte("hello"), nil); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("AESGCMSeal: expected ErrUnavailable, got %v", err)
	}

	if _, err := AESGCMOpen(master, make([]byte, 28), nil); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("AESGCMOpen: expected ErrUnavailable, got %v", err)
	}

	sample := "hello"
	if _, err := ComputeContentHash("text", &sample, nil); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("ComputeContentHash: expected ErrUnavailable, got %v", err)
	}

	if _, err := ClassifyText("https://example.com/?utm_source=test"); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("ClassifyText: expected ErrUnavailable, got %v", err)
	}

	if _, err := IsExcludedSecret("clipnest-key:abc"); !errors.Is(err, ErrUnavailable) {
		t.Fatalf("IsExcludedSecret: expected ErrUnavailable, got %v", err)
	}
}

func TestClassificationResultJSONContract(t *testing.T) {
	raw := `{"kind":"url","cleanedText":"https://example.com/path","tags":["url"]}`
	var res ClassificationResult
	if err := json.Unmarshal([]byte(raw), &res); err != nil {
		t.Fatalf("failed to unmarshal ClassificationResult: %v", err)
	}
	if res.Kind != "url" {
		t.Fatalf("expected kind=url, got %q", res.Kind)
	}
	if res.CleanedText != "https://example.com/path" {
		t.Fatalf("expected cleanedText=https://example.com/path, got %q", res.CleanedText)
	}
	if len(res.Tags) != 1 || res.Tags[0] != "url" {
		t.Fatalf("expected tags=[url], got %#v", res.Tags)
	}
}
