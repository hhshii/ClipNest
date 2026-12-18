package clipboard

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	// MaxImageBytes caps captured clipboard/file images at 25 MiB.
	MaxImageBytes = 25 * 1024 * 1024
	// MaxVideoBytes caps captured video files at 100 MiB (matching ClipNestMac).
	MaxVideoBytes = 100 * 1024 * 1024
	// ThumbnailMaxDimension caps generated preview thumbnails.
	ThumbnailMaxDimension = 240
	// DefaultLoopGuardTTL keeps written clipboard payloads suppressed for 30s across duplicate OS notifications.
	DefaultLoopGuardTTL = 30 * time.Second
	// DefaultLoopGuardMaxEntries bounds the LoopGuard map size.
	DefaultLoopGuardMaxEntries = 64
)

// Kind identifies the clipboard payload category.
type Kind string

const (
	KindText  Kind = "text"
	KindImage Kind = "image"
	KindVideo Kind = "video"
	KindFile  Kind = "file"
)

// Event represents a newly captured local clipboard copy.
type Event struct {
	Kind          Kind
	Text          string
	Data          []byte
	ThumbnailData []byte
	FileName      string
	MimeType      string
	FilePath      string
}

// WriteRequest describes content to place onto the OS clipboard.
type WriteRequest struct {
	Kind      Kind
	Text      string
	ImagePNG  []byte
	FilePath  string
	Concealed bool
}

// Handler receives local clipboard copy events.
type Handler func(Event)

// Monitor watches the OS clipboard and writes items back while preventing
// self-capture feedback loops.
type Monitor interface {
	Start(onCopy Handler) error
	Stop()
	SetPaused(paused bool)
	IsPaused() bool
	Write(req WriteRequest) error
	ReadText() (string, error)
}

// LoopGuard suppresses clipboard echoes caused by ClipNest writing remote or
// history items back to the OS clipboard using a bounded multi-entry TTL map.
type LoopGuard struct {
	mu         sync.Mutex
	entries    map[string]time.Time
	TTL        time.Duration
	MaxEntries int
}

func (g *LoopGuard) ttl() time.Duration {
	if g.TTL > 0 {
		return g.TTL
	}
	return DefaultLoopGuardTTL
}

func (g *LoopGuard) maxEntries() int {
	if g.MaxEntries > 0 {
		return g.MaxEntries
	}
	return DefaultLoopGuardMaxEntries
}

// MarkWritten records a payload signature that should be ignored on subsequent
// clipboard update notifications within the TTL window (entries are NOT removed
// on first read so duplicate OS notifications do not leak).
func (g *LoopGuard) MarkWritten(kind Kind, data []byte) {
	keys := payloadDigests(kind, data)
	if len(keys) == 0 {
		return
	}
	now := time.Now()
	exp := now.Add(g.ttl())

	g.mu.Lock()
	defer g.mu.Unlock()
	if g.entries == nil {
		g.entries = make(map[string]time.Time)
	}
	g.pruneLocked(now)
	limit := g.maxEntries()
	for _, k := range keys {
		if _, exists := g.entries[k]; !exists && len(g.entries) >= limit {
			g.evictOldestLocked()
		}
		g.entries[k] = exp
	}
}

// MarkWrittenFile hashes the actual file bytes referenced by filePath so that
// OS file-drop clipboard notifications (which read file bytes via EventFromFile)
// match ShouldIgnore(ev.Kind, ev.Data).
func (g *LoopGuard) MarkWrittenFile(kind Kind, filePath string) {
	if strings.TrimSpace(filePath) == "" {
		return
	}
	if ev, ok := EventFromFile(filePath); ok {
		g.MarkWritten(ev.Kind, ev.Data)
		if ev.Kind != kind {
			g.MarkWritten(kind, ev.Data)
		}
		return
	}
	if data, err := os.ReadFile(filePath); err == nil {
		g.MarkWritten(kind, data)
		return
	}
	g.MarkWritten(kind, []byte(filePath))
}

// ShouldIgnore returns true if the incoming clipboard content matches any active
// non-expired entry we wrote ourselves. Entries remain valid until TTL expiry.
func (g *LoopGuard) ShouldIgnore(kind Kind, data []byte) bool {
	keys := payloadDigests(kind, data)
	if len(keys) == 0 {
		return false
	}
	now := time.Now()

	g.mu.Lock()
	defer g.mu.Unlock()
	if len(g.entries) == 0 {
		return false
	}
	g.pruneLocked(now)
	for _, k := range keys {
		if exp, ok := g.entries[k]; ok && exp.After(now) {
			return true
		}
	}
	return false
}

func (g *LoopGuard) pruneLocked(now time.Time) {
	for k, exp := range g.entries {
		if !exp.After(now) {
			delete(g.entries, k)
		}
	}
}

func (g *LoopGuard) evictOldestLocked() {
	var oldestKey string
	var oldestExp time.Time
	first := true
	for k, exp := range g.entries {
		if first || exp.Before(oldestExp) {
			oldestKey = k
			oldestExp = exp
			first = false
		}
	}
	if !first {
		delete(g.entries, oldestKey)
	}
}

