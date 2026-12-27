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

func NewMonitor() Monitor                    { return &mygoMonitor{} }
func (m *mygoMonitor) SetPaused(paused bool) { m.paused.Store(paused) }
func (m *mygoMonitor) IsPaused() bool        { return m.paused.Load() }

func (m *mygoMonitor) Start(onCopy Handler) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.started {
		return nil
	}
	m.started, m.onCopy = true, onCopy
	m.off = mygo.Clipboard.OnChanged(func() { go m.handleChange() })
	return nil
}

func (m *mygoMonitor) Stop() {
	m.mu.Lock()
	off := m.off
	m.off, m.started = nil, false
	m.mu.Unlock()
	if off != nil {
		off()
	}
}

func (m *mygoMonitor) emit(onCopy Handler, ev Event) {
	payload := ev.Data
	if ev.Kind == KindText {
		payload = []byte(ev.Text)
	}
	if !m.guard.ShouldIgnore(ev.Kind, payload) {
		onCopy(ev)
	}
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
	for _, f := range mygo.Clipboard.AvailableFormats() {
		if lf := strings.ToLower(f); strings.Contains(lf, "concealed") || strings.Contains(lf, "transient") || strings.Contains(lf, "passwordmanager") {
			return
		}
	}
	formats := mygo.Clipboard.Formats()
	if slices.Contains(formats, transfer.FileList) || slices.Contains(formats, transfer.URIList) {
		if files, err := mygo.Clipboard.ReadFiles(); err == nil && len(files) > 0 {
			if ev, ok := EventFromFile(files[0]); ok {
				m.emit(onCopy, ev)
				return
			}
		}
	}
	if slices.Contains(formats, transfer.PNG) {
		if raw, err := mygo.Clipboard.ReadFormat(transfer.PNG); err == nil && len(raw) > 0 && len(raw) <= MaxImageBytes {
			m.emit(onCopy, Event{Kind: KindImage, Data: raw, ThumbnailData: MakeImageThumbnail(raw), FileName: "screenshot.png", MimeType: "image/png"})
			return
		}
	}
	if slices.Contains(formats, transfer.Text) {
		if raw, err := mygo.Clipboard.ReadFormat(transfer.Text); err == nil {
			if text := string(raw); strings.TrimSpace(text) != "" && !IsExcludedSecretText(text) {
				m.emit(onCopy, Event{Kind: KindText, Text: text})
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

func (m *mygoMonitor) writeText(text string, opts mygo.ClipboardOptions) error {
	m.guard.MarkWritten(KindText, []byte(text))
	return mygo.Clipboard.Write(transfer.TextData(text), opts)
}

func (m *mygoMonitor) writeFile(kind Kind, path string, opts mygo.ClipboardOptions) error {
	m.guard.MarkWrittenFile(kind, path)
	data, err := transfer.FileData(path)
	if err != nil {
		return err
	}
	return mygo.Clipboard.Write(data, opts)
}

func (m *mygoMonitor) Write(req WriteRequest) error {
	opts := mygo.ClipboardOptions{Concealed: req.Concealed}
	switch req.Kind {
	case KindText:
		return m.writeText(req.Text, opts)
	case KindImage:
		if len(req.ImagePNG) > 0 {
			m.guard.MarkWritten(KindImage, req.ImagePNG)
			if req.FilePath != "" {
				m.guard.MarkWrittenFile(KindImage, req.FilePath)
			}
			return mygo.Clipboard.Write(transfer.New(transfer.NewItem(transfer.Bytes(transfer.PNG, req.ImagePNG))), opts)
		}
		if req.FilePath != "" {
			return m.writeFile(KindImage, req.FilePath, opts)
		}
	case KindVideo, KindFile:
		if req.FilePath != "" {
			return m.writeFile(req.Kind, req.FilePath, opts)
		}
		if req.Text != "" {
			return m.writeText(req.Text, opts)
		}
	}
	return nil
}
