package coordinator

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/http"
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
	// InlineRelayThresholdBytes matches Swift SyncCoordinator.inlineRelayThresholdBytes (384 KiB).
	// Binary payloads larger than 384 KiB are encrypted with blobKey + AAD and uploaded to Relay blob storage.
	InlineRelayThresholdBytes = 384 * 1024

	// DefaultEchoSuppressionTTL is how long recently received/copied content is suppressed
	// from being re-captured and broadcast back as a local clip.
	DefaultEchoSuppressionTTL = 30 * time.Second

	// maxEchoSuppressionEntries bounds the in-memory echo suppression cache.
	maxEchoSuppressionEntries = 128

	// maxFutureClockSkew caps incoming remote timestamps to prevent fast peer clocks
	// from pinning pulled clips above local captures.
	maxFutureClockSkew = 5 * time.Second

	// backfillCoalesceWindow groups back-to-back WS replay frames into one batch.
	backfillCoalesceWindow = 25 * time.Millisecond
)

// ReceiveSource distinguishes live realtime pushes from pulled/replayed backfill items.
type ReceiveSource string

const (
	ReceiveSourceRealtime ReceiveSource = "realtime"
	ReceiveSourceBackfill ReceiveSource = "backfill"
)

// Transport is the shared interface implemented by relay.Transport, lan.Transport, and test mocks.
type Transport interface {
	Channel() model.SyncChannelKind
	IsAvailable() bool
	Start(ctx context.Context) error
	Stop()
	Send(ctx context.Context, envelope model.SyncEnvelope) error
	Incoming() <-chan model.SyncEnvelope
}

// BlobClient is the HTTP Relay client interface implemented by *relay.Client and test mocks.
type BlobClient interface {
	PublishEnvelope(ctx context.Context, envelope model.SyncEnvelope, overrideToken string) error
	FetchRecent(ctx context.Context, roomID, deviceID string, overrideToken string) ([]model.SyncEnvelope, error)
	UploadBlob(ctx context.Context, roomID, blobID string, ciphertext []byte, overrideToken string) error
	DownloadBlob(ctx context.Context, roomID, blobID string, overrideToken string) ([]byte, error)
}

// RecentOptionsBlobClient is an optional extension of BlobClient supporting `since` and `limit`.
type RecentOptionsBlobClient interface {
	FetchRecentWithOptions(ctx context.Context, roomID, deviceID string, overrideToken string, opts relay.FetchRecentOptions) ([]model.SyncEnvelope, error)
}

// DiagnosticKind classifies coordinator diagnostic callbacks.
type DiagnosticKind string

const (
	DiagDecryptionFailed    DiagnosticKind = "decryption_failed"
	DiagMediaReady          DiagnosticKind = "media_ready"
	DiagMediaTransferFailed DiagnosticKind = "media_transfer_failed"
)

// DiagnosticEvent reports non-fatal sync diagnostics to the host UI.
type DiagnosticEvent struct {
	Kind           DiagnosticKind
	SenderDeviceID string
	Channel        model.SyncChannelKind
	ItemID         string
	LocalFileName  string
	Reason         string
}

// RuntimeStatus is a snapshot of active sync channel states for UI display.
type RuntimeStatus struct {
	LANEnabled      bool      `json:"lanEnabled"`
	LANConnected    bool      `json:"lanConnected"`
	LANState        lan.State `json:"lanState"`
	RelayEnabled    bool      `json:"relayEnabled"`
	RelayConnected  bool      `json:"relayConnected"`
	RelayURL        string    `json:"relayURL"`
	RoomFingerprint string    `json:"roomFingerprint"`
	RoomID          string    `json:"roomID"`
}

// DeliveryReport summarizes which channels delivered a newly captured local item.
type DeliveryReport struct {
	Item                 model.ClipItem
	RealtimeChannelUsed  *model.SyncChannelKind
	RealtimeChannelsUsed []model.SyncChannelKind
	Suppressed           bool
}

// Config configures a SyncCoordinator.
type Config struct {
	DeviceID         string
	DeviceName       string
	Store            store.ClipStore
	MediaStore       *store.MediaFileStore
	PreferencesStore *store.PreferencesStore
	Preferences      *model.SyncPreferences
	Crypto           *crypto.E2EECrypto

	// Optional injected transports/clients (primarily for tests or custom TLS-PSK connectors).
	// When nil, SyncCoordinator builds standard lan.Transport / relay.Transport / relay.Client
	// dynamically from Preferences and Crypto.
	LANTransport   Transport
	RelayTransport Transport
	BlobClient     BlobClient

	// Optional TLS-PSK hooks forwarded to auto-created lan.Transport instances.
	LANSecureDialer   lan.SecureDialer
	LANSecureListener lan.SecureListener
	DisableMDNS       bool
	HTTPClient        *http.Client

	OnRemoteItemReceived           func(model.ClipItem, model.SyncChannelKind)
	OnRemoteItemReceivedWithSource func(model.ClipItem, model.SyncChannelKind, ReceiveSource)
	OnDiagnosticEvent              func(DiagnosticEvent)
	OnStatusChanged                func(RuntimeStatus)
}

type inFlightDownload struct {
	contentHash string
	blobID      string
	done        chan struct{}
	path        string
	err         error
}

// SyncCoordinator orchestrates local persistence, E2EE encryption, independently toggleable
// LAN & Relay transports, encrypted media blob offloading (>384 KiB), and UUID deduplication.
type SyncCoordinator struct {
	deviceID   string
	deviceName string
	store      store.ClipStore
	mediaStore *store.MediaFileStore
	prefsStore *store.PreferencesStore
	crypto     *crypto.E2EECrypto

	injectedLAN   bool
	injectedRelay bool
	injectedBlob  bool

	lanSecureDialer   lan.SecureDialer
	lanSecureListener lan.SecureListener
	disableMDNS       bool
	httpClient        *http.Client

	mu             sync.Mutex
	prefs          model.SyncPreferences
	running        bool
	runCtx         context.Context
	runCancel      context.CancelFunc
	lanTransport   Transport
	lanCancel      context.CancelFunc
	relayTransport Transport
	relayCancel    context.CancelFunc
	blobClient     BlobClient

	inFlightDownloads map[string]*inFlightDownload
	lastRelaySeenAt   time.Time
	hlcClock          model.HybridLogicalClock

	echoMu    sync.Mutex
	echoCache map[string]time.Time

	cbMu                           sync.RWMutex
	onRemoteItemReceived           func(model.ClipItem, model.SyncChannelKind)
	onRemoteItemReceivedWithSource func(model.ClipItem, model.SyncChannelKind, ReceiveSource)
	onDiagnosticEvent              func(DiagnosticEvent)
	onStatusChanged                func(RuntimeStatus)
}

// New creates a SyncCoordinator.
func New(cfg Config) (*SyncCoordinator, error) {
	if cfg.Store == nil {
		return nil, errors.New("clipnest/coordinator: Store is required")
	}
	if cfg.Crypto == nil {
		return nil, errors.New("clipnest/coordinator: Crypto is required")
	}
	deviceID := strings.TrimSpace(cfg.DeviceID)
	if deviceID == "" {
		deviceID = "go-" + strings.ToLower(model.NewUUID()[:8])
	}
	deviceName := strings.TrimSpace(cfg.DeviceName)
	if deviceName == "" {
		deviceName = "ClipNest Desktop"
	}

	var prefs model.SyncPreferences
	if cfg.Preferences != nil {
		prefs = cfg.Preferences.Normalized()
	} else if cfg.PreferencesStore != nil {
		loaded, err := cfg.PreferencesStore.Load()
		if err != nil {
			prefs = model.DefaultSyncPreferences()
		} else {
			prefs = loaded
		}
	} else {
		prefs = model.DefaultSyncPreferences()
	}

	sc := &SyncCoordinator{
		deviceID:             deviceID,
		deviceName:           deviceName,
		store:                cfg.Store,
		mediaStore:           cfg.MediaStore,
		prefsStore:           cfg.PreferencesStore,
		crypto:               cfg.Crypto,
		prefs:                prefs,
		lanTransport:         cfg.LANTransport,
		relayTransport:       cfg.RelayTransport,
		blobClient:           cfg.BlobClient,
		injectedLAN:          cfg.LANTransport != nil,
		injectedRelay:        cfg.RelayTransport != nil,
		injectedBlob:         cfg.BlobClient != nil,
		lanSecureDialer:      cfg.LANSecureDialer,
		lanSecureListener:    cfg.LANSecureListener,
		disableMDNS:          cfg.DisableMDNS,
		httpClient:           cfg.HTTPClient,
		inFlightDownloads:              make(map[string]*inFlightDownload),
		hlcClock:                       model.NewHybridLogicalClock(deviceID),
		echoCache:                      make(map[string]time.Time),
		onRemoteItemReceived:           cfg.OnRemoteItemReceived,
		onRemoteItemReceivedWithSource: cfg.OnRemoteItemReceivedWithSource,
		onDiagnosticEvent:              cfg.OnDiagnosticEvent,
		onStatusChanged:                cfg.OnStatusChanged,
	}
	return sc, nil
}

