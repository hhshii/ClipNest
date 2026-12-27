package service

import (
	"cmp"
	"context"
	"encoding/base64"
	"fmt"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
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

const backfillAutoCopyMaxAge = 2 * time.Minute

type (
	PlatformHooks struct {
		SetOpenAtLogin func(enabled bool) error
		OpenAtLogin    func() bool
		RevealInFolder func(path string) error
		OpenExternal   func(url string) error
		BroadcastState func(state AppStateDTO)
		Quit           func()
		SyncTrayMenu   func(paused bool)
	}
	Options struct {
		DisableMDNS                  bool
		LANTransport, RelayTransport coordinator.Transport
		BlobClient                   coordinator.BlobClient
	}
	ClipNestService struct {
		mu                                  sync.Mutex
		cfgStore                            *config.Store
		clipStore                           *corestore.FileClipStore
		mediaStore                          *corestore.MediaFileStore
		coord                               *coordinator.SyncCoordinator
		monitor                             clipboard.Monitor
		hooks                               PlatformHooks
		prefs                               config.Preferences
		runtimeStatus                       coordinator.RuntimeStatus
		statusText                          string
		keyMismatchWarning, hasInjectedBlob bool
		inManualPull                        atomic.Bool
		ctx                                 context.Context
		cancel                              context.CancelFunc
	}
)

func New(cfgStore *config.Store, monitor clipboard.Monitor, hooks PlatformHooks, opts Options) (*ClipNestService, error) {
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
	syncPrefs := model.SyncPreferences{IsLANEnabled: prefs.LANEnabled, IsRelayEnabled: prefs.RelayEnabled, RelayBaseURLString: prefs.RelayURL, MaxHistoryCount: corestore.DefaultMaxUnpinnedItems}
	_ = prefsStore.Save(syncPrefs)
	ctx, cancel := context.WithCancel(context.Background())
	svc := &ClipNestService{
		cfgStore: cfgStore, clipStore: clipStore, mediaStore: mediaStore, monitor: monitor,
		hooks: hooks, prefs: prefs, hasInjectedBlob: opts.BlobClient != nil, ctx: ctx, cancel: cancel,
	}
	coord, err := coordinator.New(coordinator.Config{
		DeviceID: prefs.DeviceID, DeviceName: prefs.DeviceName,
		Store: clipStore, MediaStore: mediaStore, PreferencesStore: prefsStore, Preferences: &syncPrefs,
		Crypto: corecrypto.New(cfgStore), LANTransport: opts.LANTransport, RelayTransport: opts.RelayTransport,
		BlobClient: opts.BlobClient, DisableMDNS: opts.DisableMDNS,
		OnRemoteItemReceivedWithSource: svc.handleRemoteItem, OnDiagnosticEvent: svc.handleDiagnostic, OnStatusChanged: svc.handleStatusChanged,
	})
	if err != nil {
		cancel()
		return nil, fmt.Errorf("service: init coordinator: %w", err)
	}
	svc.coord, svc.runtimeStatus = coord, coord.RuntimeStatus()
	svc.statusText = "同步就绪：" + svc.activeChannelsSummaryLocked()
	return svc, nil
}

func (s *ClipNestService) Start() error {
	if s.monitor != nil {
		s.monitor.SetPaused(s.prefs.MonitoringPaused)
		if err := s.monitor.Start(s.handleLocalClipboardEvent); err != nil {
			s.finish(true, fmt.Sprintf("剪贴板监听启动失败：%v", err))
		}
	}
	if err := s.coord.Start(s.ctx); err != nil {
		s.finish(true, fmt.Sprintf("同步启动失败：%v", err))
		return err
	}
	s.mutate(true, func() string { s.runtimeStatus = s.coord.RuntimeStatus(); return "" })
	return nil
}

func (s *ClipNestService) Shutdown() {
	s.cancel()
	if s.monitor != nil {
		s.monitor.Stop()
	}
	if s.coord != nil {
		s.coord.Stop()
	}
}

func (s *ClipNestService) GetState() AppStateDTO { return s.GetStateFiltered("") }
func (s *ClipNestService) GetStateFiltered(originDeviceID string) AppStateDTO {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshotLocked(originDeviceID)
}
func (s *ClipNestService) GetItems(query string, pinnedOnly bool, originDeviceID string) []ClipItemDTO {
	raw, _ := s.coord.RecentItemsFiltered(corestore.DefaultMaxUnpinnedItems, query, pinnedOnly, originDeviceID)
	return itemsToDTOs(raw)
}

func (s *ClipNestService) PullRecent() ActionResultDTO {
	s.mu.Lock()
	relayOn, relayURL, injected := s.prefs.RelayEnabled, s.prefs.RelayURL, s.hasInjectedBlob
	s.mu.Unlock()
	if !relayOn && !injected {
		return s.finish(false, "请先在设置中开启 Relay 加密中继")
	}
	if _, err := relay.ParseBaseURL(relayURL); err != nil && !injected {
		return s.finish(false, "请先配置有效的 wss:// 或 https:// 中继地址")
	}
	s.inManualPull.Store(true)
	pulled, err := s.coord.PullRecent(s.ctx)
	return s.mutate(err == nil, func() string {
		s.inManualPull.Store(false)
		if err != nil {
			return fmt.Sprintf("拉取失败：%v", err)
		}
		s.keyMismatchWarning = false
		if len(pulled) == 0 {
			return "已是最新，暂无新的远程剪贴板记录"
		}
		return fmt.Sprintf("已拉取 %d 条远程记录", len(pulled))
	})
}

func (s *ClipNestService) SetChannelEnabled(channel string, enabled bool) ActionResultDTO {
	ch := strings.ToLower(strings.TrimSpace(channel))
	var name string
	var err error
	switch ch {
	case "lan":
		name, err = "LAN 局域网直连", s.coord.SetLANEnabled(s.ctx, enabled)
	case "relay":
		name, err = "Relay 加密中继", s.coord.SetRelayEnabled(s.ctx, enabled)
	default:
		return s.fail("未知同步通道")
	}
	if err != nil {
		return s.finish(false, fmt.Sprintf("切换 %s 失败：%v", name, err))
	}
	return s.savePrefs(true, func() string {
		if ch == "lan" {
			s.prefs.LANEnabled = enabled
		} else {
			s.prefs.RelayEnabled = enabled
		}
		if _, err := relay.ParseBaseURL(s.prefs.RelayURL); ch == "relay" && enabled && err != nil {
			return "Relay 地址须使用 wss:// 或 https://"
		}
		action := "已关闭"
		if enabled {
			action = "已开启"
		}
		if summary := s.activeChannelsSummaryLocked(); summary == "仅本地模式" {
			return fmt.Sprintf("%s %s · 当前为仅本地模式", action, name)
		} else {
			return fmt.Sprintf("%s %s · %s", action, name, summary)
		}
	})
}

func (s *ClipNestService) SetRelayURL(rawURL string) ActionResultDTO {
	trimmed := strings.TrimSpace(rawURL)
	if _, err := relay.ParseBaseURL(trimmed); err != nil {
		return s.finish(false, "请输入有效的 wss:// 或 https:// 中继地址（明文仅限本机回环）")
	}
	if err := s.coord.SetRelayURL(s.ctx, trimmed); err != nil {
		return s.finish(false, fmt.Sprintf("更新 Relay 地址失败：%v", err))
	}
	return s.savePrefs(true, func() string { s.prefs.RelayURL = trimmed; return "已更新中继服务器地址并重连" })
}

func (s *ClipNestService) ResetRelayURL() ActionResultDTO {
	if err := s.coord.ResetRelayURL(s.ctx); err != nil {
		return s.finish(false, fmt.Sprintf("恢复默认 Relay 失败：%v", err))
	}
	return s.savePrefs(true, func() string {
		s.prefs.RelayURL = model.DefaultRelayURLFromEnv()
		return "已恢复默认中继服务器地址"
	})
}

func (s *ClipNestService) ApplyPassphrase(passphrase string) ActionResultDTO {
	trimmed := strings.TrimSpace(passphrase)
	if len([]rune(trimmed)) < corecrypto.MinimumPassphraseLength {
		return s.finish(false, fmt.Sprintf("口令长度至少需要 %d 个字符", corecrypto.MinimumPassphraseLength))
	}
	if err := s.coord.ApplyPassphrase(s.ctx, trimmed); err != nil {
		return s.finish(false, fmt.Sprintf("应用同步口令失败：%v", err))
	}
	return s.keyUpdated("已通过同步口令派生新密钥，房间指纹：")
}

func (s *ClipNestService) CopySyncKey() ActionResultDTO {
	keyText, err := s.coord.ExportSyncKey()
	if err != nil {
		return s.finish(false, fmt.Sprintf("导出同步密钥失败：%v", err))
	}
	if err := s.writeClipboard(clipboard.WriteRequest{Kind: clipboard.KindText, Text: keyText, Concealed: true}); err != nil {
		return s.finish(false, fmt.Sprintf("复制同步密钥失败：%v", err))
	}
	return s.finish(true, "同步密钥已私密复制（不会进入剪贴板历史）")
}

func (s *ClipNestService) ImportSyncKey(manualKey string) ActionResultDTO {
	raw := strings.TrimSpace(manualKey)
	if raw == "" && s.monitor != nil {
		text, err := s.monitor.ReadText()
		if err != nil {
			return s.finish(false, fmt.Sprintf("读取剪贴板失败：%v", err))
		}
		raw = strings.TrimSpace(text)
	}
	if raw == "" {
		return s.finish(false, "剪贴板中未检测到同步密钥")
	}
	if err := s.coord.ImportMasterKey(s.ctx, raw); err != nil {
		return s.finish(false, "同步密钥格式无效，请检查 clipnest-key: 密钥")
	}
	return s.keyUpdated("已导入同步密钥，房间指纹：")
}

func (s *ClipNestService) keyUpdated(prefix string) ActionResultDTO {
	return s.mutate(true, func() string {
		s.keyMismatchWarning, s.runtimeStatus = false, s.coord.RuntimeStatus()
		return prefix + s.coord.RoomFingerprint()
	})
}

func (s *ClipNestService) CopyRoomFingerprint() ActionResultDTO {
	fp := s.coord.RoomFingerprint()
	if err := s.writeClipboard(clipboard.WriteRequest{Kind: clipboard.KindText, Text: fp}); err != nil {
		return s.fail(err.Error())
	}
	return s.finish(true, "已复制房间指纹："+fp)
}

func (s *ClipNestService) CopyItem(id string) ActionResultDTO {
	item, ok := s.findItem(id)
	if !ok {
		return s.fail("记录不存在")
	}
	if err := s.writeItemToClipboard(item); err != nil {
		return s.finish(false, fmt.Sprintf("写入剪贴板失败：%v", err))
	}
	shortcut := "Ctrl+V"
	if runtime.GOOS == "darwin" {
		shortcut = "Cmd+V"
	}
	return s.finish(true, fmt.Sprintf("已复制到剪贴板，可直接 %s 粘贴", shortcut))
}

func (s *ClipNestService) TogglePin(id string) ActionResultDTO {
	item, err := s.coord.TogglePinAndSync(s.ctx, id)
	return s.finish(err == nil && item != nil, "")
}

func (s *ClipNestService) DeleteItem(id string) ActionResultDTO {
	if err := s.coord.DeleteAndSync(s.ctx, id); err != nil {
		return s.fail(err.Error())
	}
	s.coord.PruneOrphanMediaFiles()
	return s.finish(true, "已删除剪贴板记录")
}

func (s *ClipNestService) RevealItem(id string) ActionResultDTO {
	item, ok := s.findItem(id)
	if !ok {
		return s.fail("记录不存在")
	}
	path, err := s.coord.EnsureLocalMediaPath(s.ctx, item)
	if err != nil || path == "" {
		return s.fail("本地暂无媒体文件")
	}
	if s.hooks.RevealInFolder != nil {
		if err := s.hooks.RevealInFolder(path); err != nil {
			return s.fail(err.Error())
		}
	}
	return ActionResultDTO{OK: true, State: s.GetState()}
}

func (s *ClipNestService) OpenURL(rawURL string) {
	if t := strings.TrimSpace(rawURL); s.hooks.OpenExternal != nil && (strings.HasPrefix(t, "http://") || strings.HasPrefix(t, "https://")) {
		_ = s.hooks.OpenExternal(t)
	}
}

func (s *ClipNestService) SetMonitoringPaused(paused bool) ActionResultDTO {
	if s.monitor != nil {
		s.monitor.SetPaused(paused)
	}
	if s.hooks.SyncTrayMenu != nil {
		s.hooks.SyncTrayMenu(paused)
	}
	return s.savePrefs(false, func() string {
		s.prefs.MonitoringPaused = paused
		if paused {
			return "已暂停剪贴板监听"
		}
		return "监听已恢复 · " + s.activeChannelsSummaryLocked()
	})
}

func (s *ClipNestService) SetStartOnLogin(enabled bool) ActionResultDTO {
	if s.hooks.SetOpenAtLogin != nil {
		if err := s.hooks.SetOpenAtLogin(enabled); err != nil {
			return s.finish(false, fmt.Sprintf("设置开机启动失败：%v", err))
		}
	}
	return s.savePrefs(false, func() string {
		s.prefs.StartOnLogin = enabled
		if enabled {
			return "已开启开机自动启动"
		}
		return "已关闭开机自动启动"
	})
}

func (s *ClipNestService) Quit() {
	if s.hooks.Quit != nil {
		s.hooks.Quit()
	}
}

func (s *ClipNestService) handleLocalClipboardEvent(ev clipboard.Event) {
	if ev.Kind == clipboard.KindText && model.IsExcludedSecretText(ev.Text) {
		return
	}
	var report coordinator.DeliveryReport
	var err error
	var prefix string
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
		s.finish(true, fmt.Sprintf("%s同步失败：%v", prefix, err))
	} else if !report.Suppressed {
		s.finish(true, s.deliveryStatusText(report, prefix))
	}
}

