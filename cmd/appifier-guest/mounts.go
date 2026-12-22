//go:build linux

package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
)

// guestBinary is where the runtime mounts this program in every container.
const guestBinary = "/.appifier/bin/appifier-guest"

// mountConfig is a tmpfs when it has no Staging directory, and otherwise a
// volume. Staging is the volume's directory on the document's disk. The content
// is one level down, so that a new volume can be filled and then appear in one
// step.
type mountConfig struct {
	Target        string   `json:"target"`
	Staging       string   `json:"staging"`
	ReadOnly      bool     `json:"readOnly"`
	CopyFromImage bool     `json:"copyFromImage"`
	Options       []string `json:"options"`
}

// prepareMounts puts volumes and tmpfs mounts in place, outermost first. They
// belong to the container, not to one run of the service, so restarts and
// healthchecks see the same files.
func prepareMounts(mounts []mountConfig) error {
	slices.SortStableFunc(mounts, func(a, b mountConfig) int { return strings.Compare(a.Target, b.Target) })
	contents := map[string]string{}
	for _, mount := range mounts {
		if mount.Staging == "" {
			continue
		}
		content, err := prepareVolume(mount)
		if err != nil {
			return fmt.Errorf("prepare volume %s: %w", mount.Target, err)
		}
		contents[mount.Target] = content
	}
	for _, mount := range mounts {
		if err := os.MkdirAll(mount.Target, 0o755); err != nil {
			return err
		}
		content, isVolume := contents[mount.Target]
		var err error
		switch {
		case !isVolume:
			err = unix.Mount("tmpfs", mount.Target, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, strings.Join(mount.Options, ","))
		case mount.ReadOnly:
			err = bindReadOnly(content, mount.Target)
		default:
			err = unix.Mount(content, mount.Target, "", unix.MS_BIND, "")
		}
		if err != nil {
			return fmt.Errorf("mount %s: %w", mount.Target, err)
		}
	}
	// The service should only find its volumes where it expects them.
	for _, mount := range mounts {
		if mount.Staging != "" {
			unix.Unmount(mount.Staging, unix.MNT_DETACH)
		}
	}
	return nil
}

// fileConfig is a copy of a file of the Mac. The content is base64 in JSON.
type fileConfig struct {
	Target  string `json:"target"`
	Content []byte `json:"content"`
}

func writeFiles(files []fileConfig) error {
	for _, file := range files {
		if err := os.MkdirAll(filepath.Dir(file.Target), 0o755); err != nil {
			return err
		}
		// Often a link into the image's own time zone files, which must not change.
		if err := os.Remove(file.Target); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		if err := os.WriteFile(file.Target, file.Content, 0o644); err != nil {
			return err
		}
	}
	return nil
}

// prepareVolume returns the directory with the volume's content. A volume that
// does not exist yet is filled under another name first, so a crash halfway
// never leaves a partial one behind.
func prepareVolume(mount mountConfig) (string, error) {
	lock, err := os.Open(mount.Staging)
	if err != nil {
		return "", err
	}
	defer lock.Close()
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil { // Another service may share the volume.
		return "", err
	}

	content := filepath.Join(mount.Staging, "content")
	entries, err := os.ReadDir(content)
	if err == nil {
		if len(entries) == 0 && mount.CopyFromImage {
			// Docker fills a volume that is still empty when the next service uses it.
			return content, copyTree(mount.Target, content)
		}
		return content, nil
	}
	if !errors.Is(err, fs.ErrNotExist) {
		return "", err
	}

	partial := content + ".partial"
	if err := os.RemoveAll(partial); err != nil {
		return "", err
	}
	if err := os.Mkdir(partial, 0o755); err != nil {
		return "", err
	}
	if mount.CopyFromImage {
		if err := copyTree(mount.Target, partial); err != nil {
			return "", err
		}
	}
	if err := unix.Syncfs(int(lock.Fd())); err != nil {
		return "", err
	}
	if err := os.Rename(partial, content); err != nil {
		return "", err
	}
	return content, unix.Syncfs(int(lock.Fd()))
}

// copyTree copies the image's directory with owners, modes, times, links and
// extended attributes. A missing source is an empty one.
func copyTree(source, destination string) error {
	if info, err := os.Stat(source); err != nil || !info.IsDir() {
		return nil
	}
	return filepath.WalkDir(source, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		relative, err := filepath.Rel(source, path)
		if err != nil {
			return err
		}
		return copyEntry(path, filepath.Join(destination, relative))
	})
}

func copyEntry(source, destination string) error {
	var stat unix.Stat_t
	if err := unix.Lstat(source, &stat); err != nil {
		return &fs.PathError{Op: "lstat", Path: source, Err: err}
	}
	var err error
	switch stat.Mode & unix.S_IFMT {
	case unix.S_IFDIR:
		if err = os.Mkdir(destination, 0o755); errors.Is(err, fs.ErrExist) {
			err = nil
		}
	case unix.S_IFREG:
		err = copyContent(source, destination)
	case unix.S_IFLNK:
		var target string
		if target, err = os.Readlink(source); err == nil {
			err = os.Symlink(target, destination)
		}
	default:
		err = unix.Mknod(destination, stat.Mode, int(stat.Rdev))
	}
	if err != nil {
		return err
	}
	if err := unix.Lchown(destination, int(stat.Uid), int(stat.Gid)); err != nil {
		return err
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFLNK {
		if err := unix.Chmod(destination, stat.Mode&0o7777); err != nil {
			return err
		}
	}
	copyAttributes(source, destination)
	times := []unix.Timespec{stat.Atim, stat.Mtim}
	return unix.UtimesNanoAt(unix.AT_FDCWD, destination, times, unix.AT_SYMLINK_NOFOLLOW)
}

func copyContent(source, destination string) error {
	from, err := os.Open(source)
	if err != nil {
		return err
	}
	defer from.Close()
	to, err := os.OpenFile(destination, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	if _, err := io.Copy(to, from); err != nil {
		to.Close()
		return err
	}
	return to.Close()
}

// copyAttributes is best effort: few images use extended attributes.
func copyAttributes(source, destination string) {
	names := make([]byte, 64<<10)
	size, err := unix.Llistxattr(source, names)
	if err != nil {
		return
	}
	value := make([]byte, 64<<10)
	for name := range strings.SplitSeq(strings.TrimRight(string(names[:size]), "\x00"), "\x00") {
		if length, err := unix.Lgetxattr(source, name, value); name != "" && err == nil {
			unix.Lsetxattr(destination, name, value[:length], 0)
		}
	}
}

func bindReadOnly(source, target string) error {
	if err := unix.Mount(source, target, "", unix.MS_BIND, ""); err != nil {
		return &fs.PathError{Op: "bind", Path: target, Err: err}
	}
	// A bind mount only becomes read-only in a second step.
	var stat unix.Statfs_t
	if err := unix.Statfs(target, &stat); err != nil {
		return err
	}
	flags := uintptr(stat.Flags) & (unix.MS_NOSUID | unix.MS_NODEV | unix.MS_NOEXEC)
	if err := unix.Mount("", target, "", unix.MS_BIND|unix.MS_REMOUNT|unix.MS_RDONLY|flags, ""); err != nil {
		return &fs.PathError{Op: "remount read-only", Path: target, Err: err}
	}
	return nil
}
