package service

import (
	"context"
	"encoding/base64"
	"fmt"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/clipboard"
	"github.com/hhshii/ClipNest/Apps/ClipNestDesktop/internal/config"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/coordinator"
	corecrypto "github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/lan"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/relay"
	corestore "github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/store"
)

// PlatformHooks encapsulates OS/MyGo desktop actions so the service remains
// 100% unit-testable without launching a native window.
type PlatformHooks struct {
	SetOpenAtLogin func(enabled bool) error
	OpenAtLogin    func() bool
	RevealInFolder func(path string) error
	OpenExternal   func(url string) error
	BroadcastState func(state AppStateDTO)
	Quit           func()
	SyncTrayMenu   func(paused bool)
}

// Options configures optional overrides (primarily for unit tests).
type Options struct {
	DisableMDNS    bool
	LANTransport   coordinator.Transport
	RelayTransport coordinator.Transport
	BlobClient     coordinator.BlobClient
}

// ClipNestService is the Go service bound to MyGo (`mygo.BindAs("ClipNest", svc)`),
// backed directly by Packages/ClipNestCoreGo (`SyncCoordinator`, `E2EECrypto`,
// `FileClipStore`, `MediaFileStore`, `RelayTransport`, `LANTransport`).
type ClipNestService struct {
	mu                 sync.Mutex
	cfgStore           *config.Store
	clipStore          *corestore.FileClipStore
	mediaStore         *corestore.MediaFileStore
	prefsStore         *corestore.PreferencesStore
	coord              *coordinator.SyncCoordinator
	monitor            clipboard.Monitor
	hooks              PlatformHooks
	prefs              config.Preferences
	runtimeStatus      coordinator.RuntimeStatus
	statusText         string
	keyMismatchWarning bool
	hasInjectedBlob    bool
	inManualPull       bool
	ctx                context.Context
	cancel             context.CancelFunc
}

// New creates and initializes ClipNestService backed by Packages/ClipNestCoreGo.
func New(
	cfgStore *config.Store,
	monitor clipboard.Monitor,
	hooks PlatformHooks,
	opts Options,
) (*ClipNestService, error) {
	prefs, err := cfgStore.LoadPreferences()
	if err != nil {
		return nil, err
	}
	if hooks.OpenAtLogin != nil {
		prefs.StartOnLogin = hooks.OpenAtLogin()
	}

	dataDir := cfgStore.DataDir()
	clipStore := corestore.NewFileClipStore(filepath.Join(dataDir, "clips.json"), corestore.DefaultMaxUnpinnedItems)
	mediaStore, err := corestore.NewMediaFileStore(filepath.Join(dataDir, "Media"))
	if err != nil {
		return nil, fmt.Errorf("service: init media store: %w", err)
	}
	prefsStore := corestore.NewPreferencesStore(filepath.Join(dataDir, "sync-preferences.json"))

	// Seed CoreGo sync preferences from desktop config.
	syncPrefs := model.SyncPreferences{
		IsLANEnabled:          prefs.LANEnabled,
		IsRelayEnabled:        prefs.RelayEnabled,
		IsCloudKitEnabled:     false, // Apple-only
		RelayBaseURLString:    prefs.RelayURL,
		AutoCleanTrackingURLs: false,
		MaxHistoryCount:       corestore.DefaultMaxUnpinnedItems,
	}
	_ = prefsStore.Save(syncPrefs)

	// Wire our DPAPI-protected (Windows) / 0600-file (macOS/Linux) config.Store
	// directly as CoreGo's crypto.MutableKeyProvider.
	e2ee := corecrypto.New(cfgStore)

	ctx, cancel := context.WithCancel(context.Background())
	svc := &ClipNestService{
		cfgStore:        cfgStore,
		clipStore:       clipStore,
		mediaStore:      mediaStore,
		prefsStore:      prefsStore,
		monitor:         monitor,
		hooks:           hooks,
		prefs:           prefs,
		hasInjectedBlob: opts.BlobClient != nil,
		ctx:             ctx,
		cancel:          cancel,
	}

	coord, err := coordinator.New(coordinator.Config{
		DeviceID:                       prefs.DeviceID,
		DeviceName:                     prefs.DeviceName,
		Store:                          clipStore,
		MediaStore:                     mediaStore,
		PreferencesStore:               prefsStore,
		Preferences:                    &syncPrefs,
		Crypto:                         e2ee,
		LANTransport:                   opts.LANTransport,
		RelayTransport:                 opts.RelayTransport,
		BlobClient:                     opts.BlobClient,
		DisableMDNS:                    opts.DisableMDNS,
		OnRemoteItemReceivedWithSource: svc.handleRemoteItem,
		OnDiagnosticEvent:              svc.handleDiagnostic,
		OnStatusChanged:                svc.handleStatusChanged,
	})
	if err != nil {
		cancel()
		return nil, fmt.Errorf("service: init coordinator: %w", err)
	}

	svc.coord = coord
	svc.runtimeStatus = coord.RuntimeStatus()
	svc.statusText = "同步就绪：" + svc.activeChannelsSummaryLocked()
	return svc, nil
}

