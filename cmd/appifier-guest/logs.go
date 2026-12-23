//go:build linux

package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

const (
	maxLogSize = 20_000_000
	// How much of each log is shown.
	shownLogSize = 200_000
)

// writeLogs keeps the services' logs on the library's own disk, for libraries that
// must not leave anything readable on the Mac. Each line of input is the name of a
// service, a tab, and what the service printed. The log of the previous run stays.
func writeLogs(directory string, input io.Reader) error {
	type log struct {
		file *os.File
		size int
	}
	logs := map[string]*log{}
	start := func(name string) (*log, error) {
		path := filepath.Join(directory, name+".log")
		if err := os.Rename(path, filepath.Join(directory, name+".previous.log")); err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
		return &log{file: file}, err
	}

	reader := bufio.NewReader(input)
	for {
		text, err := reader.ReadString('\n')
		if name, line, ok := strings.Cut(text, "\t"); ok && isPlainName(name) {
			current := logs[name]
			if current == nil || current.size > maxLogSize {
				if current != nil {
					current.file.Close()
				}
				started, err := start(name)
				if err != nil {
					return err
				}
				logs[name], current = started, started
			}
			// A full disk must not end this: there is still the memory of the app.
			count, _ := current.file.WriteString(line)
			current.size += count
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

// showLogs prints the end of every log, the older run of each service first.
func showLogs(directory string) error {
	paths, err := filepath.Glob(filepath.Join(directory, "*.log"))
	if err != nil {
		return err
	}
	slices.SortFunc(paths, func(a, b string) int {
		// "db.previous.log" goes before "db.log".
		key := func(path string) string {
			return strings.Replace(strings.TrimSuffix(path, ".log"), ".previous", " 0", 1) + " 1"
		}
		return strings.Compare(key(a), key(b))
	})
	for _, path := range paths {
		file, err := os.Open(path)
		if err != nil {
			return err
		}
		fmt.Printf("===== %s =====\n", strings.TrimSuffix(filepath.Base(path), ".log"))
		if info, err := file.Stat(); err == nil && info.Size() > shownLogSize {
			file.Seek(-shownLogSize, io.SeekEnd)
			fmt.Println("(only the end is shown)")
		}
		io.Copy(os.Stdout, file)
		fmt.Println()
		file.Close()
	}
	return nil
}

// isPlainName keeps names from the Mac from becoming paths.
func isPlainName(name string) bool {
	return name != "" && !strings.HasPrefix(name, ".") && !strings.Contains(name, "/")
}
