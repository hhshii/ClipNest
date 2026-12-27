package coordinator

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/crypto"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/lan"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/relay"
	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/store"
)

const (
	InlineRelayThresholdBytes = 384 * 1024
	DefaultEchoSuppressionTTL = 30 * time.Second
	maxEchoSuppressionEntries = 128
	maxFutureClockSkew        = 5 * time.Second
	backfillCoalesceWindow    = 25 * time.Millisecond
)

type (
	ReceiveSource  string
	DiagnosticKind string
)

const (
	ReceiveSourceRealtime ReceiveSource = "realtime"
	ReceiveSourceBackfill ReceiveSource = "backfill"

	DiagDecryptionFailed    DiagnosticKind = "decryption_failed"
	DiagMediaReady          DiagnosticKind = "media_ready"
	DiagMediaTransferFailed DiagnosticKind = "media_transfer_failed"
)

type (
	Transport interface {
		Channel() model.SyncChannelKind
		IsAvailable() bool
		Start(ctx context.Context) error
		Stop()
		Send(ctx context.Context, envelope model.SyncEnvelope) error
		Incoming() <-chan model.SyncEnvelope
	}
	BlobClient interface {
		PublishEnvelope(ctx context.Context, envelope model.SyncEnvelope, overrideToken string) error
		FetchRecent(ctx context.Context, roomID, deviceID, overrideToken string) ([]model.SyncEnvelope, error)
		UploadBlob(ctx context.Context, roomID, blobID string, ciphertext []byte, overrideToken string) error
		DownloadBlob(ctx context.Context, roomID, blobID, overrideToken string) ([]byte, error)
	}
	RecentOptionsBlobClient interface {
		FetchRecentWithOptions(ctx context.Context, roomID, deviceID, overrideToken string, opts relay.FetchRecentOptions) ([]model.SyncEnvelope, error)
	}
	DiagnosticEvent struct {
		Kind                                          DiagnosticKind
		SenderDeviceID, ItemID, LocalFileName, Reason string
		Channel                                       model.SyncChannelKind
	}
	RuntimeStatus struct {
		LANEnabled      bool      `json:"lanEnabled"`
		LANConnected    bool      `json:"lanConnected"`
		LANState        lan.State `json:"lanState"`
		RelayEnabled    bool      `json:"relayEnabled"`
		RelayConnected  bool      `json:"relayConnected"`
		RelayURL        string    `json:"relayURL"`
		RoomFingerprint string    `json:"roomFingerprint"`
		RoomID          string    `json:"roomID"`
	}
	DeliveryReport struct {
		Item                 model.ClipItem
		RealtimeChannelUsed  *model.SyncChannelKind
		RealtimeChannelsUsed []model.SyncChannelKind
		Suppressed           bool
	}
	Config struct {
		DeviceID, DeviceName           string
		Store                          store.ClipStore
		MediaStore                     *store.MediaFileStore
		PreferencesStore               *store.PreferencesStore
		Preferences                    *model.SyncPreferences
		Crypto                         *crypto.E2EECrypto
		LANTransport, RelayTransport   Transport
		BlobClient                     BlobClient
		LANSecureDialer                lan.SecureDialer
		LANSecureListener              lan.SecureListener
		DisableMDNS                    bool
		HTTPClient                     *http.Client
		OnRemoteItemReceived           func(model.ClipItem, model.SyncChannelKind)
		OnRemoteItemReceivedWithSource func(model.ClipItem, model.SyncChannelKind, ReceiveSource)
		OnDiagnosticEvent              func(DiagnosticEvent)
		OnStatusChanged                func(RuntimeStatus)
	}
	channelSlot struct {
		transport Transport
		cancel    context.CancelFunc
		injected  bool
	}
	inFlightDownload struct {
		contentHash, blobID, path string
		done                      chan struct{}
		err                       error
	}
	SyncCoordinator struct {
		cfg          Config
		injectedBlob bool

		mu                sync.Mutex
		prefs             model.SyncPreferences
		running           bool
		runCtx            context.Context
		runCancel         context.CancelFunc
		lanSlot, relSlot  channelSlot
		blobClient        BlobClient
		inFlightDownloads map[string]*inFlightDownload
		lastRelaySeenAt   time.Time
		hlcClock          model.HybridLogicalClock
		echo              model.TTLSet
		cbMu              sync.RWMutex
	}
)

func New(cfg Config) (*SyncCoordinator, error) {
	if cfg.Store == nil || cfg.Crypto == nil {
		return nil, errors.New("clipnest/coordinator: Store and Crypto are required")
	}
	if cfg.DeviceID = strings.TrimSpace(cfg.DeviceID); cfg.DeviceID == "" {
		cfg.DeviceID = "go-" + strings.ToLower(model.NewUUID()[:8])
	}
	if cfg.DeviceName = strings.TrimSpace(cfg.DeviceName); cfg.DeviceName == "" {
		cfg.DeviceName = "ClipNest Desktop"
	}
	prefs := model.DefaultSyncPreferences()
	if cfg.Preferences != nil {
		prefs = cfg.Preferences.Normalized()
	} else if cfg.PreferencesStore != nil {
		if loaded, err := cfg.PreferencesStore.Load(); err == nil {
			prefs = loaded
		}
	}
	return &SyncCoordinator{
		cfg: cfg, prefs: prefs, blobClient: cfg.BlobClient, injectedBlob: cfg.BlobClient != nil,
		lanSlot:           channelSlot{transport: cfg.LANTransport, injected: cfg.LANTransport != nil},
		relSlot:           channelSlot{transport: cfg.RelayTransport, injected: cfg.RelayTransport != nil},
		inFlightDownloads: map[string]*inFlightDownload{}, hlcClock: model.NewHybridLogicalClock(cfg.DeviceID),
	}, nil
}

