package bundle

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"appifier/internal/config"
	"appifier/internal/manifest"
)

// Xcode does not say what is wrong with a project that it cannot read, so this
// makes sure that all of its files are well-formed, whatever the app is called.
func TestProject(t *testing.T) {
	file := filepath.Join(t.TempDir(), "appifier.yaml")
	if err := os.WriteFile(file, []byte("name: 'Bücher & \"Co\" (Test)'\ncompose: compose.yaml\nlibraryFile: {encrypted: optional}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := config.Load(file)
	if err != nil {
		t.Fatal(err)
	}
	cfg.UseTestIdentity()
	project := t.TempDir()
	colors := func() string {
		text, err := os.ReadFile(filepath.Join(project, "App/Assets.xcassets/AccentColor.colorset/Contents.json"))
		var contents struct {
			Colors []struct {
				Color struct{ Components map[string]string }
			}
		}
		if err := errors.Join(err, json.Unmarshal(text, &contents)); err != nil {
			t.Fatal(err)
		}
		return fmt.Sprint(contents.Colors)
	}
	if err := writeTemplates(project, cfg, manifest.Frontend{}); err != nil {
		t.Fatal(err)
	}
	if got := colors(); got != "[{{map[]}}]" {
		t.Errorf("without a color, there are %s", got)
	}
	cfg.AccentColor, cfg.AccentColorDark = "#17541f", "#227c2e"
	if err := writeTemplates(project, cfg, manifest.Frontend{Service: "web", Port: 80}); err != nil {
		t.Fatal(err)
	}
	if got := colors(); got != "[{{map[alpha:1.000 blue:0x1f green:0x54 red:0x17]}} {{map[alpha:1.000 blue:0x2e green:0x7c red:0x22]}}]" {
		t.Errorf("wrong colors: %s", got)
	}
	for _, name := range []string{"Info.plist", "App.entitlements", cfg.Name + ".xcodeproj/project.pbxproj"} {
		if output, err := exec.Command("/usr/bin/plutil", "-lint", filepath.Join(project, name)).CombinedOutput(); err != nil {
			t.Errorf("%s: %s", name, output)
		}
	}
	main, err := os.ReadFile(filepath.Join(project, "App/Main.swift"))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		`frontend: .init(service: "web", port: 80, host: "b-cher-co-test-check.localhost")`,
		"encryption: .optional", ".init(cpus: 4, memoryMiB: 2048, diskSync: .full)", "automation: true",
	} {
		if !strings.Contains(string(main), want) {
			t.Errorf("Main.swift does not have %s:\n%s", want, main)
		}
	}
}
