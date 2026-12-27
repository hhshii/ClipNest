//go:build windows

package clipboard

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	cfUnicodeText, cfDIB, cfHDROP, cfDIBV5 = 13, 8, 15, 17
	gmemMoveable, gmemZeroInit             = 0x0002, 0x0040
	wmClose, wmClipboardUpdate             = 0x0010, 0x031D
	hwndMessage                            = ^uintptr(2) // (HWND)-3
)

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")
	shell32  = windows.NewLazySystemDLL("shell32.dll")
	ntdll    = windows.NewLazySystemDLL("ntdll.dll")

	u32 = struct {
		registerClass, createWindow, destroyWindow, defWndProc, getMsg, translateMsg, dispatchMsg,
		postMsg, postQuit, addListener, removeListener, openClip, closeClip, emptyClip, getClipData,
		setClipData, isFmtAvail, registerFmt, getSeq *windows.LazyProc
	}{
		user32.NewProc("RegisterClassExW"), user32.NewProc("CreateWindowExW"), user32.NewProc("DestroyWindow"),
		user32.NewProc("DefWindowProcW"), user32.NewProc("GetMessageW"), user32.NewProc("TranslateMessage"),
		user32.NewProc("DispatchMessageW"), user32.NewProc("PostMessageW"), user32.NewProc("PostQuitMessage"),
		user32.NewProc("AddClipboardFormatListener"), user32.NewProc("RemoveClipboardFormatListener"),
		user32.NewProc("OpenClipboard"), user32.NewProc("CloseClipboard"), user32.NewProc("EmptyClipboard"),
		user32.NewProc("GetClipboardData"), user32.NewProc("SetClipboardData"),
		user32.NewProc("IsClipboardFormatAvailable"), user32.NewProc("RegisterClipboardFormatW"),
		user32.NewProc("GetClipboardSequenceNumber"),
	}
	k32 = struct{ getMod, gAlloc, gLock, gUnlock, gSize, gFree *windows.LazyProc }{
		kernel32.NewProc("GetModuleHandleW"), kernel32.NewProc("GlobalAlloc"), kernel32.NewProc("GlobalLock"),
		kernel32.NewProc("GlobalUnlock"), kernel32.NewProc("GlobalSize"), kernel32.NewProc("GlobalFree"),
	}
	procMoveMemory     = ntdll.NewProc("RtlMoveMemory")
	procDragQueryFileW = shell32.NewProc("DragQueryFileW")

	winMonMu     sync.RWMutex
	winMonReg    = map[uintptr]*windowsMonitor{}
	winRegOnce   sync.Once
	winClassAtom uintptr
	winWndProcCB uintptr
)

type (
	winPoint        struct{ X, Y int32 }
	dropFilesHeader struct {
		PFiles     uint32
		Pt         winPoint
		FNC, FWide int32
	}
	// Exact Win32 MSG ABI layout (do not reorder fields).
	winMsg struct {
		HWND    uintptr
		Message uint32
		WParam  uintptr
		LParam  uintptr
		Time    uint32
		Pt      winPoint
	}
	// Exact Win32 WNDCLASSEXW ABI layout.
	wndClassExW struct {
		Size, Style                        uint32
		WndProc                            uintptr
		ClsExtra, WndExtra                 int32
		Instance, Icon, Cursor, Background uintptr
		MenuName, ClassName                *uint16
		IconSm                             uintptr
	}
	windowsMonitor struct {
		mu                            sync.Mutex
		hwnd                          uintptr
		started, stopped              bool
		paused                        atomic.Bool
		onCopy                        Handler
		guard                         LoopGuard
		lastSeq                       uint32
		cfPNG, cfExclude, cfNoHistory uint32
		done                          chan struct{}
	}
)

func NewMonitor() Monitor {
	return &windowsMonitor{
		cfPNG:       registerClipboardFormat("PNG"),
		cfExclude:   registerClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"),
		cfNoHistory: registerClipboardFormat("CanIncludeInClipboardHistory"),
	}
}

func (m *windowsMonitor) SetPaused(paused bool) { m.paused.Store(paused) }
func (m *windowsMonitor) IsPaused() bool        { return m.paused.Load() }