func (c *SyncCoordinator) DeviceID() string               { return c.cfg.DeviceID }
func (c *SyncCoordinator) DeviceName() string             { return c.cfg.DeviceName }
func (c *SyncCoordinator) RoomFingerprint() string        { return c.cfg.Crypto.RoomFingerprint() }
func (c *SyncCoordinator) RoomID() (string, error)        { return c.cfg.Crypto.DeriveRoomID() }
func (c *SyncCoordinator) ExportSyncKey() (string, error) { return c.cfg.Crypto.ExportSyncKey() }
func (c *SyncCoordinator) ExportMasterKeyBase64() (string, error) {
	return c.cfg.Crypto.ExportMasterKeyBase64()
}
func (c *SyncCoordinator) KnownDevices() ([]store.DeviceSummary, error) {
	return c.cfg.Store.ListDevices()
}
func (c *SyncCoordinator) TogglePin(id string) (*model.ClipItem, error) {
	return c.cfg.Store.TogglePin(id)
}
func (c *SyncCoordinator) Preferences() model.SyncPreferences {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.prefs
}
func (c *SyncCoordinator) RecentItems(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error) {
	return c.cfg.Store.List(limit, query, pinnedOnly)
}
func (c *SyncCoordinator) RecentItemsFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error) {
	return c.cfg.Store.ListFiltered(limit, query, pinnedOnly, originDeviceID)
}
func (c *SyncCoordinator) setCB(fn func()) { c.cbMu.Lock(); fn(); c.cbMu.Unlock() }
func (c *SyncCoordinator) SetOnRemoteItemReceived(fn func(model.ClipItem, model.SyncChannelKind)) {
	c.setCB(func() { c.cfg.OnRemoteItemReceived = fn })
}
func (c *SyncCoordinator) SetOnRemoteItemReceivedWithSource(fn func(model.ClipItem, model.SyncChannelKind, ReceiveSource)) {
	c.setCB(func() { c.cfg.OnRemoteItemReceivedWithSource = fn })
}
func (c *SyncCoordinator) SetOnDiagnosticEvent(fn func(DiagnosticEvent)) {
	c.setCB(func() { c.cfg.OnDiagnosticEvent = fn })
}
func (c *SyncCoordinator) SetOnStatusChanged(fn func(RuntimeStatus)) {
	c.setCB(func() { c.cfg.OnStatusChanged = fn })
}

func (c *SyncCoordinator) SuppressLocalEcho(item model.ClipItem) {
	raw := item.PayloadData
	if len(raw) == 0 && item.LocalMediaFileName != nil && c.cfg.MediaStore != nil {
		raw, _ = c.cfg.MediaStore.LoadData(*item.LocalMediaFileName)
	}
	var rawHash string
	if len(raw) > 0 {
		rawHash = model.SHA256Hex(raw)
	}
	c.SuppressLocalEchoHash(item.ContentHash, model.Deref(item.Text), rawHash)
}

func (c *SyncCoordinator) SuppressLocalEchoHash(contentHash, normalizedText, rawPayloadHash string) {
	c.echo.Add(echoKeys(contentHash, []string{normalizedText}, rawPayloadHash), DefaultEchoSuppressionTTL, maxEchoSuppressionEntries)
}

func echoKeys(contentHash string, texts []string, rawPayloadHash string) []string {
	var keys []string
	if h := strings.TrimSpace(contentHash); h != "" {
		keys = append(keys, "ch:"+h)
	}
	for _, t := range texts {
		if nt := strings.TrimSpace(strings.ReplaceAll(t, "\r\n", "\n")); nt != "" {
			keys = append(keys, "txt:"+model.SHA256Hex([]byte(nt)))
		}
	}
	if rh := strings.TrimSpace(rawPayloadHash); rh != "" {
		keys = append(keys, "raw:"+rh)
	}
	return keys
}

func (c *SyncCoordinator) RuntimeStatus() RuntimeStatus {
	c.mu.Lock()
	prefs, lanT, relayT := c.prefs, c.lanSlot.transport, c.relSlot.transport
	c.mu.Unlock()
	lanState, lanConn := lan.StateOff, false
	if lanT != nil {
		lanConn = lanT.IsAvailable()
		if concrete, ok := lanT.(*lan.Transport); ok {
			lanState = concrete.State()
		} else if lanConn {
			lanState = lan.StateConnected
		} else if prefs.IsLANEnabled {
			lanState = lan.StateDiscovering
		}
	}
	roomID, _ := c.cfg.Crypto.DeriveRoomID()
	return RuntimeStatus{
		LANEnabled: prefs.IsLANEnabled, LANConnected: lanConn, LANState: lanState,
		RelayEnabled: prefs.IsRelayEnabled, RelayConnected: relayT != nil && relayT.IsAvailable(),
		RelayURL: prefs.RelayBaseURLString, RoomFingerprint: c.cfg.Crypto.RoomFingerprint(), RoomID: roomID,
	}
}

func (c *SyncCoordinator) Start(ctx context.Context) error {
	c.mu.Lock()
	if c.running {
		c.mu.Unlock()
		return nil
	}
	c.running = true
	c.runCtx, c.runCancel = context.WithCancel(ctx)
	c.mu.Unlock()
	_ = c.reconcileChannels(ctx, false, false)
	return nil
}

func (c *SyncCoordinator) Stop() {
	c.mu.Lock()
	if !c.running {
		c.mu.Unlock()
		return
	}
	cancel := c.runCancel
	c.running, c.runCancel, c.runCtx = false, nil, nil
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	c.stopSlot(&c.lanSlot, false)
	c.stopSlot(&c.relSlot, true)
	c.notifyStatus()
}