// DeviceID returns the local device identifier.
func (c *SyncCoordinator) DeviceID() string { return c.deviceID }

// DeviceName returns the local device display name.
func (c *SyncCoordinator) DeviceName() string { return c.deviceName }

// SetOnRemoteItemReceived registers a callback invoked when a new remote ClipItem is saved.
func (c *SyncCoordinator) SetOnRemoteItemReceived(fn func(model.ClipItem, model.SyncChannelKind)) {
	c.cbMu.Lock()
	c.onRemoteItemReceived = fn
	c.cbMu.Unlock()
}

// SetOnRemoteItemReceivedWithSource registers a source-aware callback distinguishing
// realtime remote pushes from backfill batches.
func (c *SyncCoordinator) SetOnRemoteItemReceivedWithSource(fn func(model.ClipItem, model.SyncChannelKind, ReceiveSource)) {
	c.cbMu.Lock()
	c.onRemoteItemReceivedWithSource = fn
	c.cbMu.Unlock()
}

// SuppressLocalEcho marks a ClipItem's content hash, normalized text, and raw media payload hash
// in the bounded 30s echo-suppression cache so local clipboard writeback does not re-capture or re-push it.
func (c *SyncCoordinator) SuppressLocalEcho(item model.ClipItem) {
	var normText string
	if item.Text != nil {
		normText = *item.Text
	}
	var rawHash string
	if len(item.PayloadData) > 0 {
		rawHash = sha256Hex(item.PayloadData)
	} else if item.LocalMediaFileName != nil && c.mediaStore != nil {
		if data, err := c.mediaStore.LoadData(*item.LocalMediaFileName); err == nil && len(data) > 0 {
			rawHash = sha256Hex(data)
		}
	}
	c.SuppressLocalEchoHash(item.ContentHash, normText, rawHash)
}

// SuppressLocalEchoHash inserts explicit contentHash, normalizedText, and/or rawPayloadHash keys
// into the bounded 30s echo-suppression cache.
func (c *SyncCoordinator) SuppressLocalEchoHash(contentHash, normalizedText, rawPayloadHash string) {
	c.suppressLocalEchoWithTTL(contentHash, normalizedText, rawPayloadHash, DefaultEchoSuppressionTTL)
}

func (c *SyncCoordinator) suppressLocalEchoWithTTL(contentHash, normalizedText, rawPayloadHash string, ttl time.Duration) {
	if ttl <= 0 {
		ttl = DefaultEchoSuppressionTTL
	}
	now := time.Now().UTC()
	exp := now.Add(ttl)

	var keys []string
	if h := strings.TrimSpace(contentHash); h != "" {
		keys = append(keys, "ch:"+h)
	}
	if nt := normalizeTextForEcho(normalizedText); nt != "" {
		keys = append(keys, "txt:"+sha256Hex([]byte(nt)))
	}
	if rh := strings.TrimSpace(rawPayloadHash); rh != "" {
		keys = append(keys, "raw:"+rh)
	}
	if len(keys) == 0 {
		return
	}

	c.echoMu.Lock()
	defer c.echoMu.Unlock()
	c.pruneEchoCacheLocked(now)
	for _, k := range keys {
		if _, exists := c.echoCache[k]; !exists && len(c.echoCache) >= maxEchoSuppressionEntries {
			c.evictOldestEchoLocked()
		}
		c.echoCache[k] = exp
	}
}

func (c *SyncCoordinator) isEchoSuppressed(contentHash string, textCandidates []string, rawPayloadHash string) bool {
	now := time.Now().UTC()
	c.echoMu.Lock()
	defer c.echoMu.Unlock()
	c.pruneEchoCacheLocked(now)

	if h := strings.TrimSpace(contentHash); h != "" {
		if exp, ok := c.echoCache["ch:"+h]; ok && exp.After(now) {
			return true
		}
	}
	for _, tc := range textCandidates {
		if nt := normalizeTextForEcho(tc); nt != "" {
			if exp, ok := c.echoCache["txt:"+sha256Hex([]byte(nt))]; ok && exp.After(now) {
				return true
			}
		}
	}
	if rh := strings.TrimSpace(rawPayloadHash); rh != "" {
		if exp, ok := c.echoCache["raw:"+rh]; ok && exp.After(now) {
			return true
		}
	}
	return false
}

func (c *SyncCoordinator) pruneEchoCacheLocked(now time.Time) {
	for k, exp := range c.echoCache {
		if !exp.After(now) {
			delete(c.echoCache, k)
		}
	}
}

func (c *SyncCoordinator) evictOldestEchoLocked() {
	var oldestKey string
	var oldestExp time.Time
	first := true
	for k, exp := range c.echoCache {
		if first || exp.Before(oldestExp) {
			oldestKey = k
			oldestExp = exp
			first = false
		}
	}
	if !first {
		delete(c.echoCache, oldestKey)
	}
}

