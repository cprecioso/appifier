package translate

import (
	"fmt"
	"maps"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"appifier/internal/images"
	"appifier/internal/manifest"

	"github.com/compose-spec/compose-go/v2/types"
)

// hostFiles are the only files outside the project that can be mounted. Many
// compose files use them to give services the time zone of the host.
var hostFiles = map[string]manifest.HostFileKind{
	"/etc/localtime": manifest.HostFileLocalTime,
	"/etc/timezone":  manifest.HostFileTimeZone,
}

// checkVolume refuses mounts that reach outside the document.
func checkVolume(r *report, project *types.Project, service string, volume types.ServiceVolumeConfig) {
	switch volume.Type {
	case types.VolumeTypeVolume:
		if volume.Volume != nil && volume.Volume.Subpath != "" {
			r.refuse(service, "mounts part of a volume (subpath) at %s, which is not supported yet", volume.Target)
		}
	case types.VolumeTypeTmpfs:
	case types.VolumeTypeBind:
		checkBind(r, project, service, volume)
	default:
		r.refuse(service, "has a %q mount at %s, which is not supported", volume.Type, volume.Target)
	}
}

func checkBind(r *report, project *types.Project, service string, volume types.ServiceVolumeConfig) {
	if strings.HasSuffix(volume.Source, "docker.sock") {
		r.refuse(service, "needs the Docker socket, and there is no Docker here")
		return
	}
	if _, ok := hostFiles[volume.Source]; ok {
		return
	}
	relative, ok := relativeBind(project, volume.Source)
	if !ok {
		r.refuse(service, "mounts %s from the Mac. Only folders next to the compose file (./name) are supported, and they live inside the document. To keep this data in the document too, mount a named volume at %s in a second compose file", volume.Source, volume.Target)
		return
	}
	info, err := os.Stat(volume.Source)
	if err != nil {
		return // Docker would create an empty folder, and so does the runtime.
	}
	if !info.IsDir() {
		r.refuse(service, "mounts the file ./%s. Files next to the compose file are not supported yet", relative)
		return
	}
	entries, err := os.ReadDir(volume.Source)
	if err != nil || len(entries) > 0 {
		r.refuse(service, "mounts the folder ./%s, which already has files in it. The app would start with an empty folder; move the files away if that is fine", relative)
	}
}

// relativeBind returns the path of a bind mount below the project folder.
func relativeBind(project *types.Project, source string) (string, bool) {
	relative, err := filepath.Rel(project.WorkingDir, source)
	if err != nil || relative == "." || !filepath.IsLocal(relative) {
		return "", false
	}
	return filepath.ToSlash(relative), true
}

// volumes lists what a service keeps in the document, outermost mount first.
func volumes(project *types.Project, service types.ServiceConfig, image *images.Image) []manifest.Volume {
	result := []manifest.Volume{}
	mounted := map[string]bool{}
	for _, volume := range service.Volumes {
		target := path.Clean(volume.Target)
		mounted[target] = true
		entry := manifest.Volume{Target: target, ReadOnly: volume.ReadOnly}
		switch volume.Type {
		case types.VolumeTypeVolume:
			if volume.Source == "" {
				entry.Key = anonymousKey(service.Name, target)
			} else {
				entry.Key = "volume-" + url.PathEscape(volume.Source)
			}
			entry.CopyFromImage = volume.Volume == nil || !volume.Volume.NoCopy
		case types.VolumeTypeBind:
			if _, ok := hostFiles[volume.Source]; ok {
				continue
			}
			relative, _ := relativeBind(project, volume.Source)
			entry.Key = "folder-" + url.PathEscape(relative)
		default:
			continue
		}
		result = append(result, entry)
	}
	for _, target := range service.Tmpfs {
		location, _, _ := strings.Cut(target, ":")
		mounted[path.Clean(location)] = true
	}
	// Docker also keeps paths that the image declares as volumes. Without this
	// their content would be lost every time the document is closed.
	for _, declared := range slices.Sorted(maps.Keys(image.Config.Volumes)) {
		target := path.Clean(declared)
		if !mounted[target] {
			result = append(result, manifest.Volume{Key: anonymousKey(service.Name, target), Target: target, CopyFromImage: true})
		}
	}
	slices.SortStableFunc(result, func(a, b manifest.Volume) int { return strings.Compare(a.Target, b.Target) })
	return result
}

func copiedHostFiles(service types.ServiceConfig) []manifest.HostFile {
	result := []manifest.HostFile{}
	for _, volume := range service.Volumes {
		if kind, ok := hostFiles[volume.Source]; ok && volume.Type == types.VolumeTypeBind {
			result = append(result, manifest.HostFile{Target: path.Clean(volume.Target), Kind: kind})
		}
	}
	return result
}

func anonymousKey(service, target string) string {
	return "anonymous-" + url.PathEscape(service+target)
}

func tmpfs(service types.ServiceConfig) []manifest.Tmpfs {
	result := []manifest.Tmpfs{}
	for _, entry := range service.Tmpfs {
		target, options, _ := strings.Cut(entry, ":")
		mount := manifest.Tmpfs{Target: path.Clean(target), Options: []string{}}
		if options != "" {
			mount.Options = strings.Split(options, ",")
		}
		result = append(result, mount)
	}
	for _, volume := range service.Volumes {
		if volume.Type != types.VolumeTypeTmpfs {
			continue
		}
		mount := manifest.Tmpfs{Target: path.Clean(volume.Target), Options: []string{}}
		if volume.Tmpfs != nil && volume.Tmpfs.Size > 0 {
			mount.Options = append(mount.Options, fmt.Sprintf("size=%d", volume.Tmpfs.Size))
		}
		if volume.Tmpfs != nil && volume.Tmpfs.Mode > 0 {
			mount.Options = append(mount.Options, fmt.Sprintf("mode=%o", volume.Tmpfs.Mode))
		}
		result = append(result, mount)
	}
	return result
}