// Start begins clipboard monitoring and active CoreGo sync transports.
func (s *ClipNestService) Start() error {
	if s.monitor != nil {
		s.monitor.SetPaused(s.prefs.MonitoringPaused)
		if err := s.monitor.Start(s.handleLocalClipboardEvent); err != nil {
			s.setStatus(fmt.Sprintf("剪贴板监听启动失败：%v", err))
		}
	}
	if err := s.coord.Start(s.ctx); err != nil {
		s.setStatus(fmt.Sprintf("同步启动失败：%v", err))
		return err
	}
	s.mu.Lock()
	s.runtimeStatus = s.coord.RuntimeStatus()
	s.mu.Unlock()
	s.broadcastCurrentState()
	return nil
}

// Shutdown cleanly stops transports and clipboard monitoring.
func (s *ClipNestService) Shutdown() {
	s.cancel()
	if s.monitor != nil {
		s.monitor.Stop()
	}
	if s.coord != nil {
		s.coord.Stop()
	}
}

// GetState returns the full current UI snapshot.
func (s *ClipNestService) GetState() AppStateDTO {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotLocked("")
}

// GetStateFiltered returns the UI snapshot with items filtered by optional originDeviceID.
func (s *ClipNestService) GetStateFiltered(originDeviceID string) AppStateDTO {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotLocked(originDeviceID)
}

// GetItems returns clipboard items matching optional query, pinnedOnly, and originDeviceID filters.
func (s *ClipNestService) GetItems(query string, pinnedOnly bool, originDeviceID string) []ClipItemDTO {
	rawItems, _ := s.coord.RecentItemsFiltered(corestore.DefaultMaxUnpinnedItems, query, pinnedOnly, originDeviceID)
	dtos := make([]ClipItemDTO, 0, len(rawItems))
	for _, it := range rawItems {
		dtos = append(dtos, modelToDTO(it))
	}
	return dtos
}

// PullRecent manually fetches recent envelopes from Relay as a single backfill batch
// and updates UI status with one consolidated message.
func (s *ClipNestService) PullRecent() ActionResultDTO {
	s.mu.Lock()
	relayEnabled := s.prefs.RelayEnabled
	relayURL := s.prefs.RelayURL
	hasInjectedBlob := s.hasInjectedBlob
	s.mu.Unlock()

	if !relayEnabled && !hasInjectedBlob {
		msg := "请先在设置中开启 Relay 加密中继"
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	if _, err := relay.ParseBaseURL(relayURL); err != nil && !hasInjectedBlob {
		msg := "请先配置有效的 wss:// 或 https:// 中继地址"
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}

	s.mu.Lock()
	s.inManualPull = true
	s.mu.Unlock()

	pulled, err := s.coord.PullRecent(s.ctx)

	s.mu.Lock()
	s.inManualPull = false
	if err != nil {
		msg := fmt.Sprintf("拉取失败：%v", err)
		s.statusText = msg
		state := s.snapshotLocked("")
		s.mu.Unlock()
		s.broadcastCurrentState()
		return ActionResultDTO{OK: false, Message: msg, State: state}
	}
	s.keyMismatchWarning = false
	var msg string
	if len(pulled) == 0 {
		msg = "已是最新，暂无新的远程剪贴板记录"
	} else {
		msg = fmt.Sprintf("已拉取 %d 条远程记录", len(pulled))
	}
	s.statusText = msg
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: msg, State: state}
}