func (s *ClipNestService) deliveryStatusText(report coordinator.DeliveryReport, prefix string) string {
	if len(report.RealtimeChannelsUsed) > 0 {
		names := make([]string, len(report.RealtimeChannelsUsed))
		for i, ch := range report.RealtimeChannelsUsed {
			names[i] = strings.ToUpper(string(ch))
		}
		slices.Sort(names)
		return fmt.Sprintf("%s已同步至 %s", prefix, strings.Join(names, "+"))
	}
	s.mu.Lock()
	localOnly := s.activeChannelsSummaryLocked() == "仅本地模式"
	s.mu.Unlock()
	if localOnly {
		return fmt.Sprintf("%s已保存到本地（仅本地模式）", prefix)
	}
	return fmt.Sprintf("%s已保存到本地（等待通道连接）", prefix)
}

func (s *ClipNestService) handleRemoteItem(item model.ClipItem, channel model.SyncChannelKind, source coordinator.ReceiveSource) {
	if item.IsDeleted() {
		s.broadcast(s.GetState())
		return
	}
	if !item.CanUseContent(time.Now()) {
		return
	}
	manualPull := s.inManualPull.Load()
	shouldWrite := false
	if s.monitor != nil && !s.monitor.IsPaused() {
		if source == coordinator.ReceiveSourceRealtime || manualPull {
			shouldWrite = true
		} else if source == coordinator.ReceiveSourceBackfill && time.Since(item.CreatedAt.Time) <= backfillAutoCopyMaxAge {
			latestLocal := s.latestLocalCreatedAt()
			shouldWrite = latestLocal.IsZero() || item.CreatedAt.Time.After(latestLocal)
		}
	}
	if shouldWrite && (!item.HasBinaryMedia() || item.LocalMediaFileName != nil) {
		if err := s.writeItemToClipboard(item); err != nil {
			s.finish(true, fmt.Sprintf("已收到内容，写入剪贴板失败：%v", err))
			return
		}
	}
	if manualPull {
		return
	}
	s.mutate(true, func() string {
		s.keyMismatchWarning = false
		if source == coordinator.ReceiveSourceBackfill {
			return fmt.Sprintf("已经 %s 同步来自 %s 的历史记录", strings.ToUpper(string(channel)), item.OriginDeviceName)
		}
		return fmt.Sprintf("刚经 %s 收到来自 %s", strings.ToUpper(string(channel)), item.OriginDeviceName)
	})
}

