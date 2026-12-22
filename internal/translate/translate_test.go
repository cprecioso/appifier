package translate

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"appifier/internal/config"
	"appifier/internal/images"
	"appifier/internal/manifest"

	v1 "github.com/google/go-containerregistry/pkg/v1"
)

var update = flag.Bool("update", false, "rewrite the golden file")

// fakeImages answers without a network.
func fakeImages(_ context.Context, reference string) (*images.Image, error) {
	config := v1.Config{Cmd: []string{"serve"}, Env: []string{"PATH=/usr/bin:/bin"}}
	switch {
	case strings.Contains(reference, "postgres"):
		config = v1.Config{
			Entrypoint:   []string{"docker-entrypoint.sh"},
			Cmd:          []string{"postgres"},
			Env:          []string{"PATH=/usr/bin:/bin", "PGDATA=/var/lib/postgresql/18/docker"},
			ExposedPorts: map[string]struct{}{"5432/tcp": {}},
			Volumes:      map[string]struct{}{"/var/lib/postgresql": {}},
			StopSignal:   "SIGINT",
		}
	case strings.Contains(reference, "nginx"):
		config.ExposedPorts = map[string]struct{}{"80/tcp": {}}
	case strings.Contains(reference, "redis"):
		config.ExposedPorts = map[string]struct{}{"6379/tcp": {}}
		config.Volumes = map[string]struct{}{"/data": {}}
	case strings.Contains(reference, "paperless"):
		config = v1.Config{
			Entrypoint:   []string{"/init"},
			ExposedPorts: map[string]struct{}{"8000/tcp": {}},
			Volumes:      map[string]struct{}{"/usr/src/paperless/data": {}},
			WorkingDir:   "/usr/src/paperless/src/",
			Healthcheck:  &v1.HealthConfig{Test: []string{"CMD", "curl", "http://localhost:8000"}, Interval: 30 * time.Second, Timeout: 10 * time.Second, Retries: 5},
		}
	}
	return &images.Image{Pinned: "example.com/" + strings.NewReplacer(":", "-", "/", "-").Replace(reference) + "@sha256:0", Config: config, Size: 100}, nil
}