// SetChannelEnabled toggles LAN or Relay immediately, persists preferences,
// and applies the change live in CoreGo's SyncCoordinator.
func (s *ClipNestService) SetChannelEnabled(channel string, enabled bool) ActionResultDTO {
	ch := strings.ToLower(strings.TrimSpace(channel))
	var displayName string
	var err error
	switch ch {
	case "lan":
		displayName = "LAN 局域网直连"
		err = s.coord.SetLANEnabled(s.ctx, enabled)
	case "relay":
		displayName = "Relay 加密中继"
		err = s.coord.SetRelayEnabled(s.ctx, enabled)
	default:
		return ActionResultDTO{OK: false, Message: "未知同步通道", State: s.GetState()}
	}
	if err != nil {
		msg := fmt.Sprintf("切换 %s 失败：%v", displayName, err)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}

	s.mu.Lock()
	if ch == "lan" {
		s.prefs.LANEnabled = enabled
	} else {
		s.prefs.RelayEnabled = enabled
	}
	_ = s.cfgStore.SavePreferences(s.prefs)
	s.runtimeStatus = s.coord.RuntimeStatus()

	action := "已开启"
	if !enabled {
		action = "已关闭"
	}
	_, relayErr := relay.ParseBaseURL(s.prefs.RelayURL)
	switch {
	case ch == "relay" && enabled && relayErr != nil:
		s.statusText = "Relay 地址须使用 wss:// 或 https://"
	case s.activeChannelsSummaryLocked() == "仅本地模式":
		s.statusText = fmt.Sprintf("%s %s · 当前为仅本地模式", action, displayName)
	default:
		s.statusText = fmt.Sprintf("%s %s · %s", action, displayName, s.activeChannelsSummaryLocked())
	}
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: state.StatusText, State: state}
}

// SetRelayURL validates, persists, and applies a custom Relay endpoint URL.
func (s *ClipNestService) SetRelayURL(rawURL string) ActionResultDTO {
	trimmed := strings.TrimSpace(rawURL)
	if _, err := relay.ParseBaseURL(trimmed); err != nil {
		msg := "请输入有效的 wss:// 或 https:// 中继地址（明文仅限本机回环）"
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	if err := s.coord.SetRelayURL(s.ctx, trimmed); err != nil {
		msg := fmt.Sprintf("更新 Relay 地址失败：%v", err)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}

	s.mu.Lock()
	s.prefs.RelayURL = trimmed
	_ = s.cfgStore.SavePreferences(s.prefs)
	s.runtimeStatus = s.coord.RuntimeStatus()
	s.statusText = "已更新中继服务器地址并重连"
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: state.StatusText, State: state}
}

// ResetRelayURL restores the default Cloudflare Workers Relay URL.
func (s *ClipNestService) ResetRelayURL() ActionResultDTO {
	if err := s.coord.ResetRelayURL(s.ctx); err != nil {
		msg := fmt.Sprintf("恢复默认 Relay 失败：%v", err)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	s.mu.Lock()
	s.prefs.RelayURL = model.DefaultRelayURLFromEnv()
	_ = s.cfgStore.SavePreferences(s.prefs)
	s.runtimeStatus = s.coord.RuntimeStatus()
	s.statusText = "已恢复默认中继服务器地址"
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: state.StatusText, State: state}
}

// ApplyPassphrase derives a new 256-bit master key via PBKDF2-HMAC-SHA256
// (600,000 iterations) in CoreGo, persists it, and reconnects rooms.
func (s *ClipNestService) ApplyPassphrase(passphrase string) ActionResultDTO {
	trimmed := strings.TrimSpace(passphrase)
	const minPassphraseLength = 8
	if len([]rune(trimmed)) < minPassphraseLength {
		msg := fmt.Sprintf("口令长度至少需要 %d 个字符", minPassphraseLength)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	if err := s.coord.ApplyPassphrase(s.ctx, trimmed); err != nil {
		msg := fmt.Sprintf("应用同步口令失败：%v", err)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}

	s.mu.Lock()
	s.keyMismatchWarning = false
	s.runtimeStatus = s.coord.RuntimeStatus()
	s.statusText = "已通过同步口令派生新密钥，房间指纹：" + s.coord.RoomFingerprint()
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: state.StatusText, State: state}
}

