package config

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func load(t *testing.T, text string) (*Config, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "app.yaml")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return Load(path)
}

func TestDefaults(t *testing.T) {
	cfg, err := load(t, "name: My Photos\ncompose: compose.yaml\n")
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Identifier != "local.appifier.my-photos" || cfg.LibraryFile.Extension != "myphotoslib" || cfg.LibraryFile.TypeName != "My Photos Library" {
		t.Errorf("wrong names: %+v", cfg)
	}
	if cfg.DiskSync != "full" {
		t.Error("the default must be the safest disk mode")
	}
}

func TestEncrypted(t *testing.T) {
	for text, want := range map[string]Encrypted{
		"":                                         EncryptedNever,
		"libraryFile: {extension: x}\n":            EncryptedNever,
		"libraryFile: {encrypted: false}\n":        EncryptedNever,
		"libraryFile: {encrypted: true}\n":         EncryptedAlways,
		"libraryFile: {encrypted: optional}\n":     EncryptedOptional,
		"libraryFile: {encrypted: \"optional\"}\n": EncryptedOptional,
	} {
		cfg, err := load(t, "name: Test\ncompose: compose.yaml\n"+text)
		if err != nil {
			t.Errorf("%q: %v", text, err)
		} else if cfg.LibraryFile.Encrypted != want {
			t.Errorf("%q: got %q, want %q", text, cfg.LibraryFile.Encrypted, want)
		}
	}
}

func TestInvalid(t *testing.T) {
	const valid = "name: Test\ncompose: compose.yaml\n"
	for text, want := range map[string]string{
		"compose: compose.yaml":                   "name is required",
		"name: Test":                              "compose is required",
		valid + "internt: true":                   "internt",
		valid + "accent_color: green":             `"green" is not a color`,
		valid + "accent_color: '#1754'":           `"#1754" is not a color`,
		valid + "accent_color: #17541f":           "colors need quotes",
		valid + "accent_color_dark: '#17541f'":    "needs accent_color too",
		valid + "disk_sync: none":                 "disk_sync must be full or fsync",
		valid + "frontend: web":                   "must look like service:port",
		valid + "identifier: app":                 "not a bundle identifier",
		valid + "secrets: ['A B']":                "not a valid variable name",
		valid + "libraryFile: {extension: .x}":    "libraryFile.extension",
		valid + "libraryFile: {encrypted: maybe}": `must be true, false or "optional"`,
	} {
		if _, err := load(t, text); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: got %v, want %q", text, err, want)
		}
	}
}

func TestTestIdentitySharesNothing(t *testing.T) {
	cfg, err := load(t, "name: Photos\ncompose: compose.yaml\nidentifier: com.example.photos\nlibraryFile: {extension: pics, type_name: Pictures}\n")
	if err != nil {
		t.Fatal(err)
	}
	real := *cfg
	cfg.UseTestIdentity()
	if cfg.Name == real.Name || cfg.Identifier == real.Identifier || cfg.LibraryFile.Extension == real.LibraryFile.Extension || cfg.LibraryFile.TypeName == real.LibraryFile.TypeName {
		t.Errorf("still shared: %+v", cfg)
	}
}