func normalizeTextForEcho(s string) string {
	return strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// SetOnDiagnosticEvent registers a callback for sync diagnostic events.
func (c *SyncCoordinator) SetOnDiagnosticEvent(fn func(DiagnosticEvent)) {
	c.cbMu.Lock()
	c.onDiagnosticEvent = fn
	c.cbMu.Unlock()
}

// SetOnStatusChanged registers a callback invoked when channel runtime status changes.
func (c *SyncCoordinator) SetOnStatusChanged(fn func(RuntimeStatus)) {
	c.cbMu.Lock()
	c.onStatusChanged = fn
	c.cbMu.Unlock()
}

// Preferences returns a copy of the current sync preferences.
func (c *SyncCoordinator) Preferences() model.SyncPreferences {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.prefs
}

// RoomFingerprint returns the 8-char uppercase room fingerprint (or "KEY-ERR").
func (c *SyncCoordinator) RoomFingerprint() string {
	return c.crypto.RoomFingerprint()
}

// RoomID returns the 48-char lowercase hex roomID.
func (c *SyncCoordinator) RoomID() (string, error) {
	return c.crypto.DeriveRoomID()
}

// ExportSyncKey returns "clipnest-key:<base64>".
func (c *SyncCoordinator) ExportSyncKey() (string, error) {
	return c.crypto.ExportSyncKey()
}

// ExportMasterKeyBase64 returns the raw Base64 master key.
func (c *SyncCoordinator) ExportMasterKeyBase64() (string, error) {
	return c.crypto.ExportMasterKeyBase64()
}

// RuntimeStatus returns the live channel status snapshot.
func (c *SyncCoordinator) RuntimeStatus() RuntimeStatus {
	c.mu.Lock()
	prefs := c.prefs
	lanT := c.lanTransport
	relayT := c.relayTransport
	c.mu.Unlock()

	lanState := lan.StateOff
	lanConn := false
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

	relayConn := relayT != nil && relayT.IsAvailable()
	roomID, _ := c.crypto.DeriveRoomID()

	return RuntimeStatus{
		LANEnabled:      prefs.IsLANEnabled,
		LANConnected:    lanConn,
		LANState:        lanState,
		RelayEnabled:    prefs.IsRelayEnabled,
		RelayConnected:  relayConn,
		RelayURL:        prefs.RelayBaseURLString,
		RoomFingerprint: c.crypto.RoomFingerprint(),
		RoomID:          roomID,
	}
}

// Start activates enabled sync channels (LAN and/or Relay) and begins receiving envelopes.
func (c *SyncCoordinator) Start(ctx context.Context) error {
	c.mu.Lock()
	if c.running {
		c.mu.Unlock()
		return nil
	}
	runCtx, cancel := context.WithCancel(ctx)
	c.running = true
	c.runCtx = runCtx
	c.runCancel = cancel
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	if lanEnabled {
		_ = c.startLAN(runCtx)
	}
	if relayEnabled {
		_ = c.startRelay(runCtx)
	}
	c.notifyStatus()
	return nil
}

// Stop halts all active transports and listeners cleanly.
func (c *SyncCoordinator) Stop() {
	c.mu.Lock()
	if !c.running {
		c.mu.Unlock()
		return
	}
	c.running = false
	cancel := c.runCancel
	c.runCancel = nil
	c.runCtx = nil
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	c.stopLAN()
	c.stopRelay()
	c.notifyStatus()
}

// SetLANEnabled independently toggles the LAN channel immediately and persists preferences.
func (c *SyncCoordinator) SetLANEnabled(ctx context.Context, enabled bool) error {
	c.mu.Lock()
	c.prefs.IsLANEnabled = enabled
	prefs := c.prefs
	running := c.running
	runCtx := c.runCtx
	c.mu.Unlock()

	if err := c.persistPrefs(prefs); err != nil {
		return err
	}
	if running {
		if enabled {
			if runCtx == nil {
				runCtx = ctx
			}
			_ = c.startLAN(runCtx)
		} else {
			c.stopLAN()
		}
	}
	c.notifyStatus()
	return nil
}

// SetRelayEnabled independently toggles the Relay channel immediately and persists preferences.
func (c *SyncCoordinator) SetRelayEnabled(ctx context.Context, enabled bool) error {
	c.mu.Lock()
	c.prefs.IsRelayEnabled = enabled
	prefs := c.prefs
	running := c.running
	runCtx := c.runCtx
	c.mu.Unlock()

	if err := c.persistPrefs(prefs); err != nil {
		return err
	}
	if running {
		if enabled {
			if runCtx == nil {
				runCtx = ctx
			}
			if err := c.startRelay(runCtx); err != nil {
				c.notifyStatus()
				return err
			}
		} else {
			c.stopRelay()
		}
	}
	c.notifyStatus()
	return nil
}

// SetRelayURL validates and applies a new Relay server URL, restarting Relay if enabled & running.
func (c *SyncCoordinator) SetRelayURL(ctx context.Context, rawURL string) error {
	u, err := relay.ParseBaseURL(rawURL)
	if err != nil {
		return err
	}
	c.mu.Lock()
	c.prefs.RelayBaseURLString = u.String()
	prefs := c.prefs
	running := c.running
	runCtx := c.runCtx
	c.mu.Unlock()

	if err := c.persistPrefs(prefs); err != nil {
		return err
	}
	if running && prefs.IsRelayEnabled {
		c.stopRelay()
		if runCtx == nil {
			runCtx = ctx
		}
		if err := c.startRelay(runCtx); err != nil {
			c.notifyStatus()
			return err
		}
	}
	c.notifyStatus()
	return nil
}

// ResetRelayURL restores the optional default Relay URL (or clears it when no default is configured).
func (c *SyncCoordinator) ResetRelayURL(ctx context.Context) error {
	defaultURL := model.DefaultRelayURLFromEnv()
	if defaultURL != "" {
		return c.SetRelayURL(ctx, defaultURL)
	}
	c.mu.Lock()
	c.prefs.RelayBaseURLString = ""
	prefs := c.prefs
	running := c.running
	c.mu.Unlock()

	if err := c.persistPrefs(prefs); err != nil {
		return err
	}
	if running {
		c.stopRelay()
	}
	c.notifyStatus()
	return nil
}

// ApplyPassphrase derives a new master key from passphrase (PBKDF2 600k) and restarts active channels.
func (c *SyncCoordinator) ApplyPassphrase(ctx context.Context, passphrase string) error {
	if err := c.crypto.ApplyPassphrase(passphrase); err != nil {
		return err
	}
	return c.restartActiveChannels(ctx)
}

// ImportMasterKey imports a Base64 master key (with or without `clipnest-key:` prefix) and restarts active channels.
func (c *SyncCoordinator) ImportMasterKey(ctx context.Context, keyOrBase64 string) error {
	if err := c.crypto.ImportMasterKeyBase64(keyOrBase64); err != nil {
		return err
	}
	return c.restartActiveChannels(ctx)
}

func (c *SyncCoordinator) restartActiveChannels(ctx context.Context) error {
	c.mu.Lock()
	running := c.running
	runCtx := c.runCtx
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	if running {
		if runCtx == nil {
			runCtx = ctx
		}
		c.stopLAN()
		c.stopRelay()
		if lanEnabled {
			_ = c.startLAN(runCtx)
		}
		if relayEnabled {
			_ = c.startRelay(runCtx)
		}
	}
	c.notifyStatus()
	return nil
}

func (c *SyncCoordinator) startLAN(parentCtx context.Context) error {
	c.mu.Lock()
	if c.lanCancel != nil {
		c.mu.Unlock()
		return nil
	}
	lanT := c.lanTransport
	if lanT == nil && !c.injectedLAN {
		creds, err := c.crypto.TransportCredentials()
		if err != nil {
			c.mu.Unlock()
			return err
		}
		dialer := c.lanSecureDialer
		listener := c.lanSecureListener
		if dialer == nil && listener == nil {
			cnl2 := lan.NewCNL2Provider()
			dialer = cnl2
			listener = cnl2
		}
		lanT = lan.NewTransport(lan.TransportConfig{
			DeviceID:       c.deviceID,
			Credentials:    creds.LAN,
			EnableMDNS:     !c.disableMDNS,
			SecureDialer:   dialer,
			SecureListener: listener,
			OnStateChange: func(_ lan.State) {
				c.notifyStatus()
			},
		})
		c.lanTransport = lanT
	}
	if lanT == nil {
		c.mu.Unlock()
		return nil
	}
	chCtx, cancel := context.WithCancel(parentCtx)
	c.lanCancel = cancel
	c.mu.Unlock()

	if err := lanT.Start(chCtx); err != nil {
		cancel()
		c.mu.Lock()
		c.lanCancel = nil
		c.mu.Unlock()
		return err
	}
	go c.consumeIncoming(chCtx, lanT)
	return nil
}

func (c *SyncCoordinator) stopLAN() {
	c.mu.Lock()
	cancel := c.lanCancel
	lanT := c.lanTransport
	c.lanCancel = nil
	if !c.injectedLAN {
		c.lanTransport = nil
	}
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if lanT != nil {
		lanT.Stop()
	}
}

func (c *SyncCoordinator) startRelay(parentCtx context.Context) error {
	c.mu.Lock()
	if c.relayCancel != nil {
		c.mu.Unlock()
		return nil
	}
	relayURL := strings.TrimSpace(c.prefs.RelayBaseURLString)
	if relayURL == "" {
		relayURL = model.DefaultRelayURLFromEnv()
	}
	relayT := c.relayTransport
	if relayT == nil && !c.injectedRelay {
		if relayURL == "" {
			c.mu.Unlock()
			return nil
		}
		creds, err := c.crypto.SessionCredentials()
		if err != nil {
			c.mu.Unlock()
			return err
		}
		var initialSince *time.Time
		if !c.lastRelaySeenAt.IsZero() {
			ts := c.lastRelaySeenAt
			initialSince = &ts
		}
		rt, err := relay.NewTransport(relay.TransportConfig{
			BaseURL:       relayURL,
			RoomID:        creds.RoomID,
			DeviceID:      c.deviceID,
			RoomAuthToken: creds.RoomAuthToken,
			ReplayLimit:   relay.DefaultReconnectReplayLimit,
			InitialSince:  initialSince,
			OnStateChange: func(_ bool) {
				c.notifyStatus()
			},
		})
		if err != nil {
			c.mu.Unlock()
			return err
		}
		relayT = rt
		c.relayTransport = rt

		if !c.injectedBlob {
			if bc, err := relay.NewClient(relayURL, creds.RoomAuthToken, c.httpClient); err == nil {
				c.blobClient = bc
			}
		}
	}
	if relayT == nil {
		c.mu.Unlock()
		return nil
	}
	chCtx, cancel := context.WithCancel(parentCtx)
	c.relayCancel = cancel
	c.mu.Unlock()

	if err := relayT.Start(chCtx); err != nil {
		cancel()
		c.mu.Lock()
		c.relayCancel = nil
		c.mu.Unlock()
		return err
	}
	go c.consumeIncoming(chCtx, relayT)
	return nil
}

func (c *SyncCoordinator) stopRelay() {
	c.mu.Lock()
	cancel := c.relayCancel
	relayT := c.relayTransport
	c.relayCancel = nil
	if !c.injectedRelay {
		c.relayTransport = nil
	}
	if !c.injectedBlob {
		c.blobClient = nil
	}
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if relayT != nil {
		relayT.Stop()
	}
}

func (c *SyncCoordinator) consumeIncoming(ctx context.Context, t Transport) {
	ch := t.Incoming()
	kind := t.Channel()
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

			// Coalesce bursty backfill frames (e.g. Relay WS reconnect replay) into a single batch
			// so HandleIncomingBatch notifies the host callback at most once.
			batch := []model.SyncEnvelope{env}
			var pendingRealtime *model.SyncEnvelope
			timer := time.NewTimer(backfillCoalesceWindow)
		drainLoop:
			for len(batch) < 32 {
				select {
				case <-ctx.Done():
					timer.Stop()
					return
				case nextEnv, ok := <-ch:
					if !ok {
						timer.Stop()
						c.HandleIncomingBatch(ctx, batch, kind, true, ReceiveSourceBackfill)
						return
					}
					if nextEnv.IsBackfill {
						batch = append(batch, nextEnv)
						if !timer.Stop() {
							select {
							case <-timer.C:
							default:
							}
						}
						timer.Reset(backfillCoalesceWindow)
					} else {
						timer.Stop()
						e := nextEnv
						pendingRealtime = &e
						break drainLoop
					}
				case <-timer.C:
					break drainLoop
				}
			}
			c.HandleIncomingBatch(ctx, batch, kind, true, ReceiveSourceBackfill)
			if pendingRealtime != nil {
				c.HandleIncoming(ctx, *pendingRealtime, kind, true)
			}
		}
	}
}