func (s *ClipNestService) writeClipboard(req clipboard.WriteRequest) error {
	if s.monitor == nil {
		return fmt.Errorf("系统剪贴板不可用")
	}
	return s.monitor.Write(req)
}

func (s *ClipNestService) writeItemToClipboard(item model.ClipItem) error {
	req := clipboard.WriteRequest{Kind: clipboard.KindText}
	if item.HasBinaryMedia() {
		path, err := s.coord.EnsureLocalMediaPath(s.ctx, item)
		if err != nil || path == "" {
			return fmt.Errorf("本地暂无媒体文件")
		}
		req.Kind, req.FilePath = clipboard.Kind(item.Kind), path
		if item.Kind == model.KindImage {
			if req.ImagePNG, err = s.mediaStore.LoadData(filepath.Base(path)); err != nil {
				return err
			}
		}
	} else if item.Text != nil {
		req.Text = *item.Text
	} else {
		return fmt.Errorf("记录内容为空")
	}
	if !item.CanUseContent(time.Now()) {
		return fmt.Errorf("记录已过期")
	}
	s.coord.SuppressLocalEcho(item)
	return s.writeClipboard(req)
}

func (s *ClipNestService) latestLocalCreatedAt() time.Time {
	s.mu.Lock()
	localID := s.prefs.DeviceID
	s.mu.Unlock()
	devices, _ := s.coord.KnownDevices()
	for _, d := range devices {
		if strings.EqualFold(d.DeviceID, localID) {
			return d.LastSeenAt
		}
	}
	return time.Time{}
}

