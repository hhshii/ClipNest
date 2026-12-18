package clipboard

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/jpeg"
	"os"
	"path/filepath"
	"testing"
)

func TestDIBEncodeDecodeRoundTrip(t *testing.T) {
	src := image.NewNRGBA(image.Rect(0, 0, 4, 3))
	src.SetNRGBA(0, 0, color.NRGBA{R: 255, G: 0, B: 0, A: 255})
	src.SetNRGBA(3, 0, color.NRGBA{R: 0, G: 255, B: 0, A: 200})
	src.SetNRGBA(0, 2, color.NRGBA{R: 0, G: 0, B: 255, A: 128})
	src.SetNRGBA(3, 2, color.NRGBA{R: 255, G: 255, B: 0, A: 255})

	dib := EncodeDIB(src)
	got, err := DecodeDIB(dib)
	if err != nil {
		t.Fatalf("DecodeDIB failed: %v", err)
	}
	if got.Bounds() != src.Bounds() {
		t.Fatalf("bounds mismatch: got %v want %v", got.Bounds(), src.Bounds())
	}
	for _, pt := range [][2]int{{0, 0}, {3, 0}, {0, 2}, {3, 2}} {
		if got.NRGBAAt(pt[0], pt[1]) != src.NRGBAAt(pt[0], pt[1]) {
			t.Fatalf("pixel (%d,%d) mismatch: got %+v want %+v",
				pt[0], pt[1], got.NRGBAAt(pt[0], pt[1]), src.NRGBAAt(pt[0], pt[1]))
		}
	}
}

func TestDecodeDIBZeroAlphaBecomesOpaque(t *testing.T) {
	// 2x1 32-bit BGRX DIB with alpha=0 (typical Win32 screenshot)
	dib := make([]byte, 40+8)
	binary.LittleEndian.PutUint32(dib[0:4], 40)
	binary.LittleEndian.PutUint32(dib[4:8], 2)
	binary.LittleEndian.PutUint32(dib[8:12], 1)
	binary.LittleEndian.PutUint16(dib[12:14], 1)
	binary.LittleEndian.PutUint16(dib[14:16], 32)
	// Pixel 0: B=10, G=20, R=30, A=0
	dib[40], dib[41], dib[42], dib[43] = 10, 20, 30, 0
	// Pixel 1: B=40, G=50, R=60, A=0
	dib[44], dib[45], dib[46], dib[47] = 40, 50, 60, 0

	img, err := DecodeDIB(dib)
	if err != nil {
		t.Fatalf("DecodeDIB failed: %v", err)
	}
	c0 := img.NRGBAAt(0, 0)
	if c0 != (color.NRGBA{R: 30, G: 20, B: 10, A: 255}) {
		t.Fatalf("unexpected pixel 0: %+v", c0)
	}
}

func TestThumbnailAndFileClassification(t *testing.T) {
	big := image.NewNRGBA(image.Rect(0, 0, 600, 300))
	for y := 0; y < 300; y++ {
		for x := 0; x < 600; x++ {
			big.SetNRGBA(x, y, color.NRGBA{R: 60, G: 120, B: 240, A: 255})
		}
	}
	pngBytes, err := EncodePNG(big)
	if err != nil {
		t.Fatalf("EncodePNG failed: %v", err)
	}
	thumb := MakeImageThumbnail(pngBytes)
	if len(thumb) == 0 {
		t.Fatal("expected non-empty thumbnail")
	}
	decoded, err := jpeg.Decode(bytes.NewReader(thumb))
	if err != nil {
		t.Fatalf("thumbnail is not valid JPEG: %v", err)
	}
	if decoded.Bounds().Dx() != ThumbnailMaxDimension || decoded.Bounds().Dy() != 120 {
		t.Fatalf("unexpected thumbnail dimensions: %v", decoded.Bounds())
	}

	dir := t.TempDir()
	imgPath := filepath.Join(dir, "sample.png")
	if err := os.WriteFile(imgPath, pngBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	ev, ok := EventFromFile(imgPath)
	if !ok || ev.Kind != KindImage || ev.MimeType != "image/png" || len(ev.ThumbnailData) == 0 {
		t.Fatalf("unexpected image file event: ok=%v ev=%+v", ok, ev)
	}

	vidPath := filepath.Join(dir, "clip.mp4")
	if err := os.WriteFile(vidPath, []byte("fake-mp4-data"), 0o600); err != nil {
		t.Fatal(err)
	}
	vev, ok := EventFromFile(vidPath)
	if !ok || vev.Kind != KindVideo || vev.MimeType != "video/mp4" {
		t.Fatalf("unexpected video file event: ok=%v ev=%+v", ok, vev)
	}
}

func TestLoopGuardAndSecretExclusion(t *testing.T) {
	var g LoopGuard
	g.MarkWritten(KindText, []byte("hello world"))
	if !g.ShouldIgnore(KindText, []byte("hello world")) {
		t.Fatal("expected first identical update to be ignored")
	}
	if !g.ShouldIgnore(KindText, []byte("hello world")) {
		t.Fatal("expected repeated OS notification within TTL to remain suppressed")
	}
	if g.ShouldIgnore(KindText, []byte("different text")) {
		t.Fatal("expected different text not to be ignored")
	}

	if !IsExcludedSecretText("  clipnest-key:AAAA  ") {
		t.Fatal("expected clipnest-key text to be excluded")
	}
	if IsExcludedSecretText("normal text") {
		t.Fatal("normal text should not be excluded")
	}
}
