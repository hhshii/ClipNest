//go:build windows

package clipboard

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	cfUnicodeText = 13
	cfDIB         = 8
	cfHDROP       = 15
	cfDIBV5       = 17

	gmemMoveable = 0x0002
	gmemZeroInit = 0x0040

	wmDestroy         = 0x0002
	wmClipboardUpdate = 0x031D
	wmQuit            = 0x0012

	hwndMessage = ^uintptr(2) // (HWND)-3
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")
	shell32  = windows.NewLazySystemDLL("shell32.dll")

	procRegisterClassExW              = user32.NewProc("RegisterClassExW")
	procCreateWindowExW               = user32.NewProc("CreateWindowExW")
	procDestroyWindow                 = user32.NewProc("DestroyWindow")
	procDefWindowProcW                = user32.NewProc("DefWindowProcW")
	procGetMessageW                   = user32.NewProc("GetMessageW")
	procTranslateMessage              = user32.NewProc("TranslateMessage")
	procDispatchMessageW              = user32.NewProc("DispatchMessageW")
	procPostMessageW                  = user32.NewProc("PostMessageW")
	procPostQuitMessage               = user32.NewProc("PostQuitMessage")
	procAddClipboardFormatListener    = user32.NewProc("AddClipboardFormatListener")
	procRemoveClipboardFormatListener = user32.NewProc("RemoveClipboardFormatListener")
	procOpenClipboard                 = user32.NewProc("OpenClipboard")
	procCloseClipboard                = user32.NewProc("CloseClipboard")
	procEmptyClipboard                = user32.NewProc("EmptyClipboard")
	procGetClipboardData              = user32.NewProc("GetClipboardData")
	procSetClipboardData              = user32.NewProc("SetClipboardData")
	procIsClipboardFormatAvailable    = user32.NewProc("IsClipboardFormatAvailable")
	procRegisterClipboardFormatW      = user32.NewProc("RegisterClipboardFormatW")
	procGetClipboardSequenceNumber    = user32.NewProc("GetClipboardSequenceNumber")

	procGetModuleHandleW = kernel32.NewProc("GetModuleHandleW")
	procGlobalAlloc      = kernel32.NewProc("GlobalAlloc")
	procGlobalLock       = kernel32.NewProc("GlobalLock")
	procGlobalUnlock     = kernel32.NewProc("GlobalUnlock")
	procGlobalSize       = kernel32.NewProc("GlobalSize")
	procGlobalFree       = kernel32.NewProc("GlobalFree")

	procDragQueryFileW = shell32.NewProc("DragQueryFileW")
)

type wndClassExW struct {
	Size       uint32
	Style      uint32
	WndProc    uintptr
	ClsExtra   int32
	WndExtra   int32
	Instance   uintptr
	Icon       uintptr
	Cursor     uintptr
	Background uintptr
	MenuName   *uint16
	ClassName  *uint16
	IconSm     uintptr
}

type winPoint struct {
	X, Y int32
}

type winMsg struct {
	HWND    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      winPoint
}

type dropFilesHeader struct {
	PFiles uint32
	Pt     winPoint
	FNC    int32
	FWide  int32
}

var (
	winMonitorRegistryMu sync.RWMutex
	winMonitorRegistry   = map[uintptr]*windowsMonitor{}

	winRegisterClassOnce sync.Once
	winClassAtom         uintptr
	winWndProcCallback   uintptr
)

type windowsMonitor struct {
	mu          sync.Mutex
	hwnd        uintptr
	started     bool
	stopped     bool
	paused      atomic.Bool
	onCopy      Handler
	guard       LoopGuard
	lastSeq     uint32
	cfPNG       uint32
	cfExclude   uint32
	cfNoHistory uint32
	done        chan struct{}
}

// NewMonitor creates the native Win32 AddClipboardFormatListener monitor.
func NewMonitor() Monitor {
	return &windowsMonitor{
		cfPNG:       registerClipboardFormat("PNG"),
		cfExclude:   registerClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"),
		cfNoHistory: registerClipboardFormat("CanIncludeInClipboardHistory"),
	}
}

func (m *windowsMonitor) Start(onCopy Handler) error {
	m.mu.Lock()
	if m.started {
		m.mu.Unlock()
		return nil
	}
	m.started = true
	m.onCopy = onCopy
	m.done = make(chan struct{})
	m.lastSeq = getClipboardSequenceNumber()
	m.mu.Unlock()

	ready := make(chan error, 1)
	go m.runMessageLoop(ready)
	return <-ready
}

