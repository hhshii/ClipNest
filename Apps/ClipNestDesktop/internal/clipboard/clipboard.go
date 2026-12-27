package clipboard

import (
	"bytes"
	"cmp"
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	MaxImageBytes              = 25 * 1024 * 1024
	MaxVideoBytes              = 100 * 1024 * 1024
	ThumbnailMaxDimension      = 240
	DefaultLoopGuardTTL        = 30 * time.Second
	DefaultLoopGuardMaxEntries = 64
)

type Kind string

const (
	KindText  Kind = "text"
	KindImage Kind = "image"
	KindVideo Kind = "video"
	KindFile  Kind = "file"
)

type (
	Event struct {
		Kind                               Kind
		Text, FileName, MimeType, FilePath string
		Data, ThumbnailData                []byte
	}
	WriteRequest struct {
		Kind           Kind
		Text, FilePath string
		ImagePNG       []byte
		Concealed      bool
	}
	Handler func(Event)
	Monitor interface {
		Start(onCopy Handler) error
		Stop()
		SetPaused(paused bool)
		IsPaused() bool
		Write(req WriteRequest) error
		ReadText() (string, error)
	}
	LoopGuard struct {
		set        model.TTLSet
		TTL        time.Duration
		MaxEntries int
	}
)

var extMime = map[string]string{
	".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif",
	".webp": "image/webp", ".bmp": "image/bmp", ".mp4": "video/mp4", ".mov": "video/quicktime",
	".m4v": "video/x-m4v", ".webm": "video/webm", ".mkv": "video/x-matroska", ".avi": "video/x-msvideo",
}

func (g *LoopGuard) MarkWritten(kind Kind, data []byte) {
	ttl, limit := g.TTL, g.MaxEntries
	if ttl <= 0 {
		ttl = DefaultLoopGuardTTL
	}
	if limit <= 0 {
		limit = DefaultLoopGuardMaxEntries
	}
	g.set.Add(payloadDigests(kind, data), ttl, limit)
}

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

func (g *LoopGuard) ShouldIgnore(kind Kind, data []byte) bool {
	return g.set.Contains(payloadDigests(kind, data))
}

func payloadDigests(kind Kind, data []byte) []string {
	digest := func(b []byte) string {
		buf := make([]byte, len(kind)+1+len(b))
		copy(buf, kind)
		copy(buf[len(kind)+1:], b)
		return model.SHA256Hex(buf)
	}
	primary := digest(data)
	if kind != KindText || !bytes.Contains(data, []byte("\r\n")) {
		return []string{primary}
	}
	return []string{primary, digest(bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n")))}
}

func IsExcludedSecretText(text string) bool { return model.IsExcludedSecretText(text) }

func MakeImageThumbnail(imgBytes []byte) []byte {
	src, _, err := image.Decode(bytes.NewReader(imgBytes))
	if err != nil {
		return nil
	}
	return EncodeThumbnail(src)
}

func EncodeThumbnail(src image.Image) []byte {
	b := src.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw <= 0 || sh <= 0 {
		return nil
	}
	scale := min(1.0, float64(ThumbnailMaxDimension)/float64(sw), float64(ThumbnailMaxDimension)/float64(sh))
	dw, dh := max(1, int(math.Round(float64(sw)*scale))), max(1, int(math.Round(float64(sh)*scale)))
	dst := image.NewRGBA(image.Rect(0, 0, dw, dh))
	if dw == sw && dh == sh {
		draw.Draw(dst, dst.Bounds(), src, b.Min, draw.Src)
	} else {
		for y := range dh {
			sy := min(b.Min.Y+int(float64(y)/scale), b.Max.Y-1)
			for x := range dw {
				dst.Set(x, y, src.At(min(b.Min.X+int(float64(x)/scale), b.Max.X-1), sy))
			}
		}
	}
	var out bytes.Buffer
	if jpeg.Encode(&out, dst, &jpeg.Options{Quality: 78}) != nil {
		return nil
	}
	return out.Bytes()
}

func EncodePNG(img image.Image) ([]byte, error) {
	var buf bytes.Buffer
	err := png.Encode(&buf, img)
	return buf.Bytes(), err
}

func EventFromFile(path string) (Event, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() <= 0 {
		return Event{}, false
	}
	name, mime := filepath.Base(path), extMime[strings.ToLower(filepath.Ext(path))]
	if strings.HasPrefix(mime, "image/") || strings.HasPrefix(mime, "video/") {
		isImg := strings.HasPrefix(mime, "image/")
		limit := int64(MaxVideoBytes)
		kind := KindVideo
		if isImg {
			limit, kind = MaxImageBytes, KindImage
		}
		if info.Size() > limit {
			return Event{}, false
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return Event{}, false
		}
		var thumb []byte
		if isImg {
			thumb = MakeImageThumbnail(data)
		}
		return Event{Kind: kind, Data: data, ThumbnailData: thumb, FileName: name, MimeType: mime, FilePath: path}, true
	}
	var data []byte
	if info.Size() <= 10*1024*1024 {
		data, _ = os.ReadFile(path)
	}
	return Event{Kind: KindFile, Text: name, Data: data, FileName: name, MimeType: cmp.Or(mime, "application/octet-stream"), FilePath: path}, true
}