func (c *SyncCoordinator) reconcileChannels(fallbackCtx context.Context, forceLAN, forceRelay bool) error {
	c.mu.Lock()
	running, runCtx, lanOn, relayOn := c.running, c.runCtx, c.prefs.IsLANEnabled, c.prefs.IsRelayEnabled
	c.mu.Unlock()
	var relayErr error
	if running {
		if runCtx == nil {
			runCtx = fallbackCtx
		}
		if forceLAN || !lanOn {
			c.stopSlot(&c.lanSlot, false)
		}
		if lanOn {
			_ = c.startSlot(runCtx, &c.lanSlot, c.buildLANLocked)
		}
		if forceRelay || !relayOn {
			c.stopSlot(&c.relSlot, true)
		}
		if relayOn {
			relayErr = c.startSlot(runCtx, &c.relSlot, c.buildRelayLocked)
		}
	}
	c.notifyStatus()
	return relayErr
}

func (c *SyncCoordinator) mutatePrefs(ctx context.Context, forceLAN, forceRelay bool, mutate func(*model.SyncPreferences)) error {
	c.mu.Lock()
	mutate(&c.prefs)
	prefs := c.prefs
	c.mu.Unlock()
	if c.cfg.PreferencesStore != nil {
		if err := c.cfg.PreferencesStore.Save(prefs); err != nil {
			return err
		}
	}
	return c.reconcileChannels(ctx, forceLAN, forceRelay)
}

func (c *SyncCoordinator) SetLANEnabled(ctx context.Context, on bool) error {
	return c.mutatePrefs(ctx, false, false, func(p *model.SyncPreferences) { p.IsLANEnabled = on })
}
func (c *SyncCoordinator) SetRelayEnabled(ctx context.Context, on bool) error {
	return c.mutatePrefs(ctx, false, false, func(p *model.SyncPreferences) { p.IsRelayEnabled = on })
}
func (c *SyncCoordinator) SetRelayURL(ctx context.Context, rawURL string) error {
	u, err := relay.ParseBaseURL(rawURL)
	if err != nil {
		return err
	}
	return c.mutatePrefs(ctx, false, true, func(p *model.SyncPreferences) { p.RelayBaseURLString = u.String() })
}
func (c *SyncCoordinator) ResetRelayURL(ctx context.Context) error {
	if def := model.DefaultRelayURLFromEnv(); def != "" {
		return c.SetRelayURL(ctx, def)
	}
	return c.mutatePrefs(ctx, false, true, func(p *model.SyncPreferences) { p.RelayBaseURLString = "" })
}
func (c *SyncCoordinator) applyKey(ctx context.Context, err error) error {
	if err != nil {
		return err
	}
	return c.reconcileChannels(ctx, true, true)
}
func (c *SyncCoordinator) ApplyPassphrase(ctx context.Context, pass string) error {
	return c.applyKey(ctx, c.cfg.Crypto.ApplyPassphrase(pass))
}
func (c *SyncCoordinator) ImportMasterKey(ctx context.Context, key string) error {
	return c.applyKey(ctx, c.cfg.Crypto.ImportMasterKeyBase64(key))
}

func (c *SyncCoordinator) startSlot(parentCtx context.Context, slot *channelSlot, build func() (Transport, error)) error {
	c.mu.Lock()
	if slot.cancel != nil {
		c.mu.Unlock()
		return nil
	}
	tr := slot.transport
	if tr == nil && !slot.injected {
		var err error
		if tr, err = build(); err != nil || tr == nil {
			c.mu.Unlock()
			return err
		}
		slot.transport = tr
	}
	if tr == nil {
		c.mu.Unlock()
		return nil
	}
	chCtx, cancel := context.WithCancel(parentCtx)
	slot.cancel = cancel
	c.mu.Unlock()
	if err := tr.Start(chCtx); err != nil {
		cancel()
		c.mu.Lock()
		slot.cancel = nil
		c.mu.Unlock()
		return err
	}
	go c.consumeIncoming(chCtx, tr)
	return nil
}

func (c *SyncCoordinator) stopSlot(slot *channelSlot, clearBlob bool) {
	c.mu.Lock()
	cancel, tr := slot.cancel, slot.transport
	slot.cancel = nil
	if !slot.injected {
		slot.transport = nil
	}
	if clearBlob && !c.injectedBlob {
		c.blobClient = nil
	}
	c.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if tr != nil {
		tr.Stop()
	}
}

func (c *SyncCoordinator) buildLANLocked() (Transport, error) {
	creds, err := c.cfg.Crypto.TransportCredentials()
	if err != nil {
		return nil, err
	}
	dialer, listener := c.cfg.LANSecureDialer, c.cfg.LANSecureListener
	if dialer == nil && listener == nil {
		cnl2 := lan.NewCNL2Provider()
		dialer, listener = cnl2, cnl2
	}
	return lan.NewTransport(lan.TransportConfig{
		DeviceID: c.cfg.DeviceID, Credentials: creds.LAN, EnableMDNS: !c.cfg.DisableMDNS,
		SecureDialer: dialer, SecureListener: listener, OnStateChange: func(lan.State) { c.notifyStatus() },
	}), nil
}

func (c *SyncCoordinator) buildRelayLocked() (Transport, error) {
	relayURL := strings.TrimSpace(c.prefs.RelayBaseURLString)
	if relayURL == "" {
		relayURL = model.DefaultRelayURLFromEnv()
	}
	if relayURL == "" {
		return nil, nil
	}
	creds, err := c.cfg.Crypto.SessionCredentials()
	if err != nil {
		return nil, err
	}
	var since *time.Time
	if !c.lastRelaySeenAt.IsZero() {
		ts := c.lastRelaySeenAt
		since = &ts
	}
	rt, err := relay.NewTransport(relay.TransportConfig{
		BaseURL: relayURL, RoomID: creds.RoomID, DeviceID: c.cfg.DeviceID, RoomAuthToken: creds.RoomAuthToken,
		ReplayLimit: relay.DefaultReconnectReplayLimit, InitialSince: since, OnStateChange: func(bool) { c.notifyStatus() },
	})
	if err != nil {
		return nil, err
	}
	if !c.injectedBlob {
		if bc, err := relay.NewClient(relayURL, creds.RoomAuthToken, c.cfg.HTTPClient); err == nil {
			c.blobClient = bc
		}
	}
	return rt, nil
}