// translateText translates a compose file next to the given config settings.
func translateText(t *testing.T, compose, settings string) (*Result, error) {
	t.Helper()
	dir := t.TempDir()
	write(t, filepath.Join(dir, "compose.yaml"), compose)
	write(t, filepath.Join(dir, "app.yaml"), "name: Test App\ncompose: compose.yaml\n"+settings)
	cfg, err := config.Load(filepath.Join(dir, "app.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	return Translate(t.Context(), cfg, fakeImages)
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

// The golden file is also read by the runtime's tests, which keeps both
// descriptions of the manifest in step. Refresh it with: go test ./internal/translate -update
func TestPaperlessManifest(t *testing.T) {
	cfg, err := config.Load("../../examples/paperless/appifier.yaml")
	if err != nil {
		t.Fatal(err)
	}
	result, err := Translate(t.Context(), cfg, fakeImages)
	if err != nil {
		t.Fatal(err)
	}
	got, err := json.MarshalIndent(result.Manifest, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	got = append(got, '\n')
	const golden = "../../testdata/manifest.golden.json"
	if *update {
		write(t, golden, string(got))
	}
	want, err := os.ReadFile(golden)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(want) {
		t.Errorf("the manifest changed; if that is right, run with -update. Got:\n%s", got)
	}
}

func TestRefusals(t *testing.T) {
	web := "services:\n  web:\n    image: nginx\n    ports: ['8080:80']\n"
	tests := map[string]struct{ compose, settings, want string }{
		"same internal port": {
			compose: web + "  admin:\n    image: nginx\n",
			want:    "services admin and web all use port 80 inside their containers",
		},
		"same internal port, one only in expose": {
			compose: web + "  api:\n    image: api\n    expose: ['80']\n",
			want:    "services api and web all use port 80",
		},
		"docker socket":       {compose: web + "    volumes: ['/var/run/docker.sock:/var/run/docker.sock']\n", want: "web: needs the Docker socket"},
		"folder of the Mac":   {compose: web + "    volumes: ['/srv/media:/media']\n", want: "web: mounts /srv/media from the Mac"},
		"folder above":        {compose: web + "    volumes: ['../media:/media']\n", want: "from the Mac. Only folders next to the compose file"},
		"configuration file":  {compose: web + "    volumes: ['./compose.yaml:/etc/app.yaml']\n", want: "web: mounts the file ./compose.yaml"},
		"build":               {compose: web + "    build: .\n", want: "web: is built from source"},
		"privileged":          {compose: web + "    privileged: true\n", want: "web: is privileged"},
		"host network":        {compose: web + "    network_mode: host\n", want: "web: uses network_mode host"},
		"device":              {compose: web + "    devices: ['/dev/dri:/dev/dri']\n", want: "web: uses host devices"},
		"capability":          {compose: web + "    cap_add: [NET_ADMIN]\n", want: "web: asks for extra Linux capabilities"},
		"platform":            {compose: web + "    platform: linux/amd64\n", want: "web: is pinned to platform linux/amd64"},
		"copies":              {compose: web + "    deploy: {replicas: 3}\n", want: "web: runs 3 copies"},
		"udp":                 {compose: web + "  dns:\n    image: dns\n    ports: ['53:53/udp']\n", want: "dns: publishes UDP port 53"},
		"external volume":     {compose: web + "volumes: {media: {external: true}}\n", want: "volume media is external"},
		"external network":    {compose: web + "networks: {proxy: {external: true}}\n", want: "network proxy is external"},
		"network volume":      {compose: web + "volumes: {media: {driver_opts: {type: nfs}}}\n", want: "volume media uses a volume driver"},
		"read-only root":      {compose: web + "    read_only: true\n", want: "web: has a read-only file system"},
		"no healthcheck":      {compose: web + "    depends_on: {db: {condition: service_healthy}}\n  db:\n    image: postgres\n", want: "web: waits for db to be healthy, but db has no healthcheck"},
		"no page":             {compose: "services:\n  job:\n    image: job\n", want: "no service publishes a port"},
		"unclear page":        {compose: web + "  other:\n    image: other\n    ports: ['3000']\n", want: "several ports are published (other:3000, web:80)"},
		"unknown frontend":    {compose: web, settings: "frontend: www:80", want: "frontend names service www"},
		"example secret":      {compose: web + "    environment: {APP_SECRET_KEY: change-me}\n", want: "APP_SECRET_KEY still has the example value"},
		"secret to generate":  {compose: web + "    environment: {APP_SECRET: '[generate with openssl]'}\n", want: "APP_SECRET still has the example value"},
		"secret without user": {compose: web, settings: "secrets: [APP_KEY]", want: "secret APP_KEY is not used"},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			_, err := translateText(t, test.compose, test.settings)
			var unsupported *UnsupportedError
			if !errors.As(err, &unsupported) {
				t.Fatalf("got %v, want a refusal", err)
			}
			if !strings.Contains(err.Error(), test.want) {
				t.Errorf("got %q, want it to contain %q", err, test.want)
			}
		})
	}
}

func TestDotEnv(t *testing.T) {
	dir := t.TempDir()
	write(t, filepath.Join(dir, "compose.yaml"), "services:\n  web:\n    image: web:${TAG}\n    env_file: .env\n    ports: ['80']\n")
	write(t, filepath.Join(dir, ".env"), "TAG=2\nADDRESS=${APPIFIER_URL}\nAPP_KEY=\n")
	write(t, filepath.Join(dir, "app.yaml"), "name: Test\ncompose: compose.yaml\nsecrets: [APP_KEY]\n")
	cfg, err := config.Load(filepath.Join(dir, "app.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	result, err := Translate(t.Context(), cfg, fakeImages)
	if err != nil {
		t.Fatal(err)
	}
	web := result.Manifest.Services[0]
	if web.Image.Source != "web:2" || web.Environment["ADDRESS"] != "http://test.localhost" || web.Environment["APP_KEY"] != manifest.SecretPlaceholder("APP_KEY") {
		t.Errorf("wrong values from .env: %+v", web)
	}
}

func TestListensCorrectsPorts(t *testing.T) {
	const compose = "services:\n  web:\n    image: nginx\n    ports: ['80']\n  worker:\n    image: nginx\n    command: [work]\n"
	if _, err := translateText(t, compose, "listens: {worker: []}"); err != nil {
		t.Error(err)
	}
	if _, err := translateText(t, compose, "listens: {wroker: []}"); err == nil || !strings.Contains(err.Error(), "listens names service wroker") {
		t.Errorf("got %v, want the misspelled name to be refused", err)
	}
}

func TestReportsAllProblemsTogether(t *testing.T) {
	_, err := translateText(t, "services:\n  web:\n    image: nginx\n    ports: ['80']\n    privileged: true\n    devices: ['/dev/dri']\n", "")
	var unsupported *UnsupportedError
	if !errors.As(err, &unsupported) || len(unsupported.Problems) != 2 {
		t.Errorf("got %v, want two problems", err)
	}
}

func TestTranslation(t *testing.T) {
	result, err := translateText(t, `
services:
  web:
    image: nginx
    command: ["run", "--key", "${APP_KEY}"]
    ports: ["8080:80"]
    links: ["db:database"]
    depends_on:
      db: {condition: service_healthy}
    volumes: ["./inbox:/inbox:ro", "media:/media", "/etc/localtime:/etc/localtime:ro"]
    tmpfs: ["/run:size=1m,mode=755"]
    environment: {PUBLIC_URL: "${APPIFIER_URL}/x"}
    restart: "on-failure:3"
  db:
    image: postgres
    environment: {APP_KEY: ignored, FROM_SHELL: }
    healthcheck: {test: "pg_isready", interval: 5s}
    stop_signal: TERM
volumes: {media: }
`, "secrets: [APP_KEY]")
	if err != nil {
		t.Fatal(err)
	}
	m := result.Manifest
	db, web := m.Services[0], m.Services[1]
	equal := func(what string, got, want any) {
		t.Helper()
		g, _ := json.Marshal(got)
		w, _ := json.Marshal(want)
		if string(g) != string(w) {
			t.Errorf("%s: got %s, want %s", what, g, w)
		}
	}
	equal("frontend", m.Frontend, manifest.Frontend{Service: "web", Port: 80})
	equal("start order", []string{db.Name, web.Name}, []string{"db", "web"})
	equal("command", web.Arguments, []string{"run", "--key", manifest.SecretPlaceholder("APP_KEY")})
	equal("secret in environment", db.Environment["APP_KEY"], manifest.SecretPlaceholder("APP_KEY"))
	if _, ok := db.Environment["FROM_SHELL"]; ok {
		t.Error("the builder's own environment must not matter")
	}
	equal("own address", web.Environment["PUBLIC_URL"], "http://test-app.localhost/x")
	equal("time zone", web.HostFiles, []manifest.HostFile{{Target: "/etc/localtime", Kind: manifest.HostFileLocalTime}})
	equal("link alias", slices.Contains(db.Hostnames, "database"), true)
	equal("dependency", web.DependsOn, []manifest.Dependency{{Service: "db", Condition: manifest.DependencyHealthy}})
	equal("web volumes", web.Volumes, []manifest.Volume{
		{Key: "folder-inbox", Target: "/inbox", ReadOnly: true},
		{Key: "volume-media", Target: "/media", CopyFromImage: true},
	})
	equal("volume declared by the image", db.Volumes, []manifest.Volume{
		{Key: "anonymous-db%2Fvar%2Flib%2Fpostgresql", Target: "/var/lib/postgresql", CopyFromImage: true},
	})
	equal("tmpfs", web.Tmpfs, []manifest.Tmpfs{{Target: "/run", Options: []string{"size=1m", "mode=755"}}})
	equal("restart", web.Restart, manifest.Restart{Policy: manifest.RestartOnFailure, MaxRetries: 3})
	equal("stop signal", db.StopSignal, "SIGTERM")
	equal("healthcheck", db.Healthcheck, manifest.Healthcheck{
		Command: []string{"/bin/sh", "-c", "pg_isready"}, IntervalSeconds: 5, TimeoutSeconds: 30, Retries: 3,
	})
}
