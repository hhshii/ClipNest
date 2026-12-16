package config

import (
	"bytes"
	"os"
	"testing"
)

func TestStorePreferencesAndMasterKeyRoundTrip(t *testing.T) {
	dir := t.TempDir()
	store, err := NewStore(dir)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}

	prefs, err := store.LoadPreferences()
	if err != nil {
		t.Fatalf("LoadPreferences initial failed: %v", err)
	}
	if !prefs.LANEnabled || prefs.RelayEnabled != (DefaultRelayURLFromEnv() != "") || prefs.RelayURL != DefaultRelayURLFromEnv() {
		t.Fatalf("unexpected defaults: %+v", prefs)
	}
	if prefs.DeviceID == "" {
		t.Fatal("expected generated DeviceID")
	}

	prefs.LANEnabled = false
	prefs.RelayURL = "wss://custom.example.com"
	prefs.StartOnLogin = true
	prefs.MonitoringPaused = true
	if err := store.SavePreferences(prefs); err != nil {
		t.Fatalf("SavePreferences failed: %v", err)
	}

	reloaded, err := store.LoadPreferences()
	if err != nil {
		t.Fatalf("LoadPreferences reload failed: %v", err)
	}
	if reloaded != prefs {
		t.Fatalf("round-trip mismatch:\ngot:  %+v\nwant: %+v", reloaded, prefs)
	}

	if _, err := store.LoadMasterKey(); !os.IsNotExist(err) {
		t.Fatalf("expected ErrNotExist before save, got %v", err)
	}

	key := bytes.Repeat([]byte{0x42}, 32)
	if err := store.SaveMasterKey(key); err != nil {
		t.Fatalf("SaveMasterKey failed: %v", err)
	}
	loadedKey, err := store.LoadMasterKey()
	if err != nil {
		t.Fatalf("LoadMasterKey failed: %v", err)
	}
	if !bytes.Equal(loadedKey, key) {
		t.Fatalf("master key mismatch: got %x want %x", loadedKey, key)
	}
}