func (s *ClipNestService) handleDiagnostic(ev coordinator.DiagnosticEvent) {
	s.mutate(true, func() string {
		switch ev.Kind {
		case coordinator.DiagDecryptionFailed:
			s.keyMismatchWarning = true
			return "收到无法解密的同步消息，请确认多设备房间指纹/同步口令一致"
		case coordinator.DiagMediaReady:
			return "远程媒体已解密下载完成，可直接粘贴"
		case coordinator.DiagMediaTransferFailed:
			return "媒体传输失败：" + ev.Reason
		}
		return ""
	})
}

func (s *ClipNestService) handleStatusChanged(st coordinator.RuntimeStatus) {
	s.mutate(true, func() string { s.runtimeStatus = st; return "" })
}

func (s *ClipNestService) findItem(id string) (model.ClipItem, bool) {
	item, err := s.clipStore.Item(id, false)
	if err != nil || item == nil || !item.CanUseContent(time.Now()) {
		return model.ClipItem{}, false
	}
	return *item, true
}

func (s *ClipNestService) mutate(ok bool, fn func() string) ActionResultDTO {
	s.mu.Lock()
	msg := fn()
	if msg != "" {
		s.statusText = msg
	}
	state := s.snapshotLocked("")
	s.mu.Unlock()
	s.broadcast(state)
	return ActionResultDTO{OK: ok, Message: msg, State: state}
}