// CopySyncKey exports `clipnest-key:<base64>` to the OS clipboard with the
// concealed/private flag so password managers and ClipNest history ignore it.
func (s *ClipNestService) CopySyncKey() ActionResultDTO {
	keyText, err := s.coord.ExportSyncKey()
	if err != nil {
		msg := fmt.Sprintf("导出同步密钥失败：%v", err)
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	if s.monitor != nil {
		if err := s.monitor.Write(clipboard.WriteRequest{
			Kind:      clipboard.KindText,
			Text:      keyText,
			Concealed: true,
		}); err != nil {
			msg := fmt.Sprintf("复制同步密钥失败：%v", err)
			s.setStatus(msg)
			return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
		}
	}
	msg := "同步密钥已私密复制（不会进入剪贴板历史）"
	s.setStatus(msg)
	return ActionResultDTO{OK: true, Message: msg, State: s.GetState()}
}

// ImportSyncKey imports a `clipnest-key:...` pairing secret either from the
// provided string or directly from the OS clipboard when manualKey is empty.
func (s *ClipNestService) ImportSyncKey(manualKey string) ActionResultDTO {
	raw := strings.TrimSpace(manualKey)
	if raw == "" && s.monitor != nil {
		text, err := s.monitor.ReadText()
		if err != nil {
			msg := fmt.Sprintf("读取剪贴板失败：%v", err)
			s.setStatus(msg)
			return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
		}
		raw = strings.TrimSpace(text)
	}
	if raw == "" {
		msg := "剪贴板中未检测到同步密钥"
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}
	if err := s.coord.ImportMasterKey(s.ctx, raw); err != nil {
		msg := "同步密钥格式无效，请检查 clipnest-key: 密钥"
		s.setStatus(msg)
		return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
	}

	s.mu.Lock()
	s.keyMismatchWarning = false
	s.runtimeStatus = s.coord.RuntimeStatus()
	s.statusText = "已导入同步密钥，房间指纹：" + s.coord.RoomFingerprint()
	state := s.snapshotLocked("")
	s.mu.Unlock()

	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, Message: state.StatusText, State: state}
}

// CopyRoomFingerprint copies the 8-char room fingerprint to the OS clipboard.
func (s *ClipNestService) CopyRoomFingerprint() ActionResultDTO {
	fp := s.coord.RoomFingerprint()
	if s.monitor != nil {
		_ = s.monitor.Write(clipboard.WriteRequest{
			Kind: clipboard.KindText,
			Text: fp,
		})
	}
	msg := "已复制房间指纹：" + fp
	s.setStatus(msg)
	return ActionResultDTO{OK: true, Message: msg, State: s.GetState()}
}

// CopyItem writes a history item back onto the OS clipboard for instant paste
// without mutating its original creator or re-pushing it to peers.
func (s *ClipNestService) CopyItem(id string) ActionResultDTO {
	item, ok := s.findItem(id)
	if !ok {
		return ActionResultDTO{OK: false, Message: "记录不存在", State: s.GetState()}
	}

	// Suppress local echo before writing to OS clipboard so this history copy
	// is never re-captured with local origin or re-pushed.
	s.coord.SuppressLocalEcho(item)

	if s.monitor != nil {
		req := clipboard.WriteRequest{Kind: clipboard.KindText}
		if item.Text != nil {
			req.Text = *item.Text
		}
		switch item.Kind {
		case model.KindImage:
			req.Kind = clipboard.KindImage
			if path, err := s.coord.EnsureLocalMediaPath(s.ctx, item); err == nil && path != "" {
				req.FilePath = path
				if item.LocalMediaFileName != nil {
					if data, err := s.mediaStore.LoadData(*item.LocalMediaFileName); err == nil {
						req.ImagePNG = data
					}
				}
			}
			if len(req.ImagePNG) == 0 && len(item.PayloadData) > 0 {
				req.ImagePNG = item.PayloadData
			}
		case model.KindVideo:
			req.Kind = clipboard.KindVideo
			if path, err := s.coord.EnsureLocalMediaPath(s.ctx, item); err == nil && path != "" {
				req.FilePath = path
			}
		case model.KindFile:
			req.Kind = clipboard.KindFile
			if path, err := s.coord.EnsureLocalMediaPath(s.ctx, item); err == nil && path != "" {
				req.FilePath = path
			}
		}
		if err := s.monitor.Write(req); err != nil {
			msg := fmt.Sprintf("写入剪贴板失败：%v", err)
			s.setStatus(msg)
			return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
		}
	}

	shortcut := "Ctrl+V"
	if runtime.GOOS == "darwin" {
		shortcut = "Cmd+V"
	}
	msg := fmt.Sprintf("已复制到剪贴板，可直接 %s 粘贴", shortcut)
	s.setStatus(msg)
	return ActionResultDTO{OK: true, Message: msg, State: s.GetState()}
}

// TogglePin toggles the pinned status of a clipboard item and syncs the change across devices.
func (s *ClipNestService) TogglePin(id string) ActionResultDTO {
	item, err := s.coord.TogglePinAndSync(s.ctx, id)
	ok := err == nil && item != nil
	s.broadcastCurrentState()
	return ActionResultDTO{OK: ok, State: s.GetState()}
}

