// Package config reads the file that says how to turn a compose file into an app.
package config

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v4"
)

// Config is the input file. Anything specific to one app belongs here.
type Config struct {
	Name string `yaml:"name"`
	// Compose files, relative to the config file. Later ones override earlier ones.
	Compose StringList `yaml:"compose"`
	// Profiles of the compose file to enable.
	Profiles    []string    `yaml:"profiles"`
	Identifier  string      `yaml:"identifier"`
	Version     string      `yaml:"version"`
	LibraryFile LibraryFile `yaml:"libraryFile"`
	// Icon is an image file with the logo, relative to the config file. Without
	// it, the logo comes from the image that serves the web page.
	Icon string `yaml:"icon"`
	// AccentColor is the color of buttons, selections and other controls, such as
	// "#17541f". The quotes matter, because # starts a comment. macOS uses it only when
	// the accent color in System Settings is Multicolor. Otherwise, and without this
	// setting, controls have the color that is chosen there.
	AccentColor string `yaml:"accent_color"`
	// AccentColorDark replaces it in dark mode.
	AccentColorDark string `yaml:"accent_color_dark"`
	// Frontend is "service:port". Only needed when the choice is ambiguous.
	Frontend string `yaml:"frontend"`
	// Listens corrects which ports a service uses inside its container, for
	// example {worker: []} when it runs the image of a web server without serving.
	Listens map[string][]int `yaml:"listens"`
	// Secrets are variable names. Each document gets its own random value,
	// which replaces that environment variable in every service that sets it and
	// is available to the compose file as ${NAME}.
	Secrets []string `yaml:"secrets"`
	// DiskSync is how far a flush of a service reaches: "full", the default, to
	// permanent storage; "fsync" to the drive, which may still hold it in its cache.
	DiskSync string `yaml:"disk_sync"`
	// DiskGiB is the most a document can hold. It takes no space until it is used,
	// but cannot change later.
	DiskGiB   int `yaml:"disk_gib"`
	MemoryMiB int `yaml:"memory_mib"`
	CPUs      int `yaml:"cpus"`

	// Automation opens a control socket for automated tests. See UseTestIdentity.
	Automation bool `yaml:"-"`

	dir string
}

// LibraryFile describes the documents of the app.
type LibraryFile struct {
	Extension string `yaml:"extension"`
	TypeName  string `yaml:"type_name"`
	// Encrypted is true, false (the default) or "optional", which lets people
	// choose for every new library. It covers everything in the library. Existing
	// libraries stay as they are, and still open.
	Encrypted Encrypted `yaml:"encrypted"`
}

// Encrypted is true, false or "optional" in the file.
type Encrypted string

const (
	EncryptedNever    Encrypted = "never"
	EncryptedOptional Encrypted = "optional"
	EncryptedAlways   Encrypted = "always"
)

func (e *Encrypted) UnmarshalYAML(node *yaml.Node) error {
	var always bool
	if node.Decode(&always) == nil {
		*e = EncryptedNever
		if always {
			*e = EncryptedAlways
		}
		return nil
	}
	if node.Kind != yaml.ScalarNode || node.Value != "optional" {
		return fmt.Errorf(`line %d: encrypted must be true, false or "optional"`, node.Line)
	}
	*e = EncryptedOptional
	return nil
}

// StringList accepts a single string or a list.
type StringList []string

func (l *StringList) UnmarshalYAML(node *yaml.Node) error {
	if node.Kind == yaml.ScalarNode {
		*l = []string{node.Value}
		return nil
	}
	var many []string
	if err := node.Decode(&many); err != nil {
		return err
	}
	*l = many
	return nil
}

var (
	identifierPattern = regexp.MustCompile(`^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$`)
	extensionPattern  = regexp.MustCompile(`^[a-z0-9]+$`)
	colorPattern      = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)
	variablePattern   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	unquotedColor     = regexp.MustCompile(`(?m)^accent_color(_dark)?:\s*#`)
	notSlug           = regexp.MustCompile(`[^a-z0-9]+`)
)

// Load reads and validates a config file and fills in the defaults.
func Load(path string) (*Config, error) {
	text, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	cfg := &Config{}
	decoder := yaml.NewDecoder(bytes.NewReader(text))
	decoder.KnownFields(true)
	if err := decoder.Decode(cfg); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	dir, err := filepath.Abs(filepath.Dir(path))
	if err != nil {
		return nil, err
	}
	cfg.dir = dir
	if unquotedColor.Match(text) {
		return nil, fmt.Errorf(`%s: colors need quotes, such as "#17541f", because # starts a comment`, path)
	}
	cfg.applyDefaults()
	if err := cfg.validate(); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return cfg, nil
}