func (s *ClipNestService) savePrefs(refreshStatus bool, fn func() string) ActionResultDTO {
	return s.mutate(true, func() string {
		msg := fn()
		_ = s.cfgStore.SavePreferences(s.prefs)
		if refreshStatus {
			s.runtimeStatus = s.coord.RuntimeStatus()
		}
		return msg
	})
}

func (s *ClipNestService) finish(ok bool, msg string) ActionResultDTO {
	return s.mutate(ok, func() string { return msg })
}
func (s *ClipNestService) fail(msg string) ActionResultDTO {
	return ActionResultDTO{OK: false, Message: msg, State: s.GetState()}
}
func (s *ClipNestService) broadcast(state AppStateDTO) {
	if s.hooks.BroadcastState != nil {
		s.hooks.BroadcastState(state)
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
	return cmp.Or(strings.Join(parts, " · "), "仅本地模式")
}

func (s *ClipNestService) snapshotLocked(originDeviceID string) AppStateDTO {
	rawItems, _ := s.coord.RecentItemsFiltered(corestore.DefaultMaxUnpinnedItems, "", false, originDeviceID)
	rawDevices, _ := s.coord.KnownDevices()
	deviceDTOs := make([]DeviceSummaryDTO, len(rawDevices))
	for i, d := range rawDevices {
		deviceDTOs[i] = DeviceSummaryDTO{
			DeviceID: d.DeviceID, DeviceName: d.DeviceName, ItemCount: d.ItemCount,
			LastSeenAt: d.LastSeenAt.UTC().Format(time.RFC3339), IsLocal: strings.EqualFold(d.DeviceID, s.prefs.DeviceID),
		}
	}
	_, relayErr := relay.ParseBaseURL(s.prefs.RelayURL)
	relayValid := relayErr == nil
	lanDetail, relayDetail := "已关闭", "已关闭"
	switch {
	case !s.prefs.LANEnabled:
	case s.runtimeStatus.LANState == lan.StateConnected || s.runtimeStatus.LANConnected:
		lanDetail = "已连接"
	case s.runtimeStatus.LANState == lan.StateUnsupportedTLSPSK:
		lanDetail = "mDNS 发现中（等待配对）"
	default:
		lanDetail = "等待同网设备"
	}
	switch {
	case !s.prefs.RelayEnabled:
	case !relayValid:
		relayDetail = "地址无效"
	case s.runtimeStatus.RelayConnected:
		relayDetail = "已连接"
	default:
		relayDetail = "连接中"
	}
	return AppStateDTO{
		Items: itemsToDTOs(rawItems), Devices: deviceDTOs,
		Channels: ChannelStatusDTO{
			LANEnabled: s.prefs.LANEnabled, LANConnected: s.prefs.LANEnabled && s.runtimeStatus.LANConnected, LANDetail: lanDetail,
			RelayEnabled: s.prefs.RelayEnabled, RelayConnected: s.prefs.RelayEnabled && relayValid && s.runtimeStatus.RelayConnected,
			RelayURLValid: relayValid, RelayDetail: relayDetail,
		},
		Settings: SettingsDTO{
			LANEnabled: s.prefs.LANEnabled, RelayEnabled: s.prefs.RelayEnabled, RelayURL: s.prefs.RelayURL,
			DefaultRelayURL: model.DefaultRelayURLFromEnv(), StartOnLogin: s.prefs.StartOnLogin,
			MonitoringPaused: s.prefs.MonitoringPaused, DeviceID: s.prefs.DeviceID, DeviceName: s.prefs.DeviceName, Platform: runtime.GOOS,
		},
		RoomFingerprint: s.coord.RoomFingerprint(), StatusText: s.statusText,
		KeyMismatchWarning: s.keyMismatchWarning, ActiveChannelsSummary: s.activeChannelsSummaryLocked(),
	}
}

func itemsToDTOs(raw []model.ClipItem) []ClipItemDTO {
	out := make([]ClipItemDTO, len(raw))
	for i, it := range raw {
		out[i] = modelToDTO(it)
	}
	return out
}

func modelToDTO(it model.ClipItem) ClipItemDTO {
	byteSize := len(it.PayloadData)
	if it.MediaByteSize != nil {
		byteSize = *it.MediaByteSize
	}
	var thumbURL, exp string
	if len(it.ThumbnailData) > 0 {
		thumbURL = "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(it.ThumbnailData)
	}
	if it.ExpiresAt != nil {
		exp = it.ExpiresAt.Time.UTC().Format(time.RFC3339)
	}
	return ClipItemDTO{
		ID: it.ID, Kind: string(it.Kind), Text: model.Deref(it.Text), DisplayPreview: displayPreview(it, byteSize),
		ThumbnailDataURL: thumbURL, MediaFileName: model.Deref(it.MediaFileName), MediaMimeType: model.Deref(it.MediaMimeType),
		MediaByteSize: byteSize, FormattedSize: formatBytes(byteSize), HasLocalMedia: model.Deref(it.LocalMediaFileName) != "",
		OriginDeviceID: it.OriginDeviceID, OriginDeviceName: it.OriginDeviceName, IsPinned: it.IsPinned,
		CreatedAt: it.CreatedAt.Time.UTC().Format(time.RFC3339), UpdatedAt: it.UpdatedAt.Time.UTC().Format(time.RFC3339), ExpiresAt: exp,
	}
}

func displayPreview(it model.ClipItem, byteSize int) string {
	if trimmed := strings.TrimSpace(model.Deref(it.Text)); trimmed != "" {
		return trimmed
	}
	sz, name := formatBytes(byteSize), model.Deref(it.MediaFileName)
	tag := func(label string) string {
		if sz != "" {
			return fmt.Sprintf("[%s · %s]", label, sz)
		}
		return fmt.Sprintf("[%s]", label)
	}
	switch it.Kind {
	case model.KindImage:
		return tag("图片")
	case model.KindVideo:
		return tag(cmp.Or(name, "视频"))
	case model.KindFile:
		return cmp.Or(name, "[文件]")
	case model.KindColor:
		return "[颜色]"
	case model.KindURL:
		return "[链接]"
	default:
		return "[空文本]"
	}
}

func formatBytes(n int) string {
	switch {
	case n <= 0:
		return ""
	case n >= 1024*1024:
		return fmt.Sprintf("%.1f MB", float64(n)/(1024*1024))
	case n >= 1024:
		return fmt.Sprintf("%.0f KB", float64(n)/1024)
	default:
		return fmt.Sprintf("%d B", n)
	}
}
