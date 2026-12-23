// Package logo finds the logo of an app in the image that serves its web page.
package logo

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"appifier/internal/images"
)

const (
	maxLogoSize    = 4 << 20
	maxProgramSize = 512 << 20
	// largeEnough is the width at which a bitmap looks sharp at every icon size.
	largeEnough = 512
)

var (
	imageExtension = regexp.MustCompile(`(?i)\.(svg|png|webp|ico)$`)
	// Folders with files of libraries.
	foreign = regexp.MustCompile(`(^|/)(node_modules|site-packages|dist-packages|vendor|coverage|tests?)/`)
	// What follows the name in "logo-DWein0XN.svg". It always has a digit or capital.
	buildHash = regexp.MustCompile(`^[a-z]*[A-Z0-9][A-Za-z0-9]*$`)
	separator = regexp.MustCompile(`[-_ /.]+`)
	size      = regexp.MustCompile(`^\d+(x\d+)?$`)
)

// Find returns files that can be the logo, in no particular order. They are kept
// in the cache folder, because looking for them can take a large download.
func Find(ctx context.Context, image, cache string) ([]string, error) {
	repository, digest, _ := strings.Cut(image, "@")
	folder := filepath.Join(cache, strings.TrimPrefix(digest, "sha256:"))
	if _, err := os.Stat(folder); err != nil {
		if err := os.MkdirAll(cache, 0o755); err != nil {
			return nil, err
		}
		staged, err := os.MkdirTemp(cache, ".new-")
		if err != nil {
			return nil, err
		}
		defer os.RemoveAll(staged)
		if err := collect(ctx, image, separator.Split(repository, -1), staged); err != nil {
			return nil, err
		}
		if err := os.Rename(staged, folder); err != nil {
			return nil, err
		}
	}
	return filepath.Glob(filepath.Join(folder, "*", "*"))
}

// collect goes through the layers of the image from the last one, where apps
// usually are, and stops after the first one with a logo that is large enough.
func collect(ctx context.Context, image string, names []string, folder string) error {
	seen := map[[32]byte]bool{}
	done := false
	var failure error
	add := func(file string, content []byte) {
		hash := sha256.Sum256(content)
		if failure != nil || seen[hash] || !isLogo(file, names) {
			return
		}
		seen[hash] = true
		done = done || isSharp(file, content)
		// Files in different folders can have the same name.
		own := filepath.Join(folder, strconv.Itoa(len(seen)))
		failure = errors.Join(os.Mkdir(own, 0o755), os.WriteFile(filepath.Join(own, path.Base(file)), content, 0o644))
	}
	err := images.Layers(ctx, image, func(layer *tar.Reader) (bool, error) {
		for {
			header, err := layer.Next()
			if errors.Is(err, io.EOF) {
				return !done, failure
			}
			if err != nil {
				return false, err
			}
			if header.Typeflag != tar.TypeReg || foreign.MatchString(header.Name) {
				continue
			}
			isProgram := header.FileInfo().Mode()&0o111 != 0 && header.Size > 1<<20 && header.Size < maxProgramSize
			if !isProgram && (header.Size > maxLogoSize || !isLogo(header.Name, names)) {
				continue
			}
			content, err := io.ReadAll(layer)
			if err != nil {
				return false, err
			}
			if isProgram {
				embedded(content, add)
			} else {
				add(header.Name, content)
			}
		}
	})
	return err
}

// isLogo is true for names such as apple-touch-icon.png, icon-512x512.png and
// immich-logo.svg, where names are the words in the name of the image. Any other
// word means that it is something else, such as google-logo.svg or edit-icon.svg.
func isLogo(file string, names []string) bool {
	if !imageExtension.MatchString(file) || foreign.MatchString(file) {
		return false
	}
	name, _, _ := strings.Cut(path.Base(file), ".")
	words := separator.Split(name, -1)
	if last := len(words) - 1; last > 0 && len(words[last]) >= 6 && buildHash.MatchString(words[last]) && !size.MatchString(words[last]) {
		words = words[:last]
	}
	found := false
	for _, word := range words {
		switch word = strings.ToLower(word); word {
		case "logo", "icon", "favicon", "appicon":
			found = true
		case "apple", "touch", "precomposed", "android", "chrome", "web", "app", "pwa", "manifest", "maskable", "any":
		default:
			if !slices.Contains(names, word) && !size.MatchString(word) {
				return false
			}
		}
	}
	return found || strings.HasPrefix(strings.ToLower(name), "android-chrome")
}

func isSharp(file string, content []byte) bool {
	if strings.EqualFold(path.Ext(file), ".svg") {
		return true
	}
	return bytes.HasPrefix(content, []byte("\x89PNG")) && len(content) > 24 && binary.BigEndian.Uint32(content[16:]) >= largeEnough
}
