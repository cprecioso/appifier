// Package images looks images up in their registry without pulling them.
package images

import (
	"archive/tar"
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"

	"github.com/google/go-containerregistry/pkg/name"
	v1 "github.com/google/go-containerregistry/pkg/v1"
	"github.com/google/go-containerregistry/pkg/v1/remote"
	"github.com/google/go-containerregistry/pkg/v1/remote/transport"
)

// InitImageTag is the guest system of the containerization framework. Its
// version must equal the one pinned in runtime/Package.swift (tested).
const InitImageTag = "ghcr.io/apple/containerization/vminit:0.61.0"

// Platform is the only one the generated apps run.
var Platform = v1.Platform{OS: "linux", Architecture: "arm64"}

// Image is what the registry says about a reference right now.
type Image struct {
	// Pinned is the reference with its digest, spelled the way the runtime's
	// framework expects ("docker.io/library/postgres@sha256:...").
	Pinned string
	Config v1.Config
	// Size is the compressed download size in bytes.
	Size int64
}

// Resolver finds an image. Tests replace it.
type Resolver func(ctx context.Context, reference string) (*Image, error)

// Resolve asks the registry. It never sends credentials, because the generated
// app will not have any either.
func Resolve(ctx context.Context, reference string) (*Image, error) {
	ref, err := name.ParseReference(reference)
	if err != nil {
		return nil, fmt.Errorf("%q is not a valid image name", reference)
	}
	descriptor, err := remote.Get(ref, remote.WithContext(ctx), remote.WithPlatform(Platform))
	if err != nil {
		return nil, explain(reference, err)
	}
	image, err := descriptor.Image()
	if err != nil {
		return nil, fmt.Errorf("image %s has no version for Apple silicon (%s): %w", reference, Platform, err)
	}
	file, err := image.ConfigFile()
	if err != nil {
		return nil, explain(reference, err)
	}
	if file.OS != Platform.OS || file.Architecture != Platform.Architecture {
		return nil, fmt.Errorf("image %s is only published for %s/%s, and Appifier needs %s", reference, file.OS, file.Architecture, Platform)
	}
	manifest, err := image.Manifest()
	if err != nil {
		return nil, explain(reference, err)
	}
	size := manifest.Config.Size
	for _, layer := range manifest.Layers {
		size += layer.Size
	}
	return &Image{
		Pinned: pinnedName(ref.Context(), descriptor.Digest),
		Config: file.Config,
		Size:   size,
	}, nil
}

func pinnedName(repository name.Repository, digest v1.Hash) string {
	registry := repository.RegistryStr()
	if registry == name.DefaultRegistry {
		registry = "docker.io"
	}
	return fmt.Sprintf("%s/%s@%s", registry, repository.RepositoryStr(), digest)
}

func explain(reference string, err error) error {
	var response *transport.Error
	if errors.As(err, &response) {
		switch response.StatusCode {
		case http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound:
			return fmt.Errorf("image %s does not exist or is private; only public images are supported", reference)
		case http.StatusTooManyRequests:
			return fmt.Errorf("the registry of %s is limiting downloads from this address; try again later", reference)
		}
	}
	return fmt.Errorf("cannot look up image %s: %w", reference, err)
}

// Layers downloads the layers of a pinned image, from the last one, for as long
// as visit wants more.
func Layers(ctx context.Context, pinned string, visit func(layer *tar.Reader) (more bool, err error)) error {
	ref, err := name.ParseReference(pinned)
	if err != nil {
		return err
	}
	image, err := remote.Image(ref, remote.WithContext(ctx), remote.WithPlatform(Platform))
	if err != nil {
		return explain(pinned, err)
	}
	layers, err := image.Layers()
	if err != nil {
		return err
	}
	for _, layer := range slices.Backward(layers) {
		content, err := layer.Uncompressed()
		if err != nil {
			return err
		}
		more, err := visit(tar.NewReader(content))
		content.Close()
		if !more || err != nil {
			return err
		}
	}
	return nil
}
