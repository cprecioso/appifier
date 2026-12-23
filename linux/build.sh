#!/bin/sh
# Usage: build.sh <destination folder> [--again]
#
# Builds the Linux kernel and mke2fs from source, in a container. Does nothing
# when the folder already has the right files, unless told to build again.
#
# The result only depends on this folder: sources and toolchain are pinned and
# checked, and so is the outcome, in outputs.sha256. After changing something
# here on purpose, delete outputs.sha256 to have it written again.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/versions.sh"
mkdir -p "$1"
destination=$(cd "$1" && pwd)
expected=$here/outputs.sha256

is_right() { [ -f "$expected" ] && (cd "$1" && shasum -a 256 --check --status "$expected" 2>/dev/null); }

[ "${2:-}" != --again ] && is_right "$destination" && exit 0

# Docker, or Apple's own tool, which takes the same arguments.
engine=${APPIFIER_CONTAINER_ENGINE:-$(command -v docker || command -v container || true)}
[ -n "$engine" ] || {
    echo "Building the Linux kernel needs Docker (any variant) or Apple's container tool." >&2
    exit 1
}

work=$(mktemp -d "$destination/linux.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/output"

# Archives are kept, because kernel.org is slow at times.
sources=$destination/../sources
mkdir -p "$sources"
sources=$(cd "$sources" && pwd)
fetch() {
    [ -f "$sources/$1.tar.xz" ] || {
        echo "Downloading $1..." >&2
        curl --fail --silent --show-error --location --output "$work/archive" "$2"
        mv "$work/archive" "$sources/$1.tar.xz"
    }
    echo "$3  $sources/$1.tar.xz" | shasum -a 256 --check --status || {
        echo "$sources/$1.tar.xz does not have the expected checksum. Delete it to download it again." >&2
        exit 1
    }
}
fetch "$LINUX" "$LINUX_URL" "$LINUX_SHA256"
fetch "$E2FSPROGS" "$E2FSPROGS_URL" "$E2FSPROGS_SHA256"

echo "Building the Linux kernel (a few minutes, only once)..." >&2
"$engine" run --rm --platform linux/arm64 \
    --volume "$here:/linux:ro" --volume "$sources:/sources:ro" --volume "$work/output:/output" \
    "$IMAGE" bash /linux/build-inside.sh >&2

[ -f "$expected" ] || (cd "$work/output" && shasum -a 256 mke2fs vmlinux) > "$expected"
is_right "$work/output" || {
    echo "The result differs from outputs.sha256:" >&2
    (cd "$work/output" && shasum -a 256 mke2fs vmlinux) >&2
    exit 1
}
chmod 755 "$work/output/mke2fs"
mv "$work/output/mke2fs" "$work/output/vmlinux" "$destination/"