// DeleteItem marks an item as deleted, broadcasts its tombstone across devices, and prunes orphaned media files.
func (s *ClipNestService) DeleteItem(id string) ActionResultDTO {
	if err := s.coord.DeleteAndSync(s.ctx, id); err != nil {
		return ActionResultDTO{OK: false, Message: err.Error(), State: s.GetState()}
	}
	s.coord.PruneOrphanMediaFiles()
	s.setStatus("已删除剪贴板记录")
	return ActionResultDTO{OK: true, State: s.GetState()}
}

// RevealItem shows the local media file in Windows Explorer / macOS Finder.
func (s *ClipNestService) RevealItem(id string) ActionResultDTO {
	item, ok := s.findItem(id)
	if !ok {
		return ActionResultDTO{OK: false, Message: "记录不存在", State: s.GetState()}
	}
	path, err := s.coord.EnsureLocalMediaPath(s.ctx, item)
	if err != nil || path == "" {
		return ActionResultDTO{OK: false, Message: "本地暂无媒体文件", State: s.GetState()}
	}
	if s.hooks.RevealInFolder != nil {
		if err := s.hooks.RevealInFolder(path); err != nil {
			return ActionResultDTO{OK: false, Message: err.Error(), State: s.GetState()}
		}
	}
	return ActionResultDTO{OK: true, State: s.GetState()}
}

// OpenURL opens an http(s) URL in the default OS browser.
func (s *ClipNestService) OpenURL(rawURL string) {
	trimmed := strings.TrimSpace(rawURL)
	if !strings.HasPrefix(trimmed, "http://") && !strings.HasPrefix(trimmed, "https://") {
		return
	}
	if s.hooks.OpenExternal != nil {
		_ = s.hooks.OpenExternal(trimmed)
	}
}

// SetMonitoringPaused pauses or resumes automatic clipboard capture.
func (s *ClipNestService) SetMonitoringPaused(paused bool) ActionResultDTO {
	s.mu.Lock()
	s.prefs.MonitoringPaused = paused
	_ = s.cfgStore.SavePreferences(s.prefs)
	if paused {
		s.statusText = "已暂停剪贴板监听"
	} else {
		s.statusText = "监听已恢复 · " + s.activeChannelsSummaryLocked()
	}
	s.mu.Unlock()

	if s.monitor != nil {
		s.monitor.SetPaused(paused)
	}
	if s.hooks.SyncTrayMenu != nil {
		s.hooks.SyncTrayMenu(paused)
	}
	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, State: s.GetState()}
}

// SetStartOnLogin updates OS autostart registration and persists the setting.
func (s *ClipNestService) SetStartOnLogin(enabled bool) ActionResultDTO {
	if s.hooks.SetOpenAtLogin != nil {
		if err := s.hooks.SetOpenAtLogin(enabled); err != nil {
			msg := fmt.Sprintf("设置开机启动失败：%v", err)
			s.setStatus(msg)
			return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
		}
	}
	s.mu.Lock()
	s.prefs.StartOnLogin = enabled
	_ = s.cfgStore.SavePreferences(s.prefs)
	if enabled {
		s.statusText = "已开启开机自动启动"
	} else {
		s.statusText = "已关闭开机自动启动"
	}
	s.mu.Unlock()
	s.broadcastCurrentState()
	return ActionResultDTO{OK: true, State: s.GetState()}
}

// Quit exits the desktop application cleanly.
func (s *ClipNestService) Quit() {
	if s.hooks.Quit != nil {
		s.hooks.Quit()
	}
}

func (s *ClipNestService) handleLocalClipboardEvent(ev clipboard.Event) {
	if ev.Kind == clipboard.KindText && model.IsExcludedSecretText(ev.Text) {
		return
	}

	var (
		report coordinator.DeliveryReport
		err    error
		prefix string
	)
	switch ev.Kind {
	case clipboard.KindText:
		report, err = s.coord.CaptureLocalText(s.ctx, ev.Text, nil)
	case clipboard.KindImage:
		prefix = "图片"
		report, err = s.coord.CaptureLocalImage(s.ctx, ev.Data, ev.ThumbnailData, ev.FileName, ev.MimeType, nil)
	case clipboard.KindVideo:
		prefix = "视频"
		report, err = s.coord.CaptureLocalVideo(s.ctx, ev.Data, ev.ThumbnailData, ev.FileName, ev.MimeType, nil)
	case clipboard.KindFile:
		prefix = "文件"
		if len(ev.Data) > 0 {
			report, err = s.coord.CaptureLocalMedia(s.ctx, model.KindFile, ev.Data, nil, ev.FileName, ev.MimeType, nil, nil)
		} else {
			report, err = s.coord.CaptureLocalText(s.ctx, ev.FileName, nil)
		}
	default:
		return
	}

	if err != nil {
		s.setStatus(fmt.Sprintf("%s同步失败：%v", prefix, err))
		return
	}
	if report.Suppressed {
		return
	}

	s.setStatus(s.deliveryStatusText(report, prefix))
}

