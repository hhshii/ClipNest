package store

import (
	"cmp"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

var (
	ErrInvalidFileName = errors.New("clipnest/store: invalid or unsafe media filename")
	mimeToExt          = map[string]string{
		"video/mp4": "mp4", "video/quicktime": "mov", "video/x-m4v": "m4v",
		"image/png": "png", "image/heic": "heic", "image/gif": "gif", "image/jpeg": "jpg", "image/webp": "webp",
	}
)

type MediaFileStore struct {
	mu      sync.Mutex
	baseDir string
}

func NewMediaFileStore(baseDir string) (*MediaFileStore, error) {
	abs, err := filepath.Abs(baseDir)
	return &MediaFileStore{baseDir: filepath.Clean(abs)}, err
}
func (m *MediaFileStore) BaseDir() string { return m.baseDir }

func (m *MediaFileStore) ValidatedPath(fileName string) (string, error) {
	t := strings.TrimSpace(fileName)
	if t == "" || t == "." || t == ".." || strings.ContainsAny(t, "/\\\x00") || filepath.Base(t) != t {
		return "", ErrInvalidFileName
	}
	cand := filepath.Clean(filepath.Join(m.baseDir, t))
	if rel, err := filepath.Rel(m.baseDir, cand); err != nil || rel == "." || rel == ".." ||
		strings.HasPrefix(rel, ".."+string(os.PathSeparator)) || filepath.IsAbs(rel) {
		return "", ErrInvalidFileName
	}
	return cand, nil
}

func (m *MediaFileStore) Save(data []byte, id, fileExtension string) (string, error) {
	fileName := cmp.Or(filterASCII(strings.TrimSpace(id), true), model.NewUUID()) + "." + sanitizeExtension(fileExtension)
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return "", err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return fileName, model.WriteFileAtomic(target, data, 0o600)
}

func (m *MediaFileStore) LoadData(fileName string) ([]byte, error) {
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return nil, err
	}
	return os.ReadFile(target)
}

func (m *MediaFileStore) Exists(fileName string) bool {
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return false
	}
	info, err := os.Stat(target)
	return err == nil && !info.IsDir()
}

func (m *MediaFileStore) Delete(fileName string) {
	if target, err := m.ValidatedPath(fileName); err == nil {
		m.mu.Lock()
		_ = os.Remove(target)
		m.mu.Unlock()
	}
}

func (m *MediaFileStore) PruneOrphans(referenced map[string]struct{}) {
	m.mu.Lock()
	defer m.mu.Unlock()
	entries, _ := os.ReadDir(m.baseDir)
	for _, e := range entries {
		if _, keep := referenced[e.Name()]; !e.IsDir() && !keep {
			_ = os.Remove(filepath.Join(m.baseDir, e.Name()))
		}
	}
}

func FileExtension(kind model.ClipContentKind, mimeType, fileName string) string {
	if ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(strings.TrimSpace(fileName))), "."); ext != "" {
		return sanitizeExtension(ext)
	}
	return cmp.Or(mimeToExt[strings.ToLower(strings.TrimSpace(mimeType))], model.If(kind == model.KindVideo, "mp4", model.If(kind == model.KindImage, "jpg", "bin")))
}

func sanitizeExtension(ext string) string {
	return cmp.Or(filterASCII(strings.ToLower(strings.Trim(ext, ". \t\r\n")), false), "bin")
}

func filterASCII(s string, allowID bool) string {
	return strings.Map(func(r rune) rune {
		return model.If((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || (allowID && ((r >= 'A' && r <= 'Z') || r == '-' || r == '_')), r, -1)
	}, s)
}