func (m *windowsMonitor) Start(onCopy Handler) error {
	m.mu.Lock()
	if m.started {
		m.mu.Unlock()
		return nil
	}
	m.started, m.onCopy, m.done, m.lastSeq = true, onCopy, make(chan struct{}), getClipboardSeq()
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
	hwnd, done := m.hwnd, m.done
	m.mu.Unlock()
	if hwnd != 0 {
		u32.postMsg.Call(hwnd, wmClose, 0, 0)
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
	}
}

func (m *windowsMonitor) runMessageLoop(ready chan<- error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer func() {
		m.mu.Lock()
		m.hwnd, m.started, m.stopped = 0, false, false
		close(m.done)
		m.mu.Unlock()
	}()

	hInst, _, _ := k32.getMod.Call(0)
	cls, err := windows.UTF16PtrFromString("ClipNestClipboardListenerClass")
	if err != nil {
		ready <- err
		return
	}
	winRegOnce.Do(func() {
		winWndProcCB = syscall.NewCallback(clipWndProc)
		wc := wndClassExW{Size: uint32(unsafe.Sizeof(wndClassExW{})), WndProc: winWndProcCB, Instance: hInst, ClassName: cls}
		winClassAtom, _, _ = u32.registerClass.Call(uintptr(unsafe.Pointer(&wc)))
	})
	if winClassAtom == 0 {
		ready <- errors.New("win32: RegisterClassExW failed")
		return
	}
	hwnd, _, callErr := u32.createWindow.Call(0, uintptr(unsafe.Pointer(cls)), 0, 0, 0, 0, 0, 0, hwndMessage, 0, hInst, 0)
	if hwnd == 0 {
		ready <- fmt.Errorf("win32: CreateWindowExW failed: %w", callErr)
		return
	}
	winMonMu.Lock()
	winMonReg[hwnd] = m
	winMonMu.Unlock()
	defer func() { winMonMu.Lock(); delete(winMonReg, hwnd); winMonMu.Unlock() }()
	defer u32.destroyWindow.Call(hwnd)

	m.mu.Lock()
	m.hwnd = hwnd
	stopped := m.stopped
	m.mu.Unlock()
	if stopped {
		ready <- errors.New("win32: listener stopped during startup")
		return
	}
	if ok, _, addErr := u32.addListener.Call(hwnd); ok == 0 {
		ready <- fmt.Errorf("win32: AddClipboardFormatListener failed: %w", addErr)
		return
	}
	defer u32.removeListener.Call(hwnd)
	ready <- nil

	var msg winMsg
	for {
		if ret, _, _ := u32.getMsg.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0); int32(ret) <= 0 {
			return
		}
		u32.translateMsg.Call(uintptr(unsafe.Pointer(&msg)))
		u32.dispatchMsg.Call(uintptr(unsafe.Pointer(&msg)))
	}
}

func clipWndProc(hwnd uintptr, msg uint32, wParam, lParam uintptr) uintptr {
	switch msg {
	case wmClipboardUpdate:
		winMonMu.RLock()
		m := winMonReg[hwnd]
		winMonMu.RUnlock()
		if m != nil {
			go m.handleClipboardUpdate()
		}
		return 0
	case wmClose:
		u32.postQuit.Call(0)
		return 0
	}
	ret, _, _ := u32.defWndProc.Call(hwnd, uintptr(msg), wParam, lParam)
	return ret
}

func (m *windowsMonitor) handleClipboardUpdate() {
	if m.paused.Load() {
		return
	}
	seq := getClipboardSeq()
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
	payload := ev.Data
	if ev.Kind == KindText {
		payload = []byte(ev.Text)
	}
	if !m.guard.ShouldIgnore(ev.Kind, payload) {
		onCopy(ev)
	}
}

