package client

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// The running helper must never make a key: a new key is a new address the public address and its assistants would
// not follow. Only LoadOrCreateKey, for --print-url, makes one.
func TestLoadKeyNeverCreates(t *testing.T) {
	path := filepath.Join(t.TempDir(), "key.json")
	if _, err := LoadKey(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("LoadKey on no key: %v, want not exist", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("LoadKey created %s", path)
	}

	made, err := LoadOrCreateKey(path)
	if err != nil {
		t.Fatal(err)
	}
	loaded, err := LoadKey(path)
	if err != nil || !loaded.Equal(made) {
		t.Fatalf("LoadKey after create: %v, same key %v", err, loaded.Equal(made))
	}

	if err := os.WriteFile(path, []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := LoadOrCreateKey(path); err == nil {
		t.Fatal("a corrupt key was replaced")
	}
}