func (m *windowsMonitor) Stop() {
	m.mu.Lock()
	if !m.started || m.stopped {
		m.mu.Unlock()
		return
	}
	m.stopped = true
	hwnd := m.hwnd
	done := m.done
	m.mu.Unlock()

	if hwnd != 0 {
		procPostMessageW.Call(hwnd, wmDestroy, 0, 0)
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
	}
}

func (m *windowsMonitor) SetPaused(paused bool) {
	m.paused.Store(paused)
}

func (m *windowsMonitor) IsPaused() bool {
	return m.paused.Load()
}

func (m *windowsMonitor) runMessageLoop(ready chan<- error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(m.done)

	hInstance, _, _ := procGetModuleHandleW.Call(0)
	className, err := windows.UTF16PtrFromString("ClipNestClipboardListenerClass")
	if err != nil {
		ready <- err
		return
	}

	winRegisterClassOnce.Do(func() {
		winWndProcCallback = syscall.NewCallback(clipWndProc)
		wc := wndClassExW{
			Size:      uint32(unsafe.Sizeof(wndClassExW{})),
			WndProc:   winWndProcCallback,
			Instance:  hInstance,
			ClassName: className,
		}
		winClassAtom, _, _ = procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	})
	if winClassAtom == 0 {
		ready <- errors.New("win32: RegisterClassExW failed")
		return
	}

	hwnd, _, callErr := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(className)),
		0,
		0,
		0, 0, 0, 0,
		hwndMessage,
		0,
		hInstance,
		0,
	)
	if hwnd == 0 {
		ready <- fmt.Errorf("win32: CreateWindowExW failed: %w", callErr)
		return
	}

	winMonitorRegistryMu.Lock()
	winMonitorRegistry[hwnd] = m
	winMonitorRegistryMu.Unlock()

	m.mu.Lock()
	m.hwnd = hwnd
	m.mu.Unlock()

	ok, _, addErr := procAddClipboardFormatListener.Call(hwnd)
	if ok == 0 {
		procDestroyWindow.Call(hwnd)
		ready <- fmt.Errorf("win32: AddClipboardFormatListener failed: %w", addErr)
		return
	}
	ready <- nil

	var msg winMsg
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg)))
	}

	procRemoveClipboardFormatListener.Call(hwnd)
	winMonitorRegistryMu.Lock()
	delete(winMonitorRegistry, hwnd)
	winMonitorRegistryMu.Unlock()
}

func clipWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case wmClipboardUpdate:
		winMonitorRegistryMu.RLock()
		m := winMonitorRegistry[hwnd]
		winMonitorRegistryMu.RUnlock()
		if m != nil {
			go m.handleClipboardUpdate()
		}
		return 0
	case wmDestroy:
		procPostQuitMessage.Call(0)
		return 0
	}
	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func (m *windowsMonitor) handleClipboardUpdate() {
	if m.paused.Load() {
		return
	}
	seq := getClipboardSequenceNumber()
	m.mu.Lock()
	if seq != 0 && seq == m.lastSeq {
		m.mu.Unlock()
		return
	}
	m.lastSeq = seq
	onCopy := m.onCopy
	m.mu.Unlock()
	if onCopy == nil {
		return
	}

	ev, ok := m.readCurrentEvent()
	if !ok {
		return
	}
	var guardPayload []byte
	if ev.Kind == KindText {
		guardPayload = []byte(ev.Text)
	} else {
		guardPayload = ev.Data
	}
	if m.guard.ShouldIgnore(ev.Kind, guardPayload) {
		return
	}
	onCopy(ev)
}