func (s *ClipNestService) deliveryStatusText(report coordinator.DeliveryReport, prefix string) string {
	if len(report.RealtimeChannelsUsed) > 0 {
		names := make([]string, 0, len(report.RealtimeChannelsUsed))
		for _, ch := range report.RealtimeChannelsUsed {
			names = append(names, strings.ToUpper(string(ch)))
		}
		sort.Strings(names)
		return fmt.Sprintf("%s已同步至 %s", prefix, strings.Join(names, "+"))
	}
	s.mu.Lock()
	summary := s.activeChannelsSummaryLocked()
	s.mu.Unlock()
	if summary == "仅本地模式" {
		return fmt.Sprintf("%s已保存到本地（仅本地模式）", prefix)
	}
	return fmt.Sprintf("%s已保存到本地（等待通道连接）", prefix)
}

const backfillAutoCopyMaxAge = 2 * time.Minute

func (s *ClipNestService) handleRemoteItem(item model.ClipItem, channel model.SyncChannelKind, source coordinator.ReceiveSource) {
	if item.IsDeleted() {
		s.broadcastCurrentState()
		return
	}
	if !item.CanUseContent(time.Now()) {
		return
	}

	s.mu.Lock()
	manualPull := s.inManualPull
	s.mu.Unlock()

	shouldWrite := false
	if s.monitor != nil && !s.monitor.IsPaused() {
		switch source {
		case coordinator.ReceiveSourceRealtime:
			shouldWrite = true
		case coordinator.ReceiveSourceBackfill:
			if manualPull {
				shouldWrite = true
			} else {
				// On automatic backfill (e.g. WS reconnect replay), only write to clipboard
				// if this single newest item is fresh (<= 2m old) AND strictly newer than
				// the latest local clip.
				age := time.Since(item.CreatedAt.Time)
				latestLocal := s.latestLocalCreatedAt()
				if age <= backfillAutoCopyMaxAge && (latestLocal.IsZero() || item.CreatedAt.Time.After(latestLocal)) {
					shouldWrite = true
				}
			}
		}
	}

	if shouldWrite {
		s.coord.SuppressLocalEcho(item)
		s.writeItemToClipboard(item)
	}

	if manualPull {
		// PullRecent sets one consolidated status message and broadcasts state once.
		return
	}

	s.mu.Lock()
	s.keyMismatchWarning = false
	if source == coordinator.ReceiveSourceBackfill {
		s.statusText = fmt.Sprintf("已经 %s 同步来自 %s 的历史记录", strings.ToUpper(string(channel)), item.OriginDeviceName)
	} else {
		s.statusText = fmt.Sprintf("刚经 %s 收到来自 %s", strings.ToUpper(string(channel)), item.OriginDeviceName)
	}
	s.mu.Unlock()
	s.broadcastCurrentState()
}

func (s *ClipNestService) writeItemToClipboard(item model.ClipItem) {
	if s.monitor == nil {
		return
	}
	switch item.Kind {
	case model.KindImage:
		if item.LocalMediaFileName != nil {
			if full, err := s.mediaStore.ValidatedPath(*item.LocalMediaFileName); err == nil {
				raw, _ := s.mediaStore.LoadData(*item.LocalMediaFileName)
				_ = s.monitor.Write(clipboard.WriteRequest{
					Kind:     clipboard.KindImage,
					ImagePNG: raw,
					FilePath: full,
				})
			}
		}
	case model.KindVideo, model.KindFile:
		if item.LocalMediaFileName != nil {
			if full, err := s.mediaStore.ValidatedPath(*item.LocalMediaFileName); err == nil {
				_ = s.monitor.Write(clipboard.WriteRequest{
					Kind:     clipboard.Kind(item.Kind),
					FilePath: full,
				})
			}
		}
	default:
		if item.Text != nil && *item.Text != "" {
			_ = s.monitor.Write(clipboard.WriteRequest{
				Kind: clipboard.KindText,
				Text: *item.Text,
			})
		}
	}
}