func (m *windowsMonitor) readCurrentEvent() (Event, bool) {
	if !openClipboardWithRetry(0) {
		return Event{}, false
	}
	defer closeClipboard()
	if m.isConcealedLocked() {
		return Event{}, false
	}
	if isFmtAvail(cfHDROP) {
		if paths := readHDROPLocked(); len(paths) > 0 {
			if ev, ok := EventFromFile(paths[0]); ok {
				return ev, true
			}
		}
	}
	if m.cfPNG != 0 && isFmtAvail(m.cfPNG) {
		if raw := readGlobalBytesLocked(m.cfPNG); len(raw) > 0 && len(raw) <= MaxImageBytes {
			return Event{Kind: KindImage, Data: raw, ThumbnailData: MakeImageThumbnail(raw), FileName: "screenshot.png", MimeType: "image/png"}, true
		}
	}
	for _, fmtID := range [2]uint32{cfDIBV5, cfDIB} {
		if isFmtAvail(fmtID) {
			if img, err := DecodeDIB(readGlobalBytesLocked(fmtID)); err == nil {
				if pngBytes, err := EncodePNG(img); err == nil && len(pngBytes) <= MaxImageBytes {
					return Event{Kind: KindImage, Data: pngBytes, ThumbnailData: EncodeThumbnail(img), FileName: "screenshot.png", MimeType: "image/png"}, true
				}
			}
		}
	}
	if isFmtAvail(cfUnicodeText) {
		if text := readUnicodeTextLocked(); text != "" && !IsExcludedSecretText(text) {
			return Event{Kind: KindText, Text: text}, true
		}
	}
	return Event{}, false
}

func (m *windowsMonitor) isConcealedLocked() bool {
	if m.cfExclude != 0 && isFmtAvail(m.cfExclude) {
		return true
	}
	if m.cfNoHistory != 0 && isFmtAvail(m.cfNoHistory) {
		raw := readGlobalBytesLocked(m.cfNoHistory)
		return len(raw) >= 4 && binary.LittleEndian.Uint32(raw[:4]) == 0
	}
	return false
}

func (m *windowsMonitor) ReadText() (string, error) {
	if !openClipboardWithRetry(0) {
		return "", errors.New("win32: unable to open clipboard")
	}
	defer closeClipboard()
	if !isFmtAvail(cfUnicodeText) {
		return "", nil
	}
	return readUnicodeTextLocked(), nil
}

func (m *windowsMonitor) Write(req WriteRequest) error {
	m.mu.Lock()
	owner, stopped := m.hwnd, m.stopped
	m.mu.Unlock()
	if owner == 0 || stopped {
		return errors.New("win32: clipboard listener unavailable")
	}
	// Prepare payloads before taking clipboard ownership.
	var text, dib, files []byte
	var err error
	if req.Kind == KindText || ((req.Kind == KindFile || req.Kind == KindVideo) && req.FilePath == "" && req.Text != "") {
		units, err := windows.UTF16FromString(req.Text)
		if err != nil {
			return err
		}
		text = unsafe.Slice((*byte)(unsafe.Pointer(&units[0])), len(units)*2)
	}
	if req.Kind == KindImage && len(req.ImagePNG) > 0 {
		if img, _, decErr := image.Decode(bytes.NewReader(req.ImagePNG)); decErr == nil {
			dib = EncodeDIB(img)
		} else if req.FilePath == "" {
			return decErr
		}
	}
	if req.Kind != KindText && req.FilePath != "" {
		if files, err = encodeHDROP(req.FilePath); err != nil {
			return err
		}
	}
	if len(text)+len(dib)+len(files) == 0 {
		return errors.New("win32: no clipboard content available")
	}
	if req.Concealed && (m.cfExclude == 0 || m.cfNoHistory == 0) {
		return errors.New("win32: private clipboard format unavailable")
	}

	if !openClipboardWithRetry(owner) {
		return errors.New("win32: unable to open clipboard for write")
	}
	defer closeClipboard()
	if ok, _, err := u32.emptyClip.Call(); ok == 0 {
		return fmt.Errorf("win32: EmptyClipboard failed: %w", err)
	}
	if req.Concealed {
		for _, f := range [2]uint32{m.cfExclude, m.cfNoHistory} {
			if err := setGlobalBytesLocked(f, make([]byte, 4)); err != nil {
				return err
			}
		}
	}
	if len(text) > 0 {
		if err := setGlobalBytesLocked(cfUnicodeText, text); err != nil {
			return err
		}
		m.guard.MarkWritten(KindText, []byte(req.Text))
	}
	if len(dib) > 0 {
		if m.cfPNG != 0 && bytes.HasPrefix(req.ImagePNG, []byte("\x89PNG\r\n\x1a\n")) {
			_ = setGlobalBytesLocked(m.cfPNG, req.ImagePNG)
		}
		if err := setGlobalBytesLocked(cfDIB, dib); err != nil {
			return err
		}
		m.guard.MarkWritten(KindImage, req.ImagePNG)
	}
	if len(files) > 0 {
		if err := setGlobalBytesLocked(cfHDROP, files); err != nil && len(dib) == 0 {
			return err
		}
		if len(dib) == 0 {
			m.guard.MarkWrittenFile(req.Kind, req.FilePath)
		}
	}
	m.mu.Lock()
	m.lastSeq = getClipboardSeq()
	m.mu.Unlock()
	return nil
}