func (c *SyncCoordinator) consumeIncoming(ctx context.Context, t Transport) {
	ch, kind := t.Incoming(), t.Channel()
	for {
		select {
		case <-ctx.Done():
			return
		case env, ok := <-ch:
			if !ok {
				return
			}
			if !env.IsBackfill {
				c.HandleIncoming(ctx, env, kind, true)
				continue
			}
			batch, closed, nextLive := []model.SyncEnvelope{env}, false, (*model.SyncEnvelope)(nil)
			timer := time.NewTimer(backfillCoalesceWindow)
			for len(batch) < 32 {
				select {
				case <-ctx.Done():
					timer.Stop()
					return
				case e, ok := <-ch:
					if !ok {
						closed = true
					} else if e.IsBackfill {
						batch = append(batch, e)
						if !timer.Stop() {
							select {
							case <-timer.C:
							default:
							}
						}
						timer.Reset(backfillCoalesceWindow)
						continue
					} else {
						nextLive = &e
					}
				case <-timer.C:
				}
				break
			}
			timer.Stop()
			c.HandleIncomingBatch(ctx, batch, kind, true, ReceiveSourceBackfill)
			if closed {
				return
			}
			if nextLive != nil {
				c.HandleIncoming(ctx, *nextLive, kind, true)
			}
		}
	}
}

func optTimestamp(t *time.Time) *model.Timestamp {
	if t == nil {
		return nil
	}
	ts := model.NewTimestamp(*t)
	return &ts
}

func (c *SyncCoordinator) tickHLC(prev *string, ref time.Time) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if h := model.Deref(prev); h != "" {
		c.hlcClock.Receive(h, ref)
	}
	return c.hlcClock.Tick(ref)
}

func (c *SyncCoordinator) CaptureLocalText(ctx context.Context, text string, expiresAt *time.Time) (DeliveryReport, error) {
	expTS := optTimestamp(expiresAt)
	if model.IsExcludedSecretText(text) {
		now := model.NowTimestamp()
		return DeliveryReport{Item: model.ClipItem{
			ID: model.NewUUID(), Kind: model.KindText, OriginDeviceID: c.cfg.DeviceID, OriginDeviceName: c.cfg.DeviceName,
			Tags: []string{}, CreatedAt: now, UpdatedAt: now, ExpiresAt: expTS,
		}}, nil
	}
	cl, finalText := model.ClassifyText(text), text
	if cl.Kind == model.KindURL && c.Preferences().AutoCleanTrackingURLs {
		finalText = model.CleanTrackingParameters(text)
	}
	item := model.NewClipItem(cl.Kind, &finalText, nil, c.cfg.DeviceID, c.cfg.DeviceName)
	item.Tags, item.ExpiresAt = cl.Tags, expTS
	if text != finalText && c.echo.Contains(echoKeys("", []string{text}, "")) {
		return DeliveryReport{Item: item, Suppressed: true}, nil
	}
	return c.CaptureLocalItem(ctx, item)
}

func (c *SyncCoordinator) CaptureLocalImage(ctx context.Context, data, thumb []byte, fileName, mime string, exp *time.Time) (DeliveryReport, error) {
	if mime == "" {
		mime = "image/jpeg"
	}
	return c.CaptureLocalMedia(ctx, model.KindImage, data, thumb, fileName, mime, []string{"image"}, exp)
}

func (c *SyncCoordinator) CaptureLocalVideo(ctx context.Context, data, thumb []byte, fileName, mime string, exp *time.Time) (DeliveryReport, error) {
	if mime == "" {
		mime = "video/mp4"
	}
	return c.CaptureLocalMedia(ctx, model.KindVideo, data, thumb, fileName, mime, []string{"video"}, exp)
}

func (c *SyncCoordinator) CaptureLocalMedia(ctx context.Context, kind model.ClipContentKind, data, thumb []byte, fileName, mime string, tags []string, exp *time.Time) (DeliveryReport, error) {
	id, sz, now := model.NewUUID(), len(data), model.NowTimestamp()
	item := model.ClipItem{
		ID: id, Kind: kind, ThumbnailData: bytes.Clone(thumb),
		MediaFileName: model.PtrIf(fileName), MediaMimeType: model.PtrIf(mime), MediaByteSize: &sz,
		ContentHash: model.ComputeHash(kind, nil, data), OriginDeviceID: c.cfg.DeviceID, OriginDeviceName: c.cfg.DeviceName,
		Tags: slices.Clone(tags), CreatedAt: now, UpdatedAt: now, ExpiresAt: optTimestamp(exp),
	}
	return c.captureLocal(ctx, item, data, func() (string, error) {
		if c.cfg.MediaStore == nil {
			return "", nil
		}
		return c.cfg.MediaStore.Save(data, id, store.FileExtension(kind, mime, fileName))
	})
}

func (c *SyncCoordinator) CaptureLocalItem(ctx context.Context, item model.ClipItem) (DeliveryReport, error) {
	return c.captureLocal(ctx, item, nil, nil)
}

