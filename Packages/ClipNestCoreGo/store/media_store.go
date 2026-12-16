package store

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/hhshii/clip-nest/Packages/ClipNestCoreGo/model"
)

var (
	ErrInvalidFileName = errors.New("clipnest/store: invalid or unsafe media filename")
)

// MediaFileStore persists detached image/video/file payloads in a dedicated Media/ directory
// with strict path-traversal guards matching Swift MediaFileStore.
type MediaFileStore struct {
	mu      sync.Mutex
	baseDir string
}

// NewMediaFileStore creates a MediaFileStore rooted at baseDir.
func NewMediaFileStore(baseDir string) (*MediaFileStore, error) {
	abs, err := filepath.Abs(baseDir)
	if err != nil {
		return nil, err
	}
	return &MediaFileStore{baseDir: filepath.Clean(abs)}, nil
}

// BaseDir returns the cleaned absolute base directory path.
func (m *MediaFileStore) BaseDir() string {
	return m.baseDir
}

// ValidatedPath returns a safe absolute file path strictly inside BaseDir,
// blocking `/`, `\`, `.`, `..`, NUL bytes, and any path escaping BaseDir.
func (m *MediaFileStore) ValidatedPath(fileName string) (string, error) {
	trimmed := strings.TrimSpace(fileName)
	if trimmed == "" ||
		trimmed == "." ||
		trimmed == ".." ||
		strings.ContainsAny(trimmed, "/\\\x00") ||
		filepath.Base(trimmed) != trimmed {
		return "", ErrInvalidFileName
	}
	candidate := filepath.Clean(filepath.Join(m.baseDir, trimmed))
	rel, err := filepath.Rel(m.baseDir, candidate)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) || filepath.IsAbs(rel) {
		return "", ErrInvalidFileName
	}
	return candidate, nil
}

// Save writes raw binary data atomically to `<id>.<ext>` inside BaseDir and returns the filename.
func (m *MediaFileStore) Save(data []byte, id string, fileExtension string) (string, error) {
	ext := sanitizeExtension(fileExtension)
	cleanID := sanitizeID(id)
	if cleanID == "" {
		cleanID = model.NewUUID()
	}
	fileName := cleanID + "." + ext
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return "", err
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if err := writeFileAtomic(target, data, 0o600); err != nil {
		return "", err
	}
	return fileName, nil
}

// LoadData reads raw bytes for a validated media filename.
func (m *MediaFileStore) LoadData(fileName string) ([]byte, error) {
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return nil, err
	}
	return os.ReadFile(target)
}

// Exists reports whether a validated media filename exists on disk.
func (m *MediaFileStore) Exists(fileName string) bool {
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return false
	}
	info, err := os.Stat(target)
	return err == nil && !info.IsDir()
}

// Delete removes a validated media file from disk if present.
func (m *MediaFileStore) Delete(fileName string) {
	target, err := m.ValidatedPath(fileName)
	if err != nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	_ = os.Remove(target)
}

// PruneOrphans removes files in BaseDir not present in referencedFileNames.
func (m *MediaFileStore) PruneOrphans(referencedFileNames map[string]struct{}) {
	m.mu.Lock()
	defer m.mu.Unlock()
	entries, err := os.ReadDir(m.baseDir)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if _, keep := referencedFileNames[name]; !keep {
			_ = os.Remove(filepath.Join(m.baseDir, name))
		}
	}
}

// FileExtension determines the appropriate file extension matching Swift MediaFileStore.fileExtension.
func FileExtension(kind model.ClipContentKind, mimeType string, fileName string) string {
	if ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(strings.TrimSpace(fileName))), "."); ext != "" {
		return sanitizeExtension(ext)
	}
	switch strings.ToLower(strings.TrimSpace(mimeType)) {
	case "video/mp4":
		return "mp4"
	case "video/quicktime":
		return "mov"
	case "video/x-m4v":
		return "m4v"
	case "image/png":
		return "png"
	case "image/heic":
		return "heic"
	case "image/gif":
		return "gif"
	case "image/jpeg":
		return "jpg"
	case "image/webp":
		return "webp"
	}
	switch kind {
	case model.KindVideo:
		return "mp4"
	case model.KindImage:
		return "jpg"
	default:
		return "bin"
	}
}

func sanitizeExtension(ext string) string {
	trimmed := strings.ToLower(strings.Trim(ext, ". \t\r\n"))
	var b strings.Builder
	for i := 0; i < len(trimmed); i++ {
		ch := trimmed[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
			b.WriteByte(ch)
		}
	}
	if b.Len() == 0 {
		return "bin"
	}
	return b.String()
}

func sanitizeID(id string) string {
	trimmed := strings.TrimSpace(id)
	var b strings.Builder
	for i := 0; i < len(trimmed); i++ {
		ch := trimmed[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' {
			b.WriteByte(ch)
		}
	}
	return b.String()
}