func (m *windowsMonitor) readCurrentEvent() (Event, bool) {
	if !openClipboardWithRetry(0) {
		return Event{}, false
	}
	defer procCloseClipboard.Call()

	// Respect Windows password manager concealed flags.
	if m.isClipboardConcealedLocked() {
		return Event{}, false
	}

	// 1. Check CF_HDROP (copied files, videos, or image files from Explorer).
	if isFormatAvailable(cfHDROP) {
		if paths := readHDROPLocked(); len(paths) > 0 {
			if ev, ok := EventFromFile(paths[0]); ok {
				return ev, true
			}
		}
	}

	// 2. Check PNG registered format or CF_DIBV5 / CF_DIB for screenshots & images.
	if m.cfPNG != 0 && isFormatAvailable(m.cfPNG) {
		if raw := readGlobalBytesLocked(m.cfPNG); len(raw) > 0 && len(raw) <= MaxImageBytes {
			return Event{
				Kind:          KindImage,
				Data:          raw,
				ThumbnailData: MakeImageThumbnail(raw),
				FileName:      "screenshot.png",
				MimeType:      "image/png",
			}, true
		}
	}
	for _, fmtID := range []uint32{cfDIBV5, cfDIB} {
		if isFormatAvailable(fmtID) {
			if raw := readGlobalBytesLocked(fmtID); len(raw) > 0 {
				if img, err := DecodeDIB(raw); err == nil {
					if pngBytes, err := EncodePNG(img); err == nil && len(pngBytes) <= MaxImageBytes {
						return Event{
							Kind:          KindImage,
							Data:          pngBytes,
							ThumbnailData: EncodeThumbnail(img),
							FileName:      "screenshot.png",
							MimeType:      "image/png",
						}, true
					}
				}
			}
		}
	}

	// 3. Check CF_UNICODETEXT.
	if isFormatAvailable(cfUnicodeText) {
		if text := readUnicodeTextLocked(); text != "" && !IsExcludedSecretText(text) {
			return Event{
				Kind: KindText,
				Text: text,
			}, true
		}
	}

	return Event{}, false
}

func (m *windowsMonitor) isClipboardConcealedLocked() bool {
	if m.cfExclude != 0 && isFormatAvailable(m.cfExclude) {
		return true
	}
	if m.cfNoHistory != 0 && isFormatAvailable(m.cfNoHistory) {
		raw := readGlobalBytesLocked(m.cfNoHistory)
		if len(raw) >= 4 && binary.LittleEndian.Uint32(raw[:4]) == 0 {
			return true
		}
	}
	return false
}

func (m *windowsMonitor) ReadText() (string, error) {
	if !openClipboardWithRetry(0) {
		return "", errors.New("win32: unable to open clipboard")
	}
	defer procCloseClipboard.Call()
	if !isFormatAvailable(cfUnicodeText) {
		return "", nil
	}
	return readUnicodeTextLocked(), nil
}

func (m *windowsMonitor) Write(req WriteRequest) error {
	if !openClipboardWithRetry(0) {
		return errors.New("win32: unable to open clipboard for write")
	}
	defer procCloseClipboard.Call()

	procEmptyClipboard.Call()

	switch req.Kind {
	case KindText:
		m.guard.MarkWritten(KindText, []byte(req.Text))
		u16, err := windows.UTF16FromString(req.Text)
		if err != nil {
			return err
		}
		buf := make([]byte, len(u16)*2)
		for i, v := range u16 {
			binary.LittleEndian.PutUint16(buf[i*2:], v)
		}
		if err := setGlobalBytesLocked(cfUnicodeText, buf); err != nil {
			return err
		}

	case KindImage:
		if len(req.ImagePNG) > 0 {
			m.guard.MarkWritten(KindImage, req.ImagePNG)
			if m.cfPNG != 0 {
				_ = setGlobalBytesLocked(m.cfPNG, req.ImagePNG)
			}
			if img, _, err := image.Decode(bytes.NewReader(req.ImagePNG)); err == nil {
				dib := EncodeDIB(img)
				if err := setGlobalBytesLocked(cfDIB, dib); err != nil {
					return err
				}
			}
		}
		if req.FilePath != "" {
			_ = setHDROPLocked([]string{req.FilePath})
		}

	case KindVideo, KindFile:
		if req.FilePath != "" {
			if data, err := EventFromFile(req.FilePath); err {
				_ = data
			}
			m.guard.MarkWritten(req.Kind, []byte(req.FilePath))
			if err := setHDROPLocked([]string{req.FilePath}); err != nil {
				return err
			}
		} else if req.Text != "" {
			m.guard.MarkWritten(KindText, []byte(req.Text))
			u16, _ := windows.UTF16FromString(req.Text)
			buf := make([]byte, len(u16)*2)
			for i, v := range u16 {
				binary.LittleEndian.PutUint16(buf[i*2:], v)
			}
			_ = setGlobalBytesLocked(cfUnicodeText, buf)
		}
	}

	if req.Concealed {
		zero := []byte{0, 0, 0, 0}
		if m.cfExclude != 0 {
			_ = setGlobalBytesLocked(m.cfExclude, zero)
		}
		if m.cfNoHistory != 0 {
			_ = setGlobalBytesLocked(m.cfNoHistory, zero)
		}
	}

	m.mu.Lock()
	m.lastSeq = getClipboardSequenceNumber()
	m.mu.Unlock()
	return nil
}