func (c *SyncCoordinator) captureLocal(ctx context.Context, item model.ClipItem, mediaData []byte, saveMedia func() (string, error)) (DeliveryReport, error) {
	now := time.Now().UTC()
	if !item.CanUseContent(now) {
		return DeliveryReport{Item: item}, nil
	}
	if !c.echo.Empty() {
		rawBytes := mediaData
		if rawBytes == nil {
			rawBytes = item.PayloadData
		}
		var rawHash string
		if len(rawBytes) > 0 {
			rawHash = model.SHA256Hex(rawBytes)
		}
		if c.echo.Contains(echoKeys(item.ContentHash, []string{model.Deref(item.Text)}, rawHash)) {
			return DeliveryReport{Item: item, Suppressed: true}, nil
		}
	}
	if latest := c.latestActiveItem(); latest != nil && (mediaData != nil || !strings.EqualFold(latest.ID, item.ID)) &&
		strings.EqualFold(latest.ContentHash, item.ContentHash) {
		return DeliveryReport{Item: *latest}, nil
	}
	var savedFile string
	if saveMedia != nil {
		var err error
		if savedFile, err = saveMedia(); err != nil {
			return DeliveryReport{}, err
		}
		if savedFile != "" {
			item.LocalMediaFileName = &savedFile
			if item.MediaFileName == nil {
				item.MediaFileName = &savedFile
			}
		}
	}
	tickAt := now
	if item.UpdatedAt.Time.After(tickAt) {
		tickAt = item.UpdatedAt.Time
	}
	hlc := c.tickHLC(item.HLCTimestamp, tickAt)
	item.HLCTimestamp = &hlc

	outcome, err := c.cfg.Store.Upsert(item)
	if err != nil || outcome.Status == store.UpsertIgnoredDuplicate ||
		(outcome.Status == store.UpsertUpdated && !strings.EqualFold(outcome.Item.ID, item.ID)) {
		if savedFile != "" && c.cfg.MediaStore != nil && (err != nil || model.Deref(outcome.Item.LocalMediaFileName) != savedFile) {
			c.cfg.MediaStore.Delete(savedFile)
		}
		return DeliveryReport{Item: outcome.Item}, err
	}
	stored := outcome.Item

	var preSealed *model.SyncEnvelope
	if len(mediaData) <= InlineRelayThresholdBytes {
		wire := stored
		wire.LocalMediaFileName = nil
		if mediaData != nil {
			wire.PayloadData, wire.RemoteBlobID = mediaData, nil
		}
		env, err := c.cfg.Crypto.Seal(wire, c.cfg.DeviceID)
		if err != nil {
			return DeliveryReport{}, err
		}
		preSealed = &env
	}
	lanOK, relayOK, relayErr := c.dispatch(ctx, stored, mediaData, preSealed)
	if mediaData != nil {
		if !relayOK && relayErr != "" && stored.CanUseContent(time.Now().UTC()) {
			c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaTransferFailed, ItemID: stored.ID, Reason: relayErr})
		}
		c.PruneOrphanMediaFiles()
	}
	var channels []model.SyncChannelKind
	if lanOK {
		channels = append(channels, model.ChannelLAN)
	}
	if relayOK {
		channels = append(channels, model.ChannelRelay)
	}
	var primary *model.SyncChannelKind
	if len(channels) > 0 {
		ch := channels[0]
		primary = &ch
	}
	return DeliveryReport{Item: stored, RealtimeChannelUsed: primary, RealtimeChannelsUsed: channels}, nil
}

func (c *SyncCoordinator) dispatch(ctx context.Context, stored model.ClipItem, mediaData []byte, preSealed *model.SyncEnvelope) (lanOK, relayOK bool, relayErr string) {
	c.mu.Lock()
	lanT, relayT, blobC, lanOn, relayOn := c.lanSlot.transport, c.relSlot.transport, c.blobClient, c.prefs.IsLANEnabled, c.prefs.IsRelayEnabled
	c.mu.Unlock()
	lanReady := lanOn && lanT != nil && lanT.IsAvailable()
	relayReady := relayOn && ((relayT != nil && relayT.IsAvailable()) || blobC != nil)
	sendLAN := func() bool {
		if !stored.CanUseContent(time.Now()) {
			return false
		}
		if preSealed != nil {
			return lanT.Send(ctx, *preSealed) == nil
		}
		wire := stored
		wire.PayloadData, wire.LocalMediaFileName = mediaData, nil
		env, err := c.cfg.Crypto.Seal(wire, c.cfg.DeviceID)
		return err == nil && lanT.Send(ctx, env) == nil
	}
	if !relayReady {
		return lanReady && sendLAN(), false, ""
	}
	var wg sync.WaitGroup
	if lanReady {
		wg.Go(func() { lanOK = sendLAN() })
	}
	err := c.sendRelay(ctx, relayT, blobC, stored, mediaData, preSealed)
	wg.Wait()
	if err != nil {
		return lanOK, false, formatRelayError(err)
	}
	return lanOK, true, ""
}

func (c *SyncCoordinator) sendRelay(ctx context.Context, transport Transport, client BlobClient, item model.ClipItem, data []byte, inline *model.SyncEnvelope) error {
	if !item.CanUseContent(time.Now()) {
		return errors.New("item expired")
	}
	var env model.SyncEnvelope
	if inline != nil {
		env = *inline
	} else {
		if client == nil {
			return errors.New("Relay blob client not configured for large media")
		}
		creds, err := c.cfg.Crypto.SessionCredentials()
		if err != nil {
			return err
		}
		blobID := strings.ToLower(item.ID)
		encrypted, err := c.cfg.Crypto.SealBlob(data, crypto.BlobAAD(creds.RoomID, blobID))
		if err != nil {
			return err
		}
		if err := client.UploadBlob(ctx, creds.RoomID, blobID, encrypted, creds.RoomAuthToken); err != nil {
			return err
		}
		item.PayloadData, item.LocalMediaFileName, item.RemoteBlobID = nil, nil, &blobID
		env, err = c.cfg.Crypto.Seal(item, c.cfg.DeviceID)
		if err != nil {
			return err
		}
		if env.RoomID != creds.RoomID || !item.CanUseContent(time.Now()) {
			return errors.New("relay session or clip expired during upload")
		}
	}
	if transport != nil && transport.IsAvailable() && transport.Send(ctx, env) == nil {
		return nil
	}
	if client == nil {
		return errors.New("Relay not connected")
	}
	creds, err := c.cfg.Crypto.SessionCredentials()
	if err != nil {
		return err
	}
	if creds.RoomID != env.RoomID || !item.CanUseContent(time.Now()) {
		return errors.New("relay session or clip expired before publish")
	}
	return client.PublishEnvelope(ctx, env, creds.RoomAuthToken)
}

