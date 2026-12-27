package config

import (
	"bytes"
	"cmp"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	DefaultRelayURL = ""
	prefsFileName   = "desktop-config.json"
	keyFileName     = "master.key"
)

func DefaultRelayURLFromEnv() string { return model.DefaultRelayURLFromEnv() }

type (
	Preferences struct {
		LANEnabled       bool   `json:"lanEnabled"`
		RelayEnabled     bool   `json:"relayEnabled"`
		RelayURL         string `json:"relayURL"`
		StartOnLogin     bool   `json:"startOnLogin"`
		MonitoringPaused bool   `json:"monitoringPaused"`
		DeviceID         string `json:"deviceID"`
		DeviceName       string `json:"deviceName"`
	}
	Store struct {
		mu            sync.Mutex
		dataDir       string
		cachedKey     []byte
		cachedKeyStat os.FileInfo
	}
)

func DefaultPreferences() Preferences {
	host, _ := os.Hostname()
	fallback := "ClipNest Desktop"
	if runtime.GOOS == "windows" {
		fallback = "Windows PC"
	}
	defRelay := DefaultRelayURLFromEnv()
	return Preferences{LANEnabled: true, RelayEnabled: defRelay != "", RelayURL: defRelay, DeviceID: model.NewUUID(), DeviceName: cmp.Or(strings.TrimSpace(host), fallback)}
}

func NewStore(dataDir string) (*Store, error) {
	if strings.TrimSpace(dataDir) == "" {
		return nil, errors.New("config: data directory is required")
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, fmt.Errorf("config: create data dir: %w", err)
	}
	return &Store{dataDir: dataDir}, nil
}

func (s *Store) DataDir() string { return s.dataDir }

func (s *Store) LoadPreferences() (Preferences, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	raw, err := os.ReadFile(filepath.Join(s.dataDir, prefsFileName))
	if errors.Is(err, os.ErrNotExist) {
		prefs := DefaultPreferences()
		return prefs, s.writePreferencesLocked(prefs)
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
		prefs.DeviceID, dirty = model.NewUUID(), true
	}
	if strings.TrimSpace(prefs.DeviceName) == "" {
		prefs.DeviceName, dirty = DefaultPreferences().DeviceName, true
	}
	if envRelay := DefaultRelayURLFromEnv(); strings.TrimSpace(prefs.RelayURL) == "" && envRelay != "" {
		prefs.RelayURL, dirty = envRelay, true
	}
	if dirty {
		_ = s.writePreferencesLocked(prefs)
	}
	return prefs, nil
}

func (s *Store) SavePreferences(prefs Preferences) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	prefs.RelayURL = strings.TrimSpace(prefs.RelayURL)
	prefs.DeviceID = cmp.Or(prefs.DeviceID, model.NewUUID())
	return s.writePreferencesLocked(prefs)
}

func (s *Store) writePreferencesLocked(prefs Preferences) error {
	data, err := json.MarshalIndent(prefs, "", "  ")
	if err != nil {
		return fmt.Errorf("config: encode preferences: %w", err)
	}
	return model.WriteFileAtomic(filepath.Join(s.dataDir, prefsFileName), data, 0o600)
}

func (s *Store) LoadMasterKey() ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	keyPath := filepath.Join(s.dataDir, keyFileName)
	info, err := os.Stat(keyPath)
	if err != nil {
		return nil, err
	}
	if len(s.cachedKey) == 32 && model.SameFileStat(s.cachedKeyStat, info) {
		return bytes.Clone(s.cachedKey), nil
	}
	raw, err := os.ReadFile(keyPath)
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
	s.cachedKey, s.cachedKeyStat = bytes.Clone(key), info
	return key, nil
}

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
	keyPath := filepath.Join(s.dataDir, keyFileName)
	if err := model.WriteFileAtomic(keyPath, protected, 0o600); err != nil {
		return err
	}
	s.cachedKey = bytes.Clone(key)
	s.cachedKeyStat, _ = os.Stat(keyPath)
	return nil
}

func (s *Store) LoadOrCreateMasterKey() ([]byte, error) {
	if key, err := s.LoadMasterKey(); err == nil || !errors.Is(err, os.ErrNotExist) {
		return key, err
	}
	fresh := make([]byte, 32)
	if _, err := rand.Read(fresh); err != nil {
		return nil, fmt.Errorf("config: generate master key: %w", err)
	}
	return fresh, s.SaveMasterKey(fresh)
}

func (s *Store) ReplaceMasterKey(raw []byte) error { return s.SaveMasterKey(raw) }