// CaptureLocalText classifies, optionally cleans tracking URLs, stores, and syncs a local text clipboard item.
func (c *SyncCoordinator) CaptureLocalText(ctx context.Context, text string, expiresAt *time.Time) (DeliveryReport, error) {
	var expTS *model.Timestamp
	if expiresAt != nil {
		ts := model.NewTimestamp(*expiresAt)
		expTS = &ts
	}
	if model.IsExcludedSecretText(text) {
		skipped := model.ClipItem{
			ID:               model.NewUUID(),
			Kind:             model.KindText,
			OriginDeviceID:   c.deviceID,
			OriginDeviceName: c.deviceName,
			Tags:             []string{},
			CreatedAt:        model.NowTimestamp(),
			UpdatedAt:        model.NowTimestamp(),
			ExpiresAt:        expTS,
		}
		return DeliveryReport{Item: skipped}, nil
	}

	classification := model.ClassifyText(text)
	finalText := text
	if classification.Kind == model.KindURL && c.Preferences().AutoCleanTrackingURLs {
		finalText = model.CleanTrackingParameters(text)
	}
	txtCopy := finalText
	item := model.NewClipItem(classification.Kind, &txtCopy, nil, c.deviceID, c.deviceName)
	item.Tags = classification.Tags
	item.ExpiresAt = expTS

	// Check echo suppression before inserting or broadcasting (also check pre-cleaned text
	// in case URL tracking param cleanup altered finalText relative to the remote item).
	textCandidates := []string{finalText}
	if text != finalText {
		textCandidates = append(textCandidates, text)
	}
	if c.isEchoSuppressed(item.ContentHash, textCandidates, "") {
		return DeliveryReport{Item: item, Suppressed: true}, nil
	}
	return c.CaptureLocalItem(ctx, item)
}

// CaptureLocalImage stores and syncs a local image clipboard item.
func (c *SyncCoordinator) CaptureLocalImage(
	ctx context.Context,
	imageData []byte,
	thumbnailData []byte,
	fileName string,
	mimeType string,
	expiresAt *time.Time,
) (DeliveryReport, error) {
	if mimeType == "" {
		mimeType = "image/jpeg"
	}
	return c.CaptureLocalMedia(ctx, model.KindImage, imageData, thumbnailData, fileName, mimeType, []string{"image"}, expiresAt)
}

// CaptureLocalVideo stores and syncs a local video clipboard item.
func (c *SyncCoordinator) CaptureLocalVideo(
	ctx context.Context,
	videoData []byte,
	thumbnailData []byte,
	fileName string,
	mimeType string,
	expiresAt *time.Time,
) (DeliveryReport, error) {
	if mimeType == "" {
		mimeType = "video/mp4"
	}
	return c.CaptureLocalMedia(ctx, model.KindVideo, videoData, thumbnailData, fileName, mimeType, []string{"video"}, expiresAt)
}