func payloadDigests(kind Kind, data []byte) []string {
	primary := payloadDigest(kind, data)
	if kind != KindText {
		return []string{primary}
	}
	// Normalize CRLF -> LF so Windows/macOS line-ending conversions still match.
	normalized := strings.ReplaceAll(string(data), "\r\n", "\n")
	if normalized == string(data) {
		return []string{primary}
	}
	return []string{primary, payloadDigest(kind, []byte(normalized))}
}

func payloadDigest(kind Kind, data []byte) string {
	h := sha256.New()
	_, _ = h.Write([]byte(kind))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write(data)
	return hex.EncodeToString(h.Sum(nil))
}

// IsExcludedSecretText mirrors ClipNestCore's sync key exclusion rule so a
// copied clipnest-key:... string is never captured into history or synced.
func IsExcludedSecretText(text string) bool {
	trimmed := strings.TrimSpace(text)
	return strings.HasPrefix(strings.ToLower(trimmed), "clipnest-key:")
}

// MakeImageThumbnail decodes PNG/JPEG bytes and produces a compact JPEG thumbnail.
func MakeImageThumbnail(imgBytes []byte) []byte {
	src, _, err := image.Decode(bytes.NewReader(imgBytes))
	if err != nil {
		return nil
	}
	return EncodeThumbnail(src)
}

// EncodeThumbnail resizes src using area/bilinear sampling to fit within
// ThumbnailMaxDimension and encodes it as JPEG.
func EncodeThumbnail(src image.Image) []byte {
	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw <= 0 || sh <= 0 {
		return nil
	}
	scale := 1.0
	if sw > ThumbnailMaxDimension || sh > ThumbnailMaxDimension {
		scale = math.Min(float64(ThumbnailMaxDimension)/float64(sw), float64(ThumbnailMaxDimension)/float64(sh))
	}
	dw := max(1, int(math.Round(float64(sw)*scale)))
	dh := max(1, int(math.Round(float64(sh)*scale)))

	dst := image.NewRGBA(image.Rect(0, 0, dw, dh))
	if dw == sw && dh == sh {
		draw.Draw(dst, dst.Bounds(), src, b.Min, draw.Src)
	} else {
		for y := 0; y < dh; y++ {
			sy := b.Min.Y + int(float64(y)/scale)
			if sy >= b.Max.Y {
				sy = b.Max.Y - 1
			}
			for x := 0; x < dw; x++ {
				sx := b.Min.X + int(float64(x)/scale)
				if sx >= b.Max.X {
					sx = b.Max.X - 1
				}
				dst.Set(x, y, src.At(sx, sy))
			}
		}
	}

	var out bytes.Buffer
	if err := jpeg.Encode(&out, dst, &jpeg.Options{Quality: 78}); err != nil {
		return nil
	}
	return out.Bytes()
}

// EncodePNG encodes an image.Image to PNG bytes.
func EncodePNG(img image.Image) ([]byte, error) {
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// EventFromFile inspects a dropped/copied local file path and classifies it as
// an image, video, or generic file event (respecting size caps).
func EventFromFile(path string) (Event, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() <= 0 {
		return Event{}, false
	}
	ext := strings.ToLower(filepath.Ext(path))
	name := filepath.Base(path)

	switch ext {
	case ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".webp":
		if info.Size() > MaxImageBytes {
			return Event{}, false
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return Event{}, false
		}
		mimeType := mimeFromExt(ext)
		thumb := MakeImageThumbnail(data)
		return Event{
			Kind:          KindImage,
			Data:          data,
			ThumbnailData: thumb,
			FileName:      name,
			MimeType:      mimeType,
			FilePath:      path,
		}, true

	case ".mp4", ".mov", ".m4v", ".webm", ".mkv", ".avi":
		if info.Size() > MaxVideoBytes {
			return Event{}, false
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return Event{}, false
		}
		return Event{
			Kind:     KindVideo,
			Data:     data,
			FileName: name,
			MimeType: mimeFromExt(ext),
			FilePath: path,
		}, true

	default:
		// Generic file metadata reference (or small file payload <= 10 MiB).
		var data []byte
		if info.Size() <= 10*1024*1024 {
			data, _ = os.ReadFile(path)
		}
		return Event{
			Kind:     KindFile,
			Text:     name,
			Data:     data,
			FileName: name,
			MimeType: "application/octet-stream",
			FilePath: path,
		}, true
	}
}

func mimeFromExt(ext string) string {
	switch ext {
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	case ".bmp":
		return "image/bmp"
	case ".mp4":
		return "video/mp4"
	case ".mov":
		return "video/quicktime"
	case ".m4v":
		return "video/x-m4v"
	case ".webm":
		return "video/webm"
	case ".mkv":
		return "video/x-matroska"
	case ".avi":
		return "video/x-msvideo"
	default:
		return "application/octet-stream"
	}
}