func (c *SyncCoordinator) HandleIncoming(ctx context.Context, envelope model.SyncEnvelope, channel model.SyncChannelKind, downloadRemoteMedia bool) *model.ClipItem {
	src := ReceiveSourceRealtime
	if envelope.IsBackfill {
		src = ReceiveSourceBackfill
	}
	if items := c.HandleIncomingBatch(ctx, []model.SyncEnvelope{envelope}, channel, downloadRemoteMedia, src); len(items) > 0 {
		return &items[0]
	}
	return nil
}

func (c *SyncCoordinator) HandleIncomingBatch(ctx context.Context, envelopes []model.SyncEnvelope, channel model.SyncChannelKind, downloadRemoteMedia bool, source ReceiveSource) []model.ClipItem {
	if source == "" {
		source = ReceiveSourceBackfill
	}
	var accepted []model.ClipItem
	var newest *model.ClipItem
	for _, env := range envelopes {
		saved, inserted := c.processIncomingOne(ctx, env, channel, downloadRemoteMedia)
		if saved == nil {
			continue
		}
		accepted = append(accepted, *saved)
		if inserted && (newest == nil || saved.CreatedAt.Time.After(newest.CreatedAt.Time)) {
			cp := saved.Clone()
			newest = &cp
		}
	}
	if newest != nil {
		c.emitRemoteItem(*newest, channel, source)
	}
	return accepted
}

func (c *SyncCoordinator) processIncomingOne(ctx context.Context, envelope model.SyncEnvelope, channel model.SyncChannelKind, downloadRemoteMedia bool) (*model.ClipItem, bool) {
	if envelope.SenderDeviceID == c.cfg.DeviceID {
		return nil, false
	}
	if expectedRoomID, err := c.cfg.Crypto.DeriveRoomID(); err != nil || !strings.EqualFold(envelope.RoomID, expectedRoomID) {
		return nil, false
	}
	item, err := c.cfg.Crypto.Open(envelope)
	if err != nil {
		c.emitDiagnostic(DiagnosticEvent{Kind: DiagDecryptionFailed, SenderDeviceID: envelope.SenderDeviceID, Channel: channel})
		return nil, false
	}
	if channel == model.ChannelRelay && !envelope.SentAt.Time.IsZero() {
		c.recordRelaySeenAt(envelope.SentAt.Time)
	}
	now := time.Now().UTC()
	if maxAllowed := now.Add(maxFutureClockSkew); item.CreatedAt.Time.After(maxAllowed) {
		item.CreatedAt = model.NewTimestamp(maxAllowed)
	}
	if h := model.Deref(item.HLCTimestamp); h != "" {
		c.mu.Lock()
		c.hlcClock.Receive(h, now)
		c.mu.Unlock()
	}
	if item.IsDeleted() {
		item.LocalMediaFileName, item.PayloadData, item.ThumbnailData, item.IsPinned = nil, nil, nil, false
		var prevMedia string
		if prev, err := c.cfg.Store.Item(item.ID, false); err == nil && prev != nil {
			prevMedia = model.Deref(prev.LocalMediaFileName)
		}
		outcome, err := c.cfg.Store.Upsert(item)
		if err != nil || outcome.Status == store.UpsertIgnoredDuplicate {
			return nil, false
		}
		if prevMedia != "" && c.cfg.MediaStore != nil {
			c.cfg.MediaStore.Delete(prevMedia)
		}
		return &outcome.Item, true
	}
	if !item.CanUseContent(now) {
		return nil, false
	}
	if item.OriginDeviceID == c.cfg.DeviceID {
		if existing, err := c.cfg.Store.Item(item.ID, false); err != nil || existing == nil {
			return nil, false
		}
	}
	item.LocalMediaFileName = nil
	var rawPayloadHash, freshlySavedFile string
	defer func() {
		if freshlySavedFile != "" && c.cfg.MediaStore != nil {
			c.cfg.MediaStore.Delete(freshlySavedFile)
		}
	}()
	if item.HasBinaryMedia() && len(item.PayloadData) > 0 {
		if !item.MatchesMediaHash(item.PayloadData) {
			return nil, false
		}
		rawPayloadHash = model.SHA256Hex(item.PayloadData)
		if c.cfg.MediaStore != nil {
			if saved, err := c.saveDetachedMedia(item.PayloadData, item); err == nil {
				sz := len(item.PayloadData)
				freshlySavedFile, item.LocalMediaFileName, item.MediaByteSize, item.PayloadData = saved, &saved, &sz, nil
			}
		}
	}
	outcome, err := c.cfg.Store.Upsert(item)
	if err != nil {
		return nil, false
	}
	normText := model.Deref(item.Text)
	if outcome.Status == store.UpsertIgnoredDuplicate {
		ex := outcome.Item
		same := ex.Kind == item.Kind && strings.EqualFold(ex.ContentHash, item.ContentHash)
		if same && !ex.IsDeleted() {
			c.SuppressLocalEchoHash(ex.ContentHash, normText, rawPayloadHash)
		}
		if freshlySavedFile != "" && !ex.IsDeleted() && same && ex.LocalMediaFileName == nil && item.MediaByteSize != nil {
			if updated, err := c.cfg.Store.AttachLocalMedia(ex, freshlySavedFile, *item.MediaByteSize); err == nil && updated != nil {
				savedName := freshlySavedFile
				freshlySavedFile = ""
				c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaReady, ItemID: updated.ID, LocalFileName: savedName})
				return updated, false
			}
		}
		if !ex.IsDeleted() && same && ex.CanUseContent(time.Now().UTC()) {
			return &ex, false
		}
		return nil, false
	}
	saved := outcome.Item
	if model.Deref(saved.LocalMediaFileName) == freshlySavedFile {
		freshlySavedFile = ""
	}
	c.SuppressLocalEchoHash(saved.ContentHash, normText, rawPayloadHash)
	if downloadRemoteMedia && saved.HasBinaryMedia() && saved.LocalMediaFileName == nil && saved.RemoteBlobID != nil {
		blobID := *saved.RemoteBlobID
		go func() { _, _ = c.ensureCoalescedBlobDownload(ctx, saved, blobID) }()
	}
	return &saved, true
}

