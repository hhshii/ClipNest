//go:build !windows

package clipboard

import (
	"slices"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/transfer"
)

type mygoMonitor struct {
	mu      sync.Mutex
	started bool
	paused  atomic.Bool
	off     func()
	onCopy  Handler
	guard   LoopGuard
}

// NewMonitor creates a clipboard monitor backed by MyGo's native clipboard API
// (NSPasteboard on macOS, GtkClipboard on Linux).
func NewMonitor() Monitor {
	return &mygoMonitor{}
}

func (m *mygoMonitor) Start(onCopy Handler) error {
	m.mu.Lock()
	if m.started {
		m.mu.Unlock()
		return nil
	}
	m.started = true
	m.onCopy = onCopy
	m.off = mygo.Clipboard.OnChanged(func() {
		go m.handleChange()
	})
	m.mu.Unlock()
	return nil
}

func (m *mygoMonitor) Stop() {
	m.mu.Lock()
	off := m.off
	m.off = nil
	m.started = false
	m.mu.Unlock()
	if off != nil {
		off()
	}
}

func (m *mygoMonitor) SetPaused(paused bool) {
	m.paused.Store(paused)
}

func (m *mygoMonitor) IsPaused() bool {
	return m.paused.Load()
}

func (m *mygoMonitor) handleChange() {
	if m.paused.Load() {
		return
	}
	m.mu.Lock()
	onCopy := m.onCopy
	m.mu.Unlock()
	if onCopy == nil {
		return
	}

	// Skip concealed / password-manager pasteboard items on macOS/Linux.
	for _, f := range mygo.Clipboard.AvailableFormats() {
		lf := strings.ToLower(f)
		if strings.Contains(lf, "concealed") || strings.Contains(lf, "transient") || strings.Contains(lf, "passwordmanager") {
			return
		}
	}

	formats := mygo.Clipboard.Formats()

	// 1. Files (Finder / file manager copies)
	if slices.Contains(formats, transfer.FileList) || slices.Contains(formats, transfer.URIList) {
		if files, err := mygo.Clipboard.ReadFiles(); err == nil && len(files) > 0 {
			if ev, ok := EventFromFile(files[0]); ok {
				if !m.guard.ShouldIgnore(ev.Kind, ev.Data) {
					onCopy(ev)
				}
				return
			}
		}
	}

	// 2. Images (PNG / TIFF converted to PNG by MyGo)
	if slices.Contains(formats, transfer.PNG) {
		if pngBytes, err := mygo.Clipboard.ReadFormat(transfer.PNG); err == nil && len(pngBytes) > 0 && len(pngBytes) <= MaxImageBytes {
			if !m.guard.ShouldIgnore(KindImage, pngBytes) {
				onCopy(Event{
					Kind:          KindImage,
					Data:          pngBytes,
					ThumbnailData: MakeImageThumbnail(pngBytes),
					FileName:      "screenshot.png",
					MimeType:      "image/png",
				})
			}
			return
		}
	}

	// 3. Plain text
	if slices.Contains(formats, transfer.Text) {
		if raw, err := mygo.Clipboard.ReadFormat(transfer.Text); err == nil {
			text := string(raw)
			if strings.TrimSpace(text) != "" && !IsExcludedSecretText(text) {
				if !m.guard.ShouldIgnore(KindText, raw) {
					onCopy(Event{
						Kind: KindText,
						Text: text,
					})
				}
			}
		}
	}
}

func (m *mygoMonitor) ReadText() (string, error) {
	raw, err := mygo.Clipboard.ReadFormat(transfer.Text)
	if err != nil {
		return "", nil
	}
	return string(raw), nil
}

func (m *mygoMonitor) Write(req WriteRequest) error {
	opts := mygo.ClipboardOptions{Concealed: req.Concealed}
	switch req.Kind {
	case KindText:
		m.guard.MarkWritten(KindText, []byte(req.Text))
		return mygo.Clipboard.Write(transfer.TextData(req.Text), opts)

	case KindImage:
		if len(req.ImagePNG) > 0 {
			m.guard.MarkWritten(KindImage, req.ImagePNG)
			if req.FilePath != "" {
				m.guard.MarkWrittenFile(KindImage, req.FilePath)
			}
			reps := []transfer.Representation{transfer.Bytes(transfer.PNG, req.ImagePNG)}
			return mygo.Clipboard.Write(transfer.New(transfer.NewItem(reps...)), opts)
		}
		if req.FilePath != "" {
			m.guard.MarkWrittenFile(KindImage, req.FilePath)
			data, err := transfer.FileData(req.FilePath)
			if err != nil {
				return err
			}
			return mygo.Clipboard.Write(data, opts)
		}
		return nil

	case KindVideo, KindFile:
		if req.FilePath != "" {
			m.guard.MarkWrittenFile(req.Kind, req.FilePath)
			data, err := transfer.FileData(req.FilePath)
			if err != nil {
				return err
			}
			return mygo.Clipboard.Write(data, opts)
		}
		if req.Text != "" {
			m.guard.MarkWritten(KindText, []byte(req.Text))
			return mygo.Clipboard.Write(transfer.TextData(req.Text), opts)
		}
		return nil
	}
	return nil
}