// CaptureLocalMedia saves raw media to MediaFileStore, stores metadata in ClipStore,
// sends inline over LAN, and sends inline (<= 384 KiB) or offloaded encrypted blob (> 384 KiB) over Relay.
func (c *SyncCoordinator) CaptureLocalMedia(
	ctx context.Context,
	kind model.ClipContentKind,
	data []byte,
	thumbnailData []byte,
	fileName string,
	mimeType string,
	tags []string,
	expiresAt *time.Time,
) (DeliveryReport, error) {
	itemID := model.NewUUID()
	hash := model.ComputeHash(kind, nil, data)
	byteSize := len(data)
	now := model.NowTimestamp()
	var expTS *model.Timestamp
	if expiresAt != nil {
		ts := model.NewTimestamp(*expiresAt)
		expTS = &ts
	}
	var mimePtr *string
	if mimeType != "" {
		m := mimeType
		mimePtr = &m
	}
	var namePtr *string
	if fileName != "" {
		n := fileName
		namePtr = &n
	}
	item := model.ClipItem{
		ID:               itemID,
		Kind:             kind,
		ThumbnailData:    append([]byte(nil), thumbnailData...),
		MediaFileName:    namePtr,
		MediaMimeType:    mimePtr,
		MediaByteSize:    &byteSize,
		ContentHash:      hash,
		OriginDeviceID:   c.deviceID,
		OriginDeviceName: c.deviceName,
		Tags:             append([]string(nil), tags...),
		CreatedAt:        now,
		UpdatedAt:        now,
		ExpiresAt:        expTS,
	}

	if !item.CanUseContent(time.Now().UTC()) {
		return DeliveryReport{Item: item}, nil
	}

	// Check echo suppression BEFORE writing local media file, inserting into store, or broadcasting.
	rawHash := ""
	if len(data) > 0 {
		rawHash = sha256Hex(data)
	}
	if c.isEchoSuppressed(item.ContentHash, nil, rawHash) {
		return DeliveryReport{Item: item, Suppressed: true}, nil
	}
	if latest := c.latestActiveItem(); latest != nil && strings.EqualFold(latest.ContentHash, item.ContentHash) {
		return DeliveryReport{Item: *latest}, nil
	}

	var savedLocalName string
	if c.mediaStore != nil {
		ext := store.FileExtension(kind, mimeType, fileName)
		saved, err := c.mediaStore.Save(data, itemID, ext)
		if err != nil {
			return DeliveryReport{}, err
		}
		savedLocalName = saved
		item.LocalMediaFileName = &saved
		if item.MediaFileName == nil {
			n := saved
			item.MediaFileName = &n
		}
	}

	c.mu.Lock()
	hlc := c.hlcClock.Tick(item.UpdatedAt.Time)
	c.mu.Unlock()
	item.HLCTimestamp = &hlc

	outcome, err := c.store.Upsert(item)
	if err != nil {
		if savedLocalName != "" && c.mediaStore != nil {
			c.mediaStore.Delete(savedLocalName)
		}
		return DeliveryReport{}, err
	}
	if outcome.Status == store.UpsertIgnoredDuplicate {
		if savedLocalName != "" && c.mediaStore != nil {
			c.mediaStore.Delete(savedLocalName)
		}
		return DeliveryReport{Item: outcome.Item}, nil
	}
	if outcome.Status == store.UpsertUpdated && !strings.EqualFold(outcome.Item.ID, item.ID) {
		if savedLocalName != "" && c.mediaStore != nil &&
			(outcome.Item.LocalMediaFileName == nil || *outcome.Item.LocalMediaFileName != savedLocalName) {
			c.mediaStore.Delete(savedLocalName)
		}
		return DeliveryReport{Item: outcome.Item}, nil
	}
	storedItem := outcome.Item

	c.mu.Lock()
	lanT := c.lanTransport
	relayT := c.relayTransport
	blobC := c.blobClient
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	var (
		wg          sync.WaitGroup
		lanOK       bool
		relayOK     bool
		relayErrMsg string
	)

	if lanEnabled && lanT != nil && lanT.IsAvailable() {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if !storedItem.CanUseContent(time.Now().UTC()) {
				return
			}
			lanItem := storedItem.Clone()
			lanItem.PayloadData = data
			lanItem.LocalMediaFileName = nil
			env, err := c.crypto.Seal(lanItem, c.deviceID)
			if err != nil {
				return
			}
			if err := lanT.Send(ctx, env); err == nil {
				lanOK = true
			}
		}()
	}

	if relayEnabled && ((relayT != nil && relayT.IsAvailable()) || blobC != nil) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if !storedItem.CanUseContent(time.Now().UTC()) {
				return
			}
			relayItem := storedItem.Clone()
			relayItem.LocalMediaFileName = nil
			creds, err := c.crypto.SessionCredentials()
			if err != nil {
				relayErrMsg = err.Error()
				return
			}

			if len(data) <= InlineRelayThresholdBytes {
				relayItem.PayloadData = data
			} else if blobC != nil {
				blobID := strings.ToLower(itemID)
				aad := crypto.BlobAAD(creds.RoomID, blobID)
				encryptedBlob, err := c.crypto.SealBlob(data, aad)
				if err != nil {
					relayErrMsg = err.Error()
					return
				}
				if err := blobC.UploadBlob(ctx, creds.RoomID, blobID, encryptedBlob, creds.RoomAuthToken); err != nil {
					relayErrMsg = formatRelayError(err)
					return
				}
				relayItem.PayloadData = nil
				relayItem.RemoteBlobID = &blobID
			} else {
				relayErrMsg = "Relay blob client not configured for large media"
				return
			}

			env, err := c.crypto.Seal(relayItem, c.deviceID)
			if err != nil {
				relayErrMsg = err.Error()
				return
			}
			if relayT != nil && relayT.IsAvailable() {
				if err := relayT.Send(ctx, env); err == nil {
					relayOK = true
					return
				}
			}
			if blobC != nil {
				if err := blobC.PublishEnvelope(ctx, env, creds.RoomAuthToken); err == nil {
					relayOK = true
					return
				} else {
					relayErrMsg = formatRelayError(err)
					return
				}
			}
			relayErrMsg = "Relay not connected"
		}()
	}

	wg.Wait()

	var channels []model.SyncChannelKind
	if lanOK {
		channels = append(channels, model.ChannelLAN)
	}
	if relayOK {
		channels = append(channels, model.ChannelRelay)
	}
	if !relayOK && relayErrMsg != "" && storedItem.CanUseContent(time.Now().UTC()) {
		c.emitDiagnostic(DiagnosticEvent{
			Kind:   DiagMediaTransferFailed,
			ItemID: itemID,
			Reason: relayErrMsg,
		})
	}

	c.PruneOrphanMediaFiles()

	var primary *model.SyncChannelKind
	if lanOK {
		ch := model.ChannelLAN
		primary = &ch
	} else if relayOK {
		ch := model.ChannelRelay
		primary = &ch
	}
	return DeliveryReport{
		Item:                 storedItem,
		RealtimeChannelUsed:  primary,
		RealtimeChannelsUsed: channels,
	}, nil
}

// CaptureLocalItem persists a ClipItem and fans it out across active LAN & Relay transports.
func (c *SyncCoordinator) CaptureLocalItem(ctx context.Context, item model.ClipItem) (DeliveryReport, error) {
	if !item.CanUseContent(time.Now().UTC()) {
		return DeliveryReport{Item: item}, nil
	}
	var textCandidates []string
	if item.Text != nil {
		textCandidates = []string{*item.Text}
	}
	var rawHash string
	if len(item.PayloadData) > 0 {
		rawHash = sha256Hex(item.PayloadData)
	}
	if c.isEchoSuppressed(item.ContentHash, textCandidates, rawHash) {
		return DeliveryReport{Item: item, Suppressed: true}, nil
	}
	if latest := c.latestActiveItem(); latest != nil &&
		!strings.EqualFold(latest.ID, item.ID) &&
		strings.EqualFold(latest.ContentHash, item.ContentHash) {
		return DeliveryReport{Item: *latest}, nil
	}
	nowTS := time.Now().UTC()
	tickAt := nowTS
	if item.UpdatedAt.Time.After(tickAt) {
		tickAt = item.UpdatedAt.Time
	}
	c.mu.Lock()
	if item.HLCTimestamp != nil && *item.HLCTimestamp != "" {
		c.hlcClock.Receive(*item.HLCTimestamp, tickAt)
	}
	hlc := c.hlcClock.Tick(tickAt)
	c.mu.Unlock()
	item.HLCTimestamp = &hlc

	outcome, err := c.store.Upsert(item)
	if err != nil {
		return DeliveryReport{}, err
	}
	if outcome.Status == store.UpsertIgnoredDuplicate ||
		(outcome.Status == store.UpsertUpdated && !strings.EqualFold(outcome.Item.ID, item.ID)) {
		return DeliveryReport{Item: outcome.Item}, nil
	}

	wireItem := outcome.Item.Clone()
	wireItem.LocalMediaFileName = nil
	env, err := c.crypto.Seal(wireItem, c.deviceID)
	if err != nil {
		return DeliveryReport{}, err
	}

	c.mu.Lock()
	lanT := c.lanTransport
	relayT := c.relayTransport
	blobC := c.blobClient
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	var (
		wg      sync.WaitGroup
		lanOK   bool
		relayOK bool
	)

	if lanEnabled && lanT != nil && lanT.IsAvailable() {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := lanT.Send(ctx, env); err == nil {
				lanOK = true
			}
		}()
	}

	if relayEnabled {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if relayT != nil && relayT.IsAvailable() {
				if err := relayT.Send(ctx, env); err == nil {
					relayOK = true
					return
				}
			}
			if blobC != nil {
				token, _ := c.crypto.DeriveRoomAuthToken()
				if err := blobC.PublishEnvelope(ctx, env, token); err == nil {
					relayOK = true
				}
			}
		}()
	}

	wg.Wait()

	var channels []model.SyncChannelKind
	if lanOK {
		channels = append(channels, model.ChannelLAN)
	}
	if relayOK {
		channels = append(channels, model.ChannelRelay)
	}
	var primary *model.SyncChannelKind
	if lanOK {
		ch := model.ChannelLAN
		primary = &ch
	} else if relayOK {
		ch := model.ChannelRelay
		primary = &ch
	}
	return DeliveryReport{
		Item:                 outcome.Item,
		RealtimeChannelUsed:  primary,
		RealtimeChannelsUsed: channels,
	}, nil
}

