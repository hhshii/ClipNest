package clipboard

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLoopGuardMultiEntryTTLAndRepeatedReads(t *testing.T) {
	g := &LoopGuard{TTL: 200 * time.Millisecond, MaxEntries: 4}

	g.MarkWritten(KindText, []byte("first"))
	g.MarkWritten(KindText, []byte("second"))

	// Both entries remain active and are NOT deleted on first read
	if !g.ShouldIgnore(KindText, []byte("first")) {
		t.Fatal("expected first entry ignored on 1st check")
	}
	if !g.ShouldIgnore(KindText, []byte("first")) {
		t.Fatal("expected first entry still ignored on 2nd check (duplicate OS notification)")
	}
	if !g.ShouldIgnore(KindText, []byte("second")) {
		t.Fatal("expected second entry ignored")
	}

	// CRLF normalization matches LF
	g.MarkWritten(KindText, []byte("line1\r\nline2"))
	if !g.ShouldIgnore(KindText, []byte("line1\nline2")) {
		t.Fatal("expected LF text to match CRLF marked text")
	}

	// Unrelated payload is not ignored
	if g.ShouldIgnore(KindText, []byte("unrelated")) {
		t.Fatal("did not expect unrelated text to be ignored")
	}

	// After TTL expires, entry is no longer ignored
	time.Sleep(240 * time.Millisecond)
	if g.ShouldIgnore(KindText, []byte("first")) {
		t.Fatal("expected expired entry to stop being ignored")
	}
}

func TestLoopGuardMarkWrittenFileMatchesEventFromFile(t *testing.T) {
	dir := t.TempDir()
	videoPath := filepath.Join(dir, "clip.mp4")
	payload := []byte("fake-mp4-binary-bytes-1234567890")
	if err := os.WriteFile(videoPath, payload, 0o600); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	g := &LoopGuard{}
	g.MarkWrittenFile(KindVideo, videoPath)

	ev, ok := EventFromFile(videoPath)
	if !ok {
		t.Fatal("EventFromFile failed")
	}
	if !g.ShouldIgnore(ev.Kind, ev.Data) {
		t.Fatal("expected MarkWrittenFile bytes digest to match EventFromFile capture")
	}
	if !g.ShouldIgnore(ev.Kind, ev.Data) {
		t.Fatal("expected repeated OS notification for file to remain suppressed")
	}
}