func (s *ClipNestService) latestLocalCreatedAt() time.Time {
	localItems, err := s.coord.RecentItemsFiltered(0, "", false, s.prefs.DeviceID)
	if err != nil || len(localItems) == 0 {
		return time.Time{}
	}
	var latest time.Time
	for _, it := range localItems {
		if it.CreatedAt.Time.After(latest) {
			latest = it.CreatedAt.Time
		}
	}
	return latest
}

func (s *ClipNestService) handleDiagnostic(ev coordinator.DiagnosticEvent) {
	s.mu.Lock()
	switch ev.Kind {
	case coordinator.DiagDecryptionFailed:
		s.keyMismatchWarning = true
		s.statusText = "收到无法解密的同步消息，请确认多设备房间指纹/同步口令一致"
	case coordinator.DiagMediaReady:
		s.statusText = "远程媒体已解密下载完成，可直接粘贴"
	case coordinator.DiagMediaTransferFailed:
		s.statusText = "媒体传输失败：" + ev.Reason
	}
	s.mu.Unlock()
	s.broadcastCurrentState()
}

func (s *ClipNestService) handleStatusChanged(st coordinator.RuntimeStatus) {
	s.mu.Lock()
	s.runtimeStatus = st
	s.mu.Unlock()
	s.broadcastCurrentState()
}

func (s *ClipNestService) findItem(id string) (model.ClipItem, bool) {
	items, err := s.coord.RecentItems(corestore.DefaultMaxUnpinnedItems, "", false)
	if err != nil {
		return model.ClipItem{}, false
	}
	for _, it := range items {
		if it.ID == id {
			return it, true
		}
	}
	return model.ClipItem{}, false
}

func (s *ClipNestService) setStatus(msg string) {
	s.mu.Lock()
	s.statusText = msg
	s.mu.Unlock()
	s.broadcastCurrentState()
}

func (s *ClipNestService) broadcastCurrentState() {
	if s.hooks.BroadcastState != nil {
		s.hooks.BroadcastState(s.GetState())
	}
}

func (s *ClipNestService) activeChannelsSummaryLocked() string {
	var parts []string
	if s.prefs.LANEnabled {
		parts = append(parts, "LAN")
	}
	if _, err := relay.ParseBaseURL(s.prefs.RelayURL); s.prefs.RelayEnabled && err == nil {
		parts = append(parts, "Relay")
	}
	if len(parts) == 0 {
		return "仅本地模式"
	}
	return strings.Join(parts, " · ")
}

func (s *ClipNestService) snapshotLocked(originDeviceID string) AppStateDTO {
	rawItems, _ := s.coord.RecentItemsFiltered(corestore.DefaultMaxUnpinnedItems, "", false, originDeviceID)
	dtos := make([]ClipItemDTO, 0, len(rawItems))
	for _, it := range rawItems {
		dtos = append(dtos, modelToDTO(it))
	}

	rawDevices, _ := s.coord.KnownDevices()
	deviceDTOs := make([]DeviceSummaryDTO, 0, len(rawDevices))
	for _, d := range rawDevices {
		deviceDTOs = append(deviceDTOs, DeviceSummaryDTO{
			DeviceID:   d.DeviceID,
			DeviceName: d.DeviceName,
			ItemCount:  d.ItemCount,
			LastSeenAt: d.LastSeenAt.UTC().Format(time.RFC3339),
			IsLocal:    strings.EqualFold(d.DeviceID, s.prefs.DeviceID),
		})
	}

	_, relayErr := relay.ParseBaseURL(s.prefs.RelayURL)
	relayValid := relayErr == nil

	lanDetail := "已关闭"
	if s.prefs.LANEnabled {
		switch s.runtimeStatus.LANState {
		case lan.StateConnected:
			lanDetail = "已连接"
		case lan.StateUnsupportedTLSPSK:
			lanDetail = "mDNS 发现中（等待配对）"
		case lan.StateDiscovering:
			lanDetail = "等待同网设备"
		default:
			if s.runtimeStatus.LANConnected {
				lanDetail = "已连接"
			} else {
				lanDetail = "等待同网设备"
			}
		}
	}

	relayDetail := "已关闭"
	if s.prefs.RelayEnabled {
		if !relayValid {
			relayDetail = "地址无效"
		} else if s.runtimeStatus.RelayConnected {
			relayDetail = "已连接"
		} else {
			relayDetail = "连接中"
		}
	}

	return AppStateDTO{
		Items:   dtos,
		Devices: deviceDTOs,
		Channels: ChannelStatusDTO{
			LANEnabled:     s.prefs.LANEnabled,
			LANConnected:   s.prefs.LANEnabled && s.runtimeStatus.LANConnected,
			LANDetail:      lanDetail,
			RelayEnabled:   s.prefs.RelayEnabled,
			RelayConnected: s.prefs.RelayEnabled && relayValid && s.runtimeStatus.RelayConnected,
			RelayURLValid:  relayValid,
			RelayDetail:    relayDetail,
		},
		Settings: SettingsDTO{
			LANEnabled:       s.prefs.LANEnabled,
			RelayEnabled:     s.prefs.RelayEnabled,
			RelayURL:         s.prefs.RelayURL,
			DefaultRelayURL:  model.DefaultRelayURLFromEnv(),
			StartOnLogin:     s.prefs.StartOnLogin,
			MonitoringPaused: s.prefs.MonitoringPaused,
			DeviceID:         s.prefs.DeviceID,
			DeviceName:       s.prefs.DeviceName,
			Platform:         runtime.GOOS,
		},
		RoomFingerprint:       s.coord.RoomFingerprint(),
		StatusText:            s.statusText,
		KeyMismatchWarning:    s.keyMismatchWarning,
		ActiveChannelsSummary: s.activeChannelsSummaryLocked(),
	}
}