// HandleIncoming validates, decrypts, deduplicates, persists, and notifies a remote SyncEnvelope.
func (c *SyncCoordinator) HandleIncoming(
	ctx context.Context,
	envelope model.SyncEnvelope,
	channel model.SyncChannelKind,
	downloadRemoteMedia bool,
) *model.ClipItem {
	source := ReceiveSourceRealtime
	if envelope.IsBackfill {
		source = ReceiveSourceBackfill
	}
	saved, inserted := c.processIncomingOne(ctx, envelope, channel, downloadRemoteMedia)
	if saved == nil {
		return nil
	}
	if inserted {
		c.emitRemoteItem(*saved, channel, source)
	}
	return saved
}

// HandleIncomingBatch processes a slice of remote SyncEnvelopes in batch and notifies
// the remote-item callback AT MOST ONCE for the single newest newly inserted item.
func (c *SyncCoordinator) HandleIncomingBatch(
	ctx context.Context,
	envelopes []model.SyncEnvelope,
	channel model.SyncChannelKind,
	downloadRemoteMedia bool,
	source ReceiveSource,
) []model.ClipItem {
	if source == "" {
		source = ReceiveSourceBackfill
	}
	var accepted []model.ClipItem
	var newestInserted *model.ClipItem

	for _, env := range envelopes {
		saved, inserted := c.processIncomingOne(ctx, env, channel, downloadRemoteMedia)
		if saved == nil {
			continue
		}
		accepted = append(accepted, *saved)
		if inserted {
			if newestInserted == nil || saved.CreatedAt.Time.After(newestInserted.CreatedAt.Time) {
				cp := saved.Clone()
				newestInserted = &cp
			}
		}
	}

	if newestInserted != nil {
		c.emitRemoteItem(*newestInserted, channel, source)
	}
	return accepted
}

func (c *SyncCoordinator) processIncomingOne(
	ctx context.Context,
	envelope model.SyncEnvelope,
	channel model.SyncChannelKind,
	downloadRemoteMedia bool,
) (*model.ClipItem, bool) {
	// Drop self-originated echoes.
	if envelope.SenderDeviceID == c.deviceID {
		return nil, false
	}

	// Silently drop envelopes for other rooms.
	expectedRoomID, err := c.crypto.DeriveRoomID()
	if err != nil || !strings.EqualFold(envelope.RoomID, expectedRoomID) {
		return nil, false
	}

	item, err := c.crypto.Open(envelope)
	if err != nil {
		c.emitDiagnostic(DiagnosticEvent{
			Kind:           DiagDecryptionFailed,
			SenderDeviceID: envelope.SenderDeviceID,
			Channel:        channel,
		})
		return nil, false
	}

	if channel == model.ChannelRelay && !envelope.SentAt.Time.IsZero() {
		c.recordRelaySeenAt(envelope.SentAt.Time)
	}

	now := time.Now().UTC()

	// Clock-skew guard: clamp future peer createdAt to <= now + 5s so a fast peer clock
	// cannot pin pulled/replayed items above newer local captures. Never clamp updatedAt,
	// so LWW ordering across out-of-order updates remains monotonic.
	maxAllowed := now.Add(maxFutureClockSkew)
	if item.CreatedAt.Time.After(maxAllowed) {
		item.CreatedAt = model.NewTimestamp(maxAllowed)
	}

	if item.HLCTimestamp != nil && *item.HLCTimestamp != "" {
		c.mu.Lock()
		c.hlcClock.Receive(*item.HLCTimestamp, now)
		c.mu.Unlock()
	}

	// Process tombstones BEFORE originDeviceID self-check because a remote peer can delete
	// an item originally created by this device.
	if item.IsDeleted() {
		item.LocalMediaFileName = nil
		item.PayloadData = nil
		item.ThumbnailData = nil
		item.IsPinned = false
		var previousMedia string
		if prev, err := c.store.Item(item.ID, false); err == nil && prev != nil && prev.LocalMediaFileName != nil {
			previousMedia = *prev.LocalMediaFileName
		}
		outcome, err := c.store.Upsert(item)
		if err != nil {
			return nil, false
		}
		if outcome.Status == store.UpsertInserted || outcome.Status == store.UpsertUpdated {
			if previousMedia != "" && c.mediaStore != nil {
				c.mediaStore.Delete(previousMedia)
			}
			saved := outcome.Item
			return &saved, true
		}
		return nil, false
	}

	if item.OriginDeviceID == c.deviceID {
		// Allow newer remote metadata updates (e.g. TogglePinAndSync from another device)
		// targeting an existing local active item, while still blocking stale/unknown echoes.
		if !item.CanUseContent(now) {
			return nil, false
		}
		existing, err := c.store.Item(item.ID, false)
		if err != nil || existing == nil {
			return nil, false
		}
	} else if !item.CanUseContent(now) {
		return nil, false
	}

	// Strip remote localMediaFileName to prevent path injection.
	item.LocalMediaFileName = nil

	var rawPayloadHash string
	var freshlySavedFile string
	if item.HasBinaryMedia() && len(item.PayloadData) > 0 {
		if !item.MatchesMediaHash(item.PayloadData) {
			return nil, false
		}
		rawPayloadHash = sha256Hex(item.PayloadData)
		if c.mediaStore != nil {
			saved, err := c.saveDetachedMedia(item.PayloadData, item)
			if err == nil {
				freshlySavedFile = saved
				size := len(item.PayloadData)
				item.LocalMediaFileName = &saved
				item.MediaByteSize = &size
				item.PayloadData = nil
			}
		}
	}

	outcome, err := c.store.Upsert(item)
	if err != nil {
		if freshlySavedFile != "" && c.mediaStore != nil {
			c.mediaStore.Delete(freshlySavedFile)
		}
		return nil, false
	}

	var normText string
	if item.Text != nil {
		normText = *item.Text
	}

	switch outcome.Status {
	case store.UpsertIgnoredDuplicate:
		existing := outcome.Item
		sameContent := existing.Kind == item.Kind && strings.EqualFold(existing.ContentHash, item.ContentHash)
		if sameContent && !existing.IsDeleted() {
			c.SuppressLocalEchoHash(existing.ContentHash, normText, rawPayloadHash)
		}
		if freshlySavedFile != "" {
			if !existing.IsDeleted() && sameContent && existing.LocalMediaFileName == nil && item.MediaByteSize != nil {
				updated, err := c.store.AttachLocalMedia(existing, freshlySavedFile, *item.MediaByteSize)
				if err == nil && updated != nil {
					c.emitDiagnostic(DiagnosticEvent{
						Kind:          DiagMediaReady,
						ItemID:        updated.ID,
						LocalFileName: freshlySavedFile,
					})
					return updated, false
				}
			}
			if c.mediaStore != nil {
				c.mediaStore.Delete(freshlySavedFile)
			}
		}
		if !existing.IsDeleted() && sameContent && existing.CanUseContent(time.Now().UTC()) {
			return &existing, false
		}
		return nil, false

	case store.UpsertInserted:
		saved := outcome.Item
		c.SuppressLocalEchoHash(saved.ContentHash, normText, rawPayloadHash)
		if downloadRemoteMedia && saved.HasBinaryMedia() && saved.LocalMediaFileName == nil && saved.RemoteBlobID != nil {
			blobID := *saved.RemoteBlobID
			go func() {
				_, _ = c.ensureCoalescedBlobDownload(ctx, saved, blobID)
			}()
		}
		return &saved, true

	case store.UpsertUpdated:
		saved := outcome.Item
		c.SuppressLocalEchoHash(saved.ContentHash, normText, rawPayloadHash)
		if downloadRemoteMedia && saved.HasBinaryMedia() && saved.LocalMediaFileName == nil && saved.RemoteBlobID != nil {
			blobID := *saved.RemoteBlobID
			go func() {
				_, _ = c.ensureCoalescedBlobDownload(ctx, saved, blobID)
			}()
		}
		return &saved, true
	}
	return nil, false
}