func (c *Config) applyDefaults() {
	compact := strings.ReplaceAll(c.Slug(), "-", "")
	setDefault(&c.Identifier, "local.appifier."+c.Slug())
	setDefault(&c.Version, "1.0")
	setDefault(&c.LibraryFile.Extension, compact+"lib")
	setDefault(&c.LibraryFile.TypeName, c.Name+" Library")
	setDefault(&c.LibraryFile.Encrypted, EncryptedNever)
	setDefault(&c.DiskSync, "full")
	setDefault(&c.DiskGiB, 256)
	setDefault(&c.MemoryMiB, 2048)
	setDefault(&c.CPUs, 4)
}

func setDefault[T comparable](field *T, value T) {
	var zero T
	if *field == zero {
		*field = value
	}
}

func (c *Config) validate() error {
	var problems []error
	check := func(ok bool, format string, args ...any) {
		if !ok {
			problems = append(problems, fmt.Errorf(format, args...))
		}
	}
	check(c.Slug() != "", "name is required and needs at least one letter or digit")
	check(!strings.ContainsAny(c.Name, "/:$\n"), "name cannot contain a slash, a colon, a dollar sign or a line break")
	// Xcode would read these as the start of a comment or of a variable.
	for key, text := range map[string]string{"version": c.Version, "library_file.type_name": c.LibraryFile.TypeName} {
		check(!strings.ContainsAny(text, "$\n") && !strings.Contains(text, "//"), "%s cannot contain a dollar sign, two slashes or a line break", key)
	}
	check(!strings.HasPrefix(c.Name, "."), "name cannot start with a dot")
	check(len(c.Compose) > 0, "compose is required: the path of the compose file")
	check(identifierPattern.MatchString(c.Identifier), "identifier %q is not a bundle identifier such as com.example.app", c.Identifier)
	check(extensionPattern.MatchString(c.LibraryFile.Extension), "libraryFile.extension %q can only have lowercase letters and digits", c.LibraryFile.Extension)
	for _, color := range []string{c.AccentColor, c.AccentColorDark} {
		check(color == "" || colorPattern.MatchString(color), "%q is not a color such as \"#17541f\"", color)
	}
	check(c.AccentColor != "" || c.AccentColorDark == "", "accent_color_dark needs accent_color too")
	check(c.DiskSync == "full" || c.DiskSync == "fsync", "disk_sync must be full or fsync, not %q", c.DiskSync)
	check(c.DiskGiB >= 1 && c.DiskGiB <= 4096, "disk_gib must be between 1 and 4096")
	check(c.MemoryMiB >= 256, "memory_mib must be at least 256")
	check(c.CPUs >= 1, "cpus must be at least 1")
	for _, name := range c.Secrets {
		check(variablePattern.MatchString(name), "secret %q is not a valid variable name", name)
	}
	if c.Frontend != "" {
		_, _, err := c.FrontendTarget()
		check(err == nil, "%v", err)
	}
	return errors.Join(problems...)
}

// SetDiskSync overrides the setting from the file.
func (c *Config) SetDiskSync(mode string) error {
	c.DiskSync = mode
	return c.validate()
}

// UseTestIdentity lets scripts control the app, and makes it a different one from the app that is built for
// real use, so that tests share no images, logs, settings or document type with it.
func (c *Config) UseTestIdentity() {
	c.Automation = true
	c.Name += " Check"
	c.Identifier += ".check"
	c.LibraryFile.Extension += "check"
	c.LibraryFile.TypeName += " (Check)"
}

// Slug is the name in the form used for host and file names.
func (c *Config) Slug() string {
	return strings.Trim(notSlug.ReplaceAllString(strings.ToLower(c.Name), "-"), "-")
}

// URL is the address of the page inside the app.
func (c *Config) URL() string { return "http://" + c.Host() }

// Host is what the page is called inside the app.
func (c *Config) Host() string { return c.Slug() + ".localhost" }

// Dir is where the config file is. Compose paths are relative to it.
func (c *Config) Dir() string { return c.dir }

// ComposePaths are the absolute paths of the compose files.
func (c *Config) ComposePaths() []string {
	paths := make([]string, len(c.Compose))
	for i, path := range c.Compose {
		paths[i] = c.absolute(path)
	}
	return paths
}

// IconPath is the absolute path of the icon setting, or empty.
func (c *Config) IconPath() string {
	if c.Icon == "" {
		return ""
	}
	return c.absolute(c.Icon)
}

func (c *Config) absolute(path string) string {
	if filepath.IsAbs(path) {
		return path
	}
	return filepath.Join(c.dir, path)
}

// FrontendTarget splits the frontend setting. Both results are empty when unset.
func (c *Config) FrontendTarget() (service string, port int, err error) {
	if c.Frontend == "" {
		return "", 0, nil
	}
	service, text, ok := strings.Cut(c.Frontend, ":")
	port, convErr := strconv.Atoi(text)
	if !ok || service == "" || convErr != nil || port < 1 || port > 65535 {
		return "", 0, fmt.Errorf("frontend %q must look like service:port", c.Frontend)
	}
	return service, port, nil
}
