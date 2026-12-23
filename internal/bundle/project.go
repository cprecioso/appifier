package bundle

import (
	"bytes"
	"context"
	"embed"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"text/template"

	"appifier/internal/config"
	"appifier/internal/manifest"
)

// projectFiles is the Xcode project of an app, as templates. `Name` in a path is
// the name of the app.
//
//go:embed project
var projectFiles embed.FS

const servicesName = "services.json"

// writeProject writes an Xcode project with what is particular to the app. The
// rest is in the Swift package in runtime, which it refers to. It returns the logo.
func writeProject(ctx context.Context, support Support, cfg *config.Config, m *manifest.Manifest, logos []string) (string, error) {
	project := filepath.Join(support.build(), "projects", cfg.Name)
	if err := os.RemoveAll(project); err != nil {
		return "", err
	}
	if err := writeTemplates(project, cfg, m.Frontend); err != nil {
		return "", err
	}
	services, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return "", err
	}
	app := filepath.Join(project, "App")
	if err := os.WriteFile(filepath.Join(app, servicesName), services, 0o644); err != nil {
		return "", err
	}
	if err := run(ctx, support.tool("AppifierMakeDisk"), filepath.Join(app, "blank.asif"), filepath.Join(app, "empty.asif"), strconv.Itoa(cfg.DiskGiB)); err != nil {
		return "", err
	}
	// The same for every app. Xcode copies what the links lead to.
	for _, name := range []string{"appifier-guest", "mke2fs", "vmlinux"} {
		if err := os.Symlink("../../../support/"+name, filepath.Join(app, name)); err != nil {
			return "", err
		}
	}
	if err := linkVersions(filepath.Join(project, cfg.Name+".xcodeproj/project.xcworkspace"), "../../../../../../.."); err != nil {
		return "", err
	}
	layers := filepath.Join(app, "AppIcon.icon/Assets")
	if err := os.Mkdir(layers, 0o755); err != nil {
		return "", err
	}
	return drawLogo(ctx, support, filepath.Join(layers, "logo.png"), cfg.Name, logos)
}

// writeTemplates writes what only depends on the settings.
func writeTemplates(project string, cfg *config.Config, frontend manifest.Frontend) error {
	values := struct {
		*config.Config
		Frontend manifest.Frontend
	}{cfg, frontend}
	templates, err := fs.Sub(projectFiles, "project")
	if err != nil {
		return err
	}
	return fs.WalkDir(templates, ".", func(path string, entry fs.DirEntry, err error) error {
		target := filepath.Join(project, strings.ReplaceAll(path, "Name", cfg.Name))
		if err != nil || entry.IsDir() {
			return errors.Join(err, os.MkdirAll(target, 0o755))
		}
		parsed, err := template.ParseFS(templates, path)
		if err != nil {
			return err
		}
		var text bytes.Buffer
		if err := parsed.Execute(&text, values); err != nil {
			return err
		}
		return os.WriteFile(target, text.Bytes(), 0o644)
	})
}

// linkVersions makes Xcode use the same versions of packages as the runtime. The
// root is where the repository is, seen from where the link goes.
func linkVersions(workspace, root string) error {
	link := filepath.Join(workspace, "xcshareddata/swiftpm/Package.resolved")
	if err := errors.Join(os.MkdirAll(filepath.Dir(link), 0o755), os.RemoveAll(link)); err != nil {
		return err
	}
	return os.Symlink(root+"/runtime/Package.resolved", link)
}