func (c *SyncCoordinator) recordRelaySeenAt(ts time.Time) {
	utc := ts.UTC()
	c.mu.Lock()
	if utc.After(c.lastRelaySeenAt) {
		c.lastRelaySeenAt = utc
	}
	relayT := c.relayTransport
	c.mu.Unlock()
	if rt, ok := relayT.(*relay.Transport); ok && rt != nil {
		rt.SetLastSeenSince(utc)
	}
}

// PullRecent fetches recent cached envelopes via Relay HTTP GET /recent (default limit=8)
// and processes them as ReceiveSourceBackfill via HandleIncomingBatch.
func (c *SyncCoordinator) PullRecent(ctx context.Context) ([]model.ClipItem, error) {
	return c.PullRecentWithOptions(ctx, relay.FetchRecentOptions{
		Limit: relay.DefaultPullRecentLimit,
	})
}

// PullRecentWithOptions fetches recent cached envelopes with optional `since` (ms) and `limit`
// and routes them as ReceiveSourceBackfill via HandleIncomingBatch.
func (c *SyncCoordinator) PullRecentWithOptions(ctx context.Context, opts relay.FetchRecentOptions) ([]model.ClipItem, error) {
	if opts.Limit <= 0 {
		opts.Limit = relay.DefaultPullRecentLimit
	}

	c.mu.Lock()
	blobC := c.blobClient
	relayURL := c.prefs.RelayBaseURLString
	c.mu.Unlock()

	creds, err := c.crypto.SessionCredentials()
	if err != nil {
		return nil, err
	}
	if blobC == nil {
		if relayURL == "" {
			relayURL = model.DefaultRelayURLFromEnv()
		}
		client, err := relay.NewClient(relayURL, creds.RoomAuthToken, c.httpClient)
		if err != nil {
			return nil, err
		}
		blobC = client
	}

	var envelopes []model.SyncEnvelope
	if optClient, ok := blobC.(RecentOptionsBlobClient); ok {
		envelopes, err = optClient.FetchRecentWithOptions(ctx, creds.RoomID, c.deviceID, creds.RoomAuthToken, opts)
	} else {
		envelopes, err = blobC.FetchRecent(ctx, creds.RoomID, c.deviceID, creds.RoomAuthToken)
	}
	if err != nil {
		return nil, err
	}
	return c.HandleIncomingBatch(ctx, envelopes, model.ChannelRelay, true, ReceiveSourceBackfill), nil
}

// EnsureLocalMediaPath resolves or downloads-and-decrypts the local file path for a media ClipItem.
func (c *SyncCoordinator) EnsureLocalMediaPath(ctx context.Context, item model.ClipItem) (string, error) {
	if !item.CanUseContent(time.Now().UTC()) || !item.HasBinaryMedia() || c.mediaStore == nil {
		return "", errors.New("clipnest/coordinator: media unavailable")
	}
	if item.LocalMediaFileName != nil && c.mediaStore.Exists(*item.LocalMediaFileName) {
		return c.mediaStore.ValidatedPath(*item.LocalMediaFileName)
	}
	if len(item.PayloadData) > 0 && item.MatchesMediaHash(item.PayloadData) {
		saved, err := c.saveDetachedMedia(item.PayloadData, item)
		if err == nil {
			return c.mediaStore.ValidatedPath(saved)
		}
	}
	if item.RemoteBlobID != nil {
		return c.ensureCoalescedBlobDownload(ctx, item, *item.RemoteBlobID)
	}
	return "", errors.New("clipnest/coordinator: no local or remote media available")
}

// RecentItems lists stored clipboard items matching optional limit, search query, and pinned filter.
func (c *SyncCoordinator) RecentItems(limit int, query string, pinnedOnly bool) ([]model.ClipItem, error) {
	return c.store.List(limit, query, pinnedOnly)
}

// RecentItemsFiltered lists stored clipboard items with an optional originDeviceID filter.
func (c *SyncCoordinator) RecentItemsFiltered(limit int, query string, pinnedOnly bool, originDeviceID string) ([]model.ClipItem, error) {
	return c.store.ListFiltered(limit, query, pinnedOnly, originDeviceID)
}

// KnownDevices returns distinct active origin devices present in ClipStore, sorted by LastSeenAt DESC.
func (c *SyncCoordinator) KnownDevices() ([]store.DeviceSummary, error) {
	return c.store.ListDevices()
}

// TogglePin toggles the pinned status of an item in ClipStore.
func (c *SyncCoordinator) TogglePin(id string) (*model.ClipItem, error) {
	return c.store.TogglePin(id)
}

// TogglePinAndSync toggles the pinned status of an active item with a fresh HLC timestamp
// and broadcasts the metadata update as a silent backfill envelope across enabled channels.
func (c *SyncCoordinator) TogglePinAndSync(ctx context.Context, id string) (*model.ClipItem, error) {
	now := time.Now().UTC()
	existing, err := c.store.Item(id, false)
	if err != nil || existing == nil || !existing.CanUseContent(now) {
		return nil, err
	}

	c.mu.Lock()
	if existing.HLCTimestamp != nil && *existing.HLCTimestamp != "" {
		c.hlcClock.Receive(*existing.HLCTimestamp, now)
	}
	freshHLC := c.hlcClock.Tick(now)
	c.mu.Unlock()

	updated := existing.Clone()
	updated.IsPinned = !updated.IsPinned
	nextUpdated := now
	if minUpdated := existing.UpdatedAt.Time.Add(time.Millisecond); minUpdated.After(nextUpdated) {
		nextUpdated = minUpdated
	}
	updated.UpdatedAt = model.Timestamp{Time: nextUpdated}
	updated.HLCTimestamp = &freshHLC

	outcome, err := c.store.Upsert(updated)
	if err != nil {
		return nil, err
	}
	persisted := outcome.Item

	wireItem := persisted.Clone()
	wireItem.LocalMediaFileName = nil
	wireItem.PayloadData = nil
	env, err := c.crypto.Seal(wireItem, c.deviceID)
	if err != nil {
		return &persisted, err
	}
	env.IsBackfill = true
	c.broadcastEnvelope(ctx, env)
	return &persisted, nil
}

func (c *SyncCoordinator) latestActiveItem() *model.ClipItem {
	items, err := c.store.List(0, "", false)
	if err != nil || len(items) == 0 {
		return nil
	}
	best := items[0]
	for i := 1; i < len(items); i++ {
		if items[i].CreatedAt.Time.After(best.CreatedAt.Time) {
			best = items[i]
		}
	}
	return &best
}

func (c *SyncCoordinator) broadcastEnvelope(ctx context.Context, env model.SyncEnvelope) {
	c.mu.Lock()
	lanT := c.lanTransport
	relayT := c.relayTransport
	blobC := c.blobClient
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	var wg sync.WaitGroup
	if lanEnabled && lanT != nil && lanT.IsAvailable() {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = lanT.Send(ctx, env)
		}()
	}
	if relayEnabled {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if relayT != nil && relayT.IsAvailable() {
				if err := relayT.Send(ctx, env); err == nil {
					return
				}
			}
			if blobC != nil {
				token, _ := c.crypto.DeriveRoomAuthToken()
				_ = blobC.PublishEnvelope(ctx, env, token)
			}
		}()
	}
	wg.Wait()
}