func (c *SyncCoordinator) recordRelaySeenAt(ts time.Time) {
	utc := ts.UTC()
	c.mu.Lock()
	if utc.After(c.lastRelaySeenAt) {
		c.lastRelaySeenAt = utc
	}
	relayT := c.relSlot.transport
	c.mu.Unlock()
	if rt, ok := relayT.(*relay.Transport); ok && rt != nil {
		rt.SetLastSeenSince(utc)
	}
}

func (c *SyncCoordinator) PullRecent(ctx context.Context) ([]model.ClipItem, error) {
	return c.PullRecentWithOptions(ctx, relay.FetchRecentOptions{Limit: relay.DefaultPullRecentLimit})
}

func (c *SyncCoordinator) PullRecentWithOptions(ctx context.Context, opts relay.FetchRecentOptions) ([]model.ClipItem, error) {
	if opts.Limit <= 0 {
		opts.Limit = relay.DefaultPullRecentLimit
	}
	c.mu.Lock()
	blobC, relayURL := c.blobClient, c.prefs.RelayBaseURLString
	c.mu.Unlock()
	creds, err := c.cfg.Crypto.SessionCredentials()
	if err != nil {
		return nil, err
	}
	if blobC == nil {
		if relayURL == "" {
			relayURL = model.DefaultRelayURLFromEnv()
		}
		if blobC, err = relay.NewClient(relayURL, creds.RoomAuthToken, c.cfg.HTTPClient); err != nil {
			return nil, err
		}
	}
	var envelopes []model.SyncEnvelope
	if optClient, ok := blobC.(RecentOptionsBlobClient); ok {
		envelopes, err = optClient.FetchRecentWithOptions(ctx, creds.RoomID, c.cfg.DeviceID, creds.RoomAuthToken, opts)
	} else {
		envelopes, err = blobC.FetchRecent(ctx, creds.RoomID, c.cfg.DeviceID, creds.RoomAuthToken)
	}
	if err != nil {
		return nil, err
	}
	return c.HandleIncomingBatch(ctx, envelopes, model.ChannelRelay, true, ReceiveSourceBackfill), nil
}

func (c *SyncCoordinator) EnsureLocalMediaPath(ctx context.Context, item model.ClipItem) (string, error) {
	if !item.CanUseContent(time.Now().UTC()) || !item.HasBinaryMedia() || c.cfg.MediaStore == nil {
		return "", errors.New("clipnest/coordinator: media unavailable")
	}
	if f := model.Deref(item.LocalMediaFileName); f != "" && c.cfg.MediaStore.Exists(f) {
		return c.cfg.MediaStore.ValidatedPath(f)
	}
	if len(item.PayloadData) > 0 && item.MatchesMediaHash(item.PayloadData) {
		if saved, err := c.saveDetachedMedia(item.PayloadData, item); err == nil {
			return c.cfg.MediaStore.ValidatedPath(saved)
		}
	}
	if item.RemoteBlobID != nil {
		return c.ensureCoalescedBlobDownload(ctx, item, *item.RemoteBlobID)
	}
	return "", errors.New("clipnest/coordinator: no local or remote media available")
}

func (c *SyncCoordinator) TogglePinAndSync(ctx context.Context, id string) (*model.ClipItem, error) {
	now := time.Now().UTC()
	existing, err := c.cfg.Store.Item(id, false)
	if err != nil || existing == nil || !existing.CanUseContent(now) {
		return nil, err
	}
	hlc := c.tickHLC(existing.HLCTimestamp, now)
	updated := existing.Clone()
	updated.IsPinned, updated.UpdatedAt, updated.HLCTimestamp = !updated.IsPinned, model.Timestamp{Time: model.MonotonicUpdatedAt(existing.UpdatedAt.Time, now)}, &hlc
	outcome, err := c.cfg.Store.Upsert(updated)
	if err != nil {
		return nil, err
	}
	wire := outcome.Item.Clone()
	wire.LocalMediaFileName, wire.PayloadData = nil, nil
	env, err := c.cfg.Crypto.Seal(wire, c.cfg.DeviceID)
	if err != nil {
		return &outcome.Item, err
	}
	env.IsBackfill = true
	c.dispatch(ctx, outcome.Item, nil, &env)
	return &outcome.Item, nil
}

func (c *SyncCoordinator) latestActiveItem() *model.ClipItem {
	if reader, ok := c.cfg.Store.(interface {
		LatestActiveItem() (*model.ClipItem, error)
	}); ok {
		latest, _ := reader.LatestActiveItem()
		return latest
	}
	items, err := c.cfg.Store.List(0, "", false)
	if err != nil || len(items) == 0 {
		return nil
	}
	best := items[0]
	for _, it := range items[1:] {
		if it.CreatedAt.Time.After(best.CreatedAt.Time) {
			best = it
		}
	}
	return &best
}

func (c *SyncCoordinator) Delete(id string) error {
	if err := c.cfg.Store.Delete(id); err != nil {
		return err
	}
	c.PruneOrphanMediaFiles()
	return nil
}

