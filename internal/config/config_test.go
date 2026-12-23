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
	if cfg.Identifier != "local.appifier.my-photos" || cfg.Document.Extension != "myphotoslib" || cfg.Document.TypeName != "My Photos Library" {
		t.Errorf("wrong names: %+v", cfg)
	}
	if cfg.DiskSync != "full" {
		t.Error("the default must be the safest disk mode")
	}
}

func TestInvalid(t *testing.T) {
	const valid = "name: Test\ncompose: compose.yaml\n"
	for text, want := range map[string]string{
		"compose: compose.yaml":                      "name is required",
		"name: Test":                                 "compose is required",
		valid + "internt: true":                      "internt",
		valid + "disk_sync: none":                    "disk_sync must be full or fsync",
		valid + "frontend: web":                      "must look like service:port",
		valid + "identifier: app":                    "not a bundle identifier",
		valid + "secrets: ['A B']":                   "not a valid variable name",
		valid + "secrets: [{name: A, kind: key}]":    "must be password or username",
		valid + "secrets: [{name: A, older: admin}]": "older",
		valid + "document: {extension: .x}":          "document.extension",
	} {
		if _, err := load(t, text); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: got %v, want %q", text, err, want)
		}
	}
}

func TestTestIdentitySharesNothing(t *testing.T) {
	cfg, err := load(t, "name: Photos\ncompose: compose.yaml\nidentifier: com.example.photos\ndocument: {extension: pics, type_name: Pictures}\n")
	if err != nil {
		t.Fatal(err)
	}
	real := *cfg
	cfg.UseTestIdentity()
	if cfg.Name == real.Name || cfg.Identifier == real.Identifier || cfg.Document.Extension == real.Document.Extension || cfg.Document.TypeName == real.Document.TypeName {
		t.Errorf("still shared: %+v", cfg)
	}
}