// Delete removes an item from ClipStore and prunes orphaned media files.
func (c *SyncCoordinator) Delete(id string) error {
	if err := c.store.Delete(id); err != nil {
		return err
	}
	c.PruneOrphanMediaFiles()
	return nil
}

// DeleteAndSync marks an item as a tombstone with a fresh HLC timestamp, cleans up local media,
// and broadcasts the tombstone envelope across all enabled transports.
func (c *SyncCoordinator) DeleteAndSync(ctx context.Context, id string) error {
	now := time.Now().UTC()
	existing, _ := c.store.Item(id, true)

	c.mu.Lock()
	if existing != nil && existing.HLCTimestamp != nil && *existing.HLCTimestamp != "" {
		c.hlcClock.Receive(*existing.HLCTimestamp, now)
	}
	freshHLC := c.hlcClock.Tick(now)
	lanT := c.lanTransport
	relayT := c.relayTransport
	blobC := c.blobClient
	lanEnabled := c.prefs.IsLANEnabled
	relayEnabled := c.prefs.IsRelayEnabled
	c.mu.Unlock()

	var tombstone model.ClipItem
	if existing != nil {
		tombstone = existing.Clone()
	} else {
		tombstone = model.ClipItem{
			ID:               id,
			Kind:             model.KindText,
			OriginDeviceID:   c.deviceID,
			OriginDeviceName: c.deviceName,
			Tags:             []string{},
			CreatedAt:        model.Timestamp{Time: now},
			UpdatedAt:        model.Timestamp{Time: now},
		}
	}
	delTS := model.Timestamp{Time: now}
	nextUpdated := now
	if existing != nil {
		minUpdated := existing.UpdatedAt.Time.Add(time.Millisecond)
		if minUpdated.After(nextUpdated) {
			nextUpdated = minUpdated
		}
	}
	tombstone.Text = nil
	tombstone.PayloadData = nil
	tombstone.ThumbnailData = nil
	tombstone.LocalMediaFileName = nil
	tombstone.RemoteBlobID = nil
	tombstone.IsPinned = false
	tombstone.Tags = []string{}
	tombstone.ExpiresAt = nil
	tombstone.DeletedAt = &delTS
	tombstone.UpdatedAt = model.Timestamp{Time: nextUpdated}
	tombstone.HLCTimestamp = &freshHLC

	if existing != nil && existing.LocalMediaFileName != nil && c.mediaStore != nil {
		c.mediaStore.Delete(*existing.LocalMediaFileName)
	}
	if _, err := c.store.Upsert(tombstone); err != nil {
		return err
	}

	env, err := c.crypto.Seal(tombstone, c.deviceID)
	if err != nil {
		return err
	}

	var wg sync.WaitGroup
	if lanEnabled && lanT != nil && lanT.IsAvailable() {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_ = lanT.Send(ctx, env)
		}()
	}
	if relayEnabled {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if relayT != nil && relayT.IsAvailable() {
				if err := relayT.Send(ctx, env); err == nil {
					return
				}
			}
			if blobC != nil {
				token, _ := c.crypto.DeriveRoomAuthToken()
				_ = blobC.PublishEnvelope(ctx, env, token)
			}
		}()
	}
	wg.Wait()
	return nil
}

// PruneOrphanMediaFiles deletes unreferenced files from MediaFileStore.
func (c *SyncCoordinator) PruneOrphanMediaFiles() {
	if c.mediaStore == nil {
		return
	}
	items, err := c.store.List(0, "", false)
	if err != nil {
		return
	}
	keep := make(map[string]struct{}, len(items))
	for _, it := range items {
		if it.LocalMediaFileName != nil {
			keep[*it.LocalMediaFileName] = struct{}{}
		}
	}
	c.mediaStore.PruneOrphans(keep)
}

func (c *SyncCoordinator) ensureCoalescedBlobDownload(ctx context.Context, item model.ClipItem, blobID string) (string, error) {
	c.mu.Lock()
	if existing, ok := c.inFlightDownloads[item.ID]; ok && existing.contentHash == item.ContentHash && existing.blobID == blobID {
		c.mu.Unlock()
		select {
		case <-existing.done:
			return existing.path, existing.err
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	entry := &inFlightDownload{
		contentHash: item.ContentHash,
		blobID:      blobID,
		done:        make(chan struct{}),
	}
	c.inFlightDownloads[item.ID] = entry
	c.mu.Unlock()

	path, err := c.downloadAndAttachBlob(ctx, item, blobID)
	entry.path = path
	entry.err = err
	close(entry.done)

	c.mu.Lock()
	if c.inFlightDownloads[item.ID] == entry {
		delete(c.inFlightDownloads, item.ID)
	}
	c.mu.Unlock()
	return path, err
}

func (c *SyncCoordinator) downloadAndAttachBlob(ctx context.Context, item model.ClipItem, blobID string) (string, error) {
	c.mu.Lock()
	blobC := c.blobClient
	c.mu.Unlock()
	if blobC == nil || c.mediaStore == nil {
		return "", errors.New("clipnest/coordinator: blob client or media store unavailable")
	}

	creds, err := c.crypto.SessionCredentials()
	if err != nil {
		return "", err
	}
	encrypted, err := blobC.DownloadBlob(ctx, creds.RoomID, blobID, creds.RoomAuthToken)
	if err != nil {
		c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaTransferFailed, ItemID: item.ID, Reason: formatRelayError(err)})
		return "", err
	}
	aad := crypto.BlobAAD(creds.RoomID, blobID)
	plaintext, err := c.crypto.OpenBlob(encrypted, aad)
	if err != nil {
		c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaTransferFailed, ItemID: item.ID, Reason: err.Error()})
		return "", err
	}
	if !item.MatchesMediaHash(plaintext) {
		c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaTransferFailed, ItemID: item.ID, Reason: "media contentHash verification failed"})
		return "", errors.New("clipnest/coordinator: media contentHash verification failed")
	}
	savedName, err := c.saveDetachedMedia(plaintext, item)
	if err != nil {
		return "", err
	}
	updated, err := c.store.AttachLocalMedia(item, savedName, len(plaintext))
	if err != nil || updated == nil {
		c.mediaStore.Delete(savedName)
		if err != nil {
			return "", err
		}
		return "", errors.New("clipnest/coordinator: item removed before blob attach")
	}
	c.SuppressLocalEchoHash(item.ContentHash, "", sha256Hex(plaintext))
	c.emitDiagnostic(DiagnosticEvent{Kind: DiagMediaReady, ItemID: item.ID, LocalFileName: savedName})
	return c.mediaStore.ValidatedPath(savedName)
}

func (c *SyncCoordinator) saveDetachedMedia(data []byte, item model.ClipItem) (string, error) {
	mime := ""
	if item.MediaMimeType != nil {
		mime = *item.MediaMimeType
	}
	fileName := ""
	if item.MediaFileName != nil {
		fileName = *item.MediaFileName
	}
	ext := store.FileExtension(item.Kind, mime, fileName)
	return c.mediaStore.Save(data, model.NewUUID(), ext)
}

func (c *SyncCoordinator) persistPrefs(prefs model.SyncPreferences) error {
	if c.prefsStore == nil {
		return nil
	}
	return c.prefsStore.Save(prefs)
}

func (c *SyncCoordinator) emitRemoteItem(item model.ClipItem, ch model.SyncChannelKind, source ReceiveSource) {
	c.cbMu.RLock()
	fn := c.onRemoteItemReceived
	fnWithSource := c.onRemoteItemReceivedWithSource
	c.cbMu.RUnlock()
	if fnWithSource != nil {
		fnWithSource(item, ch, source)
	}
	if fn != nil {
		fn(item, ch)
	}
}

func (c *SyncCoordinator) emitDiagnostic(ev DiagnosticEvent) {
	c.cbMu.RLock()
	fn := c.onDiagnosticEvent
	c.cbMu.RUnlock()
	if fn != nil {
		fn(ev)
	}
}

func (c *SyncCoordinator) notifyStatus() {
	c.cbMu.RLock()
	fn := c.onStatusChanged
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