// Win32 clipboard ownership is thread-affine; pin OS thread across Open/Close.
func openClipboardWithRetry(hwnd uintptr) bool {
	for range 8 {
		runtime.LockOSThread()
		if ret, _, _ := u32.openClip.Call(hwnd); ret != 0 {
			return true
		}
		runtime.UnlockOSThread()
		time.Sleep(15 * time.Millisecond)
	}
	return false
}

func closeClipboard() { u32.closeClip.Call(); runtime.UnlockOSThread() }
func isFmtAvail(format uint32) bool {
	ret, _, _ := u32.isFmtAvail.Call(uintptr(format))
	return ret != 0
}
func getClipboardSeq() uint32 { ret, _, _ := u32.getSeq.Call(); return uint32(ret) }

func registerClipboardFormat(name string) uint32 {
	ptr, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return 0
	}
	ret, _, _ := u32.registerFmt.Call(uintptr(unsafe.Pointer(ptr)))
	return uint32(ret)
}

func readGlobalBytesLocked(format uint32) []byte {
	h, _, _ := u32.getClipData.Call(uintptr(format))
	if h == 0 {
		return nil
	}
	size, _, _ := k32.gSize.Call(h)
	if size == 0 || size > MaxVideoBytes {
		return nil
	}
	ptr, _, _ := k32.gLock.Call(h)
	if ptr == 0 {
		return nil
	}
	defer k32.gUnlock.Call(h)
	out := make([]byte, size)
	procMoveMemory.Call(uintptr(unsafe.Pointer(&out[0])), ptr, size)
	return out
}

func readUnicodeTextLocked() string {
	raw := readGlobalBytesLocked(cfUnicodeText)
	if len(raw) < 2 {
		return ""
	}
	return windows.UTF16ToString(unsafe.Slice((*uint16)(unsafe.Pointer(&raw[0])), len(raw)/2))
}

func readHDROPLocked() []string {
	h, _, _ := u32.getClipData.Call(uintptr(cfHDROP))
	if h == 0 {
		return nil
	}
	count, _, _ := procDragQueryFileW.Call(h, 0xFFFFFFFF, 0, 0)
	if count == 0 || count > 64 {
		return nil
	}
	paths := make([]string, 0, count)
	for i := range count {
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
	h, _, err := k32.gAlloc.Call(gmemMoveable|gmemZeroInit, uintptr(len(data)))
	if h == 0 {
		return fmt.Errorf("win32: GlobalAlloc failed: %w", err)
	}
	ptr, _, lockErr := k32.gLock.Call(h)
	if ptr == 0 {
		k32.gFree.Call(h)
		return fmt.Errorf("win32: GlobalLock failed: %w", lockErr)
	}
	procMoveMemory.Call(ptr, uintptr(unsafe.Pointer(&data[0])), uintptr(len(data)))
	k32.gUnlock.Call(h)
	if ret, _, setErr := u32.setClipData.Call(uintptr(format), h); ret == 0 {
		k32.gFree.Call(h)
		return fmt.Errorf("win32: SetClipboardData(%d) failed: %w", format, setErr)
	}
	return nil
}

func encodeHDROP(path string) ([]byte, error) {
	units, err := windows.UTF16FromString(path)
	if err != nil {
		return nil, err
	}
	hdrSize := int(unsafe.Sizeof(dropFilesHeader{}))
	buf := make([]byte, hdrSize+(len(units)+1)*2)
	hdr := dropFilesHeader{PFiles: uint32(hdrSize), FWide: 1}
	copy(buf, unsafe.Slice((*byte)(unsafe.Pointer(&hdr)), hdrSize))
	copy(buf[hdrSize:], unsafe.Slice((*byte)(unsafe.Pointer(&units[0])), len(units)*2))
	return buf, nil
}