func modelToDTO(it model.ClipItem) ClipItemDTO {
	var text string
	if it.Text != nil {
		text = *it.Text
	}
	var fileName, mimeType string
	if it.MediaFileName != nil {
		fileName = *it.MediaFileName
	}
	if it.MediaMimeType != nil {
		mimeType = *it.MediaMimeType
	}
	var byteSize int
	if it.MediaByteSize != nil {
		byteSize = *it.MediaByteSize
	} else if len(it.PayloadData) > 0 {
		byteSize = len(it.PayloadData)
	}

	var thumbURL string
	if len(it.ThumbnailData) > 0 {
		thumbURL = "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(it.ThumbnailData)
	}
	var exp string
	if it.ExpiresAt != nil {
		exp = it.ExpiresAt.Time.UTC().Format(time.RFC3339)
	}

	return ClipItemDTO{
		ID:               it.ID,
		Kind:             string(it.Kind),
		Text:             text,
		DisplayPreview:   displayPreview(it, byteSize),
		ThumbnailDataURL: thumbURL,
		MediaFileName:    fileName,
		MediaMimeType:    mimeType,
		MediaByteSize:    byteSize,
		FormattedSize:    formatBytes(byteSize),
		HasLocalMedia:    it.LocalMediaFileName != nil && *it.LocalMediaFileName != "",
		OriginDeviceID:   it.OriginDeviceID,
		OriginDeviceName: it.OriginDeviceName,
		IsPinned:         it.IsPinned,
		CreatedAt:        it.CreatedAt.Time.UTC().Format(time.RFC3339),
		UpdatedAt:        it.UpdatedAt.Time.UTC().Format(time.RFC3339),
		ExpiresAt:        exp,
	}
}

func displayPreview(it model.ClipItem, byteSize int) string {
	if it.Text != nil {
		if trimmed := strings.TrimSpace(*it.Text); trimmed != "" {
			return trimmed
		}
	}
	sz := formatBytes(byteSize)
	switch it.Kind {
	case model.KindImage:
		if sz != "" {
			return fmt.Sprintf("[图片 · %s]", sz)
		}
		return "[图片]"
	case model.KindVideo:
		name := "视频"
		if it.MediaFileName != nil && *it.MediaFileName != "" {
			name = *it.MediaFileName
		}
		if sz != "" {
			return fmt.Sprintf("[%s · %s]", name, sz)
		}
		return fmt.Sprintf("[%s]", name)
	case model.KindFile:
		if it.MediaFileName != nil && *it.MediaFileName != "" {
			return *it.MediaFileName
		}
		return "[文件]"
	case model.KindColor:
		return "[颜色]"
	case model.KindURL:
		return "[链接]"
	default:
		return "[空文本]"
	}
}

func formatBytes(n int) string {
	if n <= 0 {
		return ""
	}
	const kb = 1024.0
	const mb = 1024.0 * 1024.0
	if float64(n) >= mb {
		return fmt.Sprintf("%.1f MB", float64(n)/mb)
	}
	if float64(n) >= kb {
		return fmt.Sprintf("%.0f KB", float64(n)/kb)
	}
	return fmt.Sprintf("%d B", n)
}
