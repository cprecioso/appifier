#!/bin/sh
# Usage: fetch-kernel.sh <archive url> <sha256 of the kernel> <destination>
set -eu
url=$1 sha256=$2 destination=$3

is_right() { [ -f "$1" ] && echo "$sha256  $1" | shasum -a 256 --check --status; }

is_right "$destination" && exit 0
mkdir -p "$(dirname "$destination")"
work=$(mktemp -d "$destination.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [ -n "${APPIFIER_KERNEL:-}" ]; then
    cp -L "$APPIFIER_KERNEL" "$work/vmlinux"
else
    echo "Downloading the Linux kernel (290 MB, only once)..." >&2
    curl --fail --location --progress-bar --output "$work/archive.tar.xz" "$url"
    # The entry is a link to a file with the version in its name.
    tar -xf "$work/archive.tar.xz" -C "$work" --include '*/share/kata-containers/vmlinux*'
    cp -L "$work"/opt/kata/share/kata-containers/vmlinux.container "$work/vmlinux"
fi
is_right "$work/vmlinux" || { echo "The kernel does not have the expected checksum." >&2; exit 1; }
mv "$work/vmlinux" "$destination"
