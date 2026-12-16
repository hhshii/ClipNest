package config

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
)

const (
	// DefaultRelayURL is empty in distributed builds; local developers may inject
	// CLIPNEST_DEFAULT_RELAY_URL via environment variables.
	DefaultRelayURL = ""

	prefsFileName = "desktop-config.json"
	keyFileName   = "master.key"
)

// DefaultRelayURLFromEnv returns the optional local Relay URL from CLIPNEST_DEFAULT_RELAY_URL.
func DefaultRelayURLFromEnv() string {
	return strings.TrimSpace(os.Getenv("CLIPNEST_DEFAULT_RELAY_URL"))
}

// Preferences holds persisted ClipNestDesktop user settings.
type Preferences struct {
	LANEnabled       bool   `json:"lanEnabled"`
	RelayEnabled     bool   `json:"relayEnabled"`
	RelayURL         string `json:"relayURL"`
	StartOnLogin     bool   `json:"startOnLogin"`
	MonitoringPaused bool   `json:"monitoringPaused"`
	DeviceID         string `json:"deviceID"`
	DeviceName       string `json:"deviceName"`
}

// DefaultPreferences returns sensible defaults matching ClipNestMac.
func DefaultPreferences() Preferences {
	host, _ := os.Hostname()
	host = strings.TrimSpace(host)
	if host == "" {
		if runtime.GOOS == "windows" {
			host = "Windows PC"
		} else {
			host = "ClipNest Desktop"
		}
	}
	defaultRelay := DefaultRelayURLFromEnv()
	return Preferences{
		LANEnabled:       true,
		RelayEnabled:     defaultRelay != "",
		RelayURL:         defaultRelay,
		StartOnLogin:     false,
		MonitoringPaused: false,
		DeviceID:         newUUIDv4(),
		DeviceName:       host,
	}
}

// Store manages atomic persistence of preferences and the E2EE master key.
type Store struct {
	mu      sync.Mutex
	dataDir string
}

// NewStore creates a config store rooted at dataDir.
func NewStore(dataDir string) (*Store, error) {
	if strings.TrimSpace(dataDir) == "" {
		return nil, errors.New("config: data directory is required")
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("config: create data dir: %w", err)
	}
	return &Store{dataDir: dataDir}, nil
}

// DataDir returns the root directory used by this store.
func (s *Store) DataDir() string {
	return s.dataDir
}

// LoadPreferences reads preferences from disk, creating defaults on first run.
func (s *Store) LoadPreferences() (Preferences, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	path := filepath.Join(s.dataDir, prefsFileName)
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		prefs := DefaultPreferences()
		if saveErr := s.writePreferencesLocked(prefs); saveErr != nil {
			return prefs, saveErr
		}
		return prefs, nil
	}
	if err != nil {
		return Preferences{}, fmt.Errorf("config: read preferences: %w", err)
	}

	prefs := DefaultPreferences()
	if err := json.Unmarshal(raw, &prefs); err != nil {
		return Preferences{}, fmt.Errorf("config: decode preferences: %w", err)
	}
	dirty := false
	if strings.TrimSpace(prefs.DeviceID) == "" {
		prefs.DeviceID = newUUIDv4()
		dirty = true
	}
	if strings.TrimSpace(prefs.DeviceName) == "" {
		prefs.DeviceName = DefaultPreferences().DeviceName
		dirty = true
	}
	if strings.TrimSpace(prefs.RelayURL) == "" {
		if envRelay := DefaultRelayURLFromEnv(); envRelay != "" {
			prefs.RelayURL = envRelay
			dirty = true
		}
	}
	if dirty {
		_ = s.writePreferencesLocked(prefs)
	}
	return prefs, nil
}

// SavePreferences atomically writes preferences to disk.
func (s *Store) SavePreferences(prefs Preferences) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	prefs.RelayURL = strings.TrimSpace(prefs.RelayURL)
	if prefs.DeviceID == "" {
		prefs.DeviceID = newUUIDv4()
	}
	return s.writePreferencesLocked(prefs)
}

func (s *Store) writePreferencesLocked(prefs Preferences) error {
	data, err := json.MarshalIndent(prefs, "", "  ")
	if err != nil {
		return fmt.Errorf("config: encode preferences: %w", err)
	}
	return atomicWriteFile(filepath.Join(s.dataDir, prefsFileName), data, 0o600)
}

// LoadMasterKey loads the persisted 32-byte master key, returning (nil, os.ErrNotExist)
// when no key has been stored yet.
func (s *Store) LoadMasterKey() ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	raw, err := os.ReadFile(filepath.Join(s.dataDir, keyFileName))
	if err != nil {
		return nil, err
	}
	key, err := unprotectKeyBytes(raw)
	if err != nil {
		return nil, fmt.Errorf("config: unprotect master key: %w", err)
	}
	if len(key) != 32 {
		return nil, fmt.Errorf("config: invalid master key length %d", len(key))
	}
	return key, nil
}

// SaveMasterKey protects and atomically persists the 32-byte master key.
func (s *Store) SaveMasterKey(key []byte) error {
	if len(key) != 32 {
		return fmt.Errorf("config: master key must be 32 bytes, got %d", len(key))
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	protected, err := protectKeyBytes(key)
	if err != nil {
		return fmt.Errorf("config: protect master key: %w", err)
	}
	return atomicWriteFile(filepath.Join(s.dataDir, keyFileName), protected, 0o600)
}

// LoadOrCreateMasterKey implements ClipNestCoreGo crypto.KeyProvider,
// persisting the key using Windows DPAPI on Windows and 0600 files elsewhere.
func (s *Store) LoadOrCreateMasterKey() ([]byte, error) {
	key, err := s.LoadMasterKey()
	if err == nil {
		return key, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	fresh := make([]byte, 32)
	if _, err := rand.Read(fresh); err != nil {
		return nil, fmt.Errorf("config: generate master key: %w", err)
	}
	if err := s.SaveMasterKey(fresh); err != nil {
		return nil, err
	}
	return fresh, nil
}

// ReplaceMasterKey implements ClipNestCoreGo crypto.MutableKeyProvider.
func (s *Store) ReplaceMasterKey(raw []byte) error {
	return s.SaveMasterKey(raw)
}

func atomicWriteFile(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".clipnest-tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpName)
		}
	}()

	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	success = true
	return nil
}

func newUUIDv4() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	var out [36]byte
	hex.Encode(out[0:8], b[0:4])
	out[8] = '-'
	hex.Encode(out[9:13], b[4:6])
	out[13] = '-'
	hex.Encode(out[14:18], b[6:8])
	out[18] = '-'
	hex.Encode(out[19:23], b[8:10])
	out[23] = '-'
	hex.Encode(out[24:36], b[10:16])
	return strings.ToUpper(string(out[:]))
}