func (c *SyncCoordinator) DeleteAndSync(ctx context.Context, id string) error {
	now := time.Now().UTC()
	existing, err := c.cfg.Store.Item(id, true)
	if err != nil {
		return err
	}
	base := model.ClipItem{
		ID: id, Kind: model.KindText, OriginDeviceID: c.cfg.DeviceID, OriginDeviceName: c.cfg.DeviceName,
		Tags: []string{}, CreatedAt: model.Timestamp{Time: now}, UpdatedAt: model.Timestamp{Time: now},
	}
	if existing != nil {
		base = *existing
	}
	outcome, err := c.cfg.Store.Upsert(store.MakeTombstone(base, now, c.tickHLC(base.HLCTimestamp, now)))
	if err != nil || outcome.Status == store.UpsertIgnoredDuplicate {
		return err
	}
	if f := model.Deref(base.LocalMediaFileName); existing != nil && f != "" && c.cfg.MediaStore != nil {
		c.cfg.MediaStore.Delete(f)
	}
	env, err := c.cfg.Crypto.Seal(outcome.Item, c.cfg.DeviceID)
	if err != nil {
		return err
	}
	c.dispatch(ctx, outcome.Item, nil, &env)
	return nil
}

func (c *SyncCoordinator) PruneOrphanMediaFiles() {
	if c.cfg.MediaStore == nil {
		return
	}
	items, err := c.cfg.Store.List(0, "", false)
	if err != nil {
		return
	}
	keep := make(map[string]struct{}, len(items))
	for _, it := range items {
		if it.LocalMediaFileName != nil {
			keep[*it.LocalMediaFileName] = struct{}{}
		}
	}
	c.cfg.MediaStore.PruneOrphans(keep)
}

func (c *SyncCoordinator) ensureCoalescedBlobDownload(ctx context.Context, item model.ClipItem, blobID string) (string, error) {
	c.mu.Lock()
	if ex, ok := c.inFlightDownloads[item.ID]; ok && ex.contentHash == item.ContentHash && ex.blobID == blobID {
		c.mu.Unlock()
		select {
		case <-ex.done:
			return ex.path, ex.err
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	entry := &inFlightDownload{contentHash: item.ContentHash, blobID: blobID, done: make(chan struct{})}
	c.inFlightDownloads[item.ID] = entry
	c.mu.Unlock()
	entry.path, entry.err = c.downloadAndAttachBlob(ctx, item, blobID)
	close(entry.done)
	c.mu.Lock()
	if c.inFlightDownloads[item.ID] == entry {
		delete(c.inFlightDownloads, item.ID)
	}
	c.mu.Unlock()
	return entry.path, entry.err
}

func (c *SyncCoordinator) downloadAndAttachBlob(ctx context.Context, item model.ClipItem, blobID string) (string, error) {
	c.mu.Lock()
	blobC := c.blobClient
	c.mu.Unlock()
	if blobC == nil || c.cfg.MediaStore == nil {
		return "", errors.New("clipnest/coordinator: blob client or media store unavailable")
	}
	creds, err := c.cfg.Crypto.SessionCredentials()
	if err != nil {
		return "", err
	}
	fail := func(err error) (string, error) {
		c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaTransferFailed, ItemID: item.ID, Reason: formatRelayError(err)})
		return "", err
	}
	encrypted, err := blobC.DownloadBlob(ctx, creds.RoomID, blobID, creds.RoomAuthToken)
	if err != nil {
		return fail(err)
	}
	plaintext, err := c.cfg.Crypto.OpenBlob(encrypted, crypto.BlobAAD(creds.RoomID, blobID))
	if err != nil {
		return fail(err)
	}
	if !item.MatchesMediaHash(plaintext) {
		return fail(errors.New("media contentHash verification failed"))
	}
	savedName, err := c.saveDetachedMedia(plaintext, item)
	if err != nil {
		return "", err
	}
	if updated, err := c.cfg.Store.AttachLocalMedia(item, savedName, len(plaintext)); err != nil || updated == nil {
		c.cfg.MediaStore.Delete(savedName)
		if err != nil {
			return "", err
		}
		return "", errors.New("clipnest/coordinator: item removed before blob attach")
	}
	c.SuppressLocalEchoHash(item.ContentHash, "", model.SHA256Hex(plaintext))
	c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaReady, ItemID: item.ID, LocalFileName: savedName})
	return c.cfg.MediaStore.ValidatedPath(savedName)
}

func (c *SyncCoordinator) saveDetachedMedia(data []byte, item model.ClipItem) (string, error) {
	return c.cfg.MediaStore.Save(data, model.NewUUID(), store.FileExtension(item.Kind, model.Deref(item.MediaMimeType), model.Deref(item.MediaFileName)))
}

func (c *SyncCoordinator) emitRemoteItem(item model.ClipItem, ch model.SyncChannelKind, source ReceiveSource) {
	c.cbMu.RLock()
	fn, fnSrc := c.cfg.OnRemoteItemReceived, c.cfg.OnRemoteItemReceivedWithSource
	c.cbMu.RUnlock()
	if fnSrc != nil {
		fnSrc(item, ch, source)
	}
	if fn != nil {
		fn(item, ch)
	}
}

func (c *SyncCoordinator) emitDiagnostic(ev DiagnosticEvent) {
	c.cbMu.RLock()
	fn := c.cfg.OnDiagnosticEvent
	c.cbMu.RUnlock()
	if fn != nil {
		fn(ev)
	}
}

func (c *SyncCoordinator) notifyStatus() {
	c.cbMu.RLock()
	fn := c.cfg.OnStatusChanged
	c.cbMu.RUnlock()
	if fn != nil {
		fn(c.RuntimeStatus())
	}
}

func formatRelayError(err error) string {
	var httpErr *relay.HTTPError
	if errors.As(err, &httpErr) {
		switch httpErr.StatusCode {
		case 413:
			return "media exceeds Relay file size limit"
		case 429:
			return "rate limited by Relay; retry shortly"
		}
	}
	return err.Error()
}
