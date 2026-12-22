package images

import (
	"os"
	"regexp"
	"strings"
	"testing"

	"github.com/google/go-containerregistry/pkg/name"
	v1 "github.com/google/go-containerregistry/pkg/v1"
)

// The guest system and the framework talk to each other, so both must have the
// same version.
func TestInitImageMatchesFramework(t *testing.T) {
	text, err := os.ReadFile("../../runtime/Package.swift")
	if err != nil {
		t.Fatal(err)
	}
	match := regexp.MustCompile(`containerization\.git", exact: "([^"]+)"`).FindSubmatch(text)
	if match == nil || !strings.HasSuffix(InitImageTag, ":"+string(match[1])) {
		t.Errorf("InitImageTag is %s, but the runtime uses version %s", InitImageTag, match)
	}
}

func TestPinnedName(t *testing.T) {
	digest := v1.Hash{Algorithm: "sha256", Hex: strings.Repeat("a", 64)}
	for reference, want := range map[string]string{
		"postgres:18":                "docker.io/library/postgres@",
		"docker.io/valkey/valkey:9":  "docker.io/valkey/valkey@",
		"ghcr.io/example/app:latest": "ghcr.io/example/app@",
	} {
		ref, err := name.ParseReference(reference)
		if err != nil {
			t.Fatal(err)
		}
		if got := pinnedName(ref.Context(), digest); got != want+digest.String() {
			t.Errorf("%s: got %s", reference, got)
		}
	}
}