func openClipboardWithRetry(hwnd uintptr) bool {
	for i := 0; i < 8; i++ {
		ret, _, _ := procOpenClipboard.Call(hwnd)
		if ret != 0 {
			return true
		}
		time.Sleep(15 * time.Millisecond)
	}
	return false
}

func isFormatAvailable(format uint32) bool {
	ret, _, _ := procIsClipboardFormatAvailable.Call(uintptr(format))
	return ret != 0
}

func registerClipboardFormat(name string) uint32 {
	ptr, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return 0
	}
	ret, _, _ := procRegisterClipboardFormatW.Call(uintptr(unsafe.Pointer(ptr)))
	return uint32(ret)
}

func getClipboardSequenceNumber() uint32 {
	ret, _, _ := procGetClipboardSequenceNumber.Call()
	return uint32(ret)
}

func readGlobalBytesLocked(format uint32) []byte {
	h, _, _ := procGetClipboardData.Call(uintptr(format))
	if h == 0 {
		return nil
	}
	size, _, _ := procGlobalSize.Call(h)
	if size == 0 || size > MaxVideoBytes {
		return nil
	}
	ptr, _, _ := procGlobalLock.Call(h)
	if ptr == 0 {
		return nil
	}
	defer procGlobalUnlock.Call(h)
	src := unsafe.Slice((*byte)(unsafe.Pointer(ptr)), size)
	out := make([]byte, size)
	copy(out, src)
	return out
}

func readUnicodeTextLocked() string {
	raw := readGlobalBytesLocked(cfUnicodeText)
	if len(raw) < 2 {
		return ""
	}
	n := len(raw) / 2
	u16 := make([]uint16, n)
	for i := 0; i < n; i++ {
		u16[i] = binary.LittleEndian.Uint16(raw[i*2:])
	}
	return strings.TrimRight(windows.UTF16ToString(u16), "\x00")
}

func readHDROPLocked() []string {
	h, _, _ := procGetClipboardData.Call(uintptr(cfHDROP))
	if h == 0 {
		return nil
	}
	count, _, _ := procDragQueryFileW.Call(h, 0xFFFFFFFF, 0, 0)
	if count == 0 || count > 64 {
		return nil
	}
	paths := make([]string, 0, count)
	for i := uintptr(0); i < count; i++ {
		length, _, _ := procDragQueryFileW.Call(h, i, 0, 0)
		if length == 0 || length > 32768 {
			continue
		}
		buf := make([]uint16, length+1)
		procDragQueryFileW.Call(h, i, uintptr(unsafe.Pointer(&buf[0])), length+1)
		if p := windows.UTF16ToString(buf); p != "" {
			paths = append(paths, p)
		}
	}
	return paths
}

func setGlobalBytesLocked(format uint32, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	h, _, err := procGlobalAlloc.Call(gmemMoveable|gmemZeroInit, uintptr(len(data)))
	if h == 0 {
		return fmt.Errorf("win32: GlobalAlloc failed: %w", err)
	}
	ptr, _, lockErr := procGlobalLock.Call(h)
	if ptr == 0 {
		procGlobalFree.Call(h)
		return fmt.Errorf("win32: GlobalLock failed: %w", lockErr)
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(ptr)), len(data))
	copy(dst, data)
	procGlobalUnlock.Call(h)

	ret, _, setErr := procSetClipboardData.Call(uintptr(format), h)
	if ret == 0 {
		procGlobalFree.Call(h)
		return fmt.Errorf("win32: SetClipboardData(%d) failed: %w", format, setErr)
	}
	return nil
}

func setHDROPLocked(paths []string) error {
	hdrSize := int(unsafe.Sizeof(dropFilesHeader{}))
	var utf16Payload []uint16
	for _, p := range paths {
		u, err := windows.UTF16FromString(p)
		if err != nil {
			return err
		}
		utf16Payload = append(utf16Payload, u...)
	}
	utf16Payload = append(utf16Payload, 0) // double NUL terminator

	totalBytes := hdrSize + len(utf16Payload)*2
	buf := make([]byte, totalBytes)
	hdr := dropFilesHeader{
		PFiles: uint32(hdrSize),
		FWide:  1,
	}
	copy(buf[:hdrSize], unsafe.Slice((*byte)(unsafe.Pointer(&hdr)), hdrSize))
	for i, v := range utf16Payload {
		binary.LittleEndian.PutUint16(buf[hdrSize+i*2:], v)
	}
	return setGlobalBytesLocked(cfHDROP, buf)
}
