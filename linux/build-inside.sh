#!/bin/bash
# Runs in the container that build.sh starts. /linux is this folder, /sources has
# the checked archives, and /output gets the results.
set -euo pipefail
source /linux/versions.sh

cat > /etc/apt/sources.list.d/debian.sources <<END
Types: deb
URIs: http://snapshot.debian.org/archive/debian/$SNAPSHOT
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
END
export DEBIAN_FRONTEND=noninteractive
apt-get -qq -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update
apt-get -qq -o Acquire::Retries=5 install --no-install-recommends \
    bc bison flex gcc libc6-dev make perl xz-utils >/dev/null

mkdir /build
tar -xf /sources/$LINUX.tar.xz -C /build
tar -xf /sources/$E2FSPROGS.tar.xz -C /build

cd /build/$E2FSPROGS
./configure --quiet --disable-nls --disable-fuse2fs LDFLAGS=-static >/dev/null
make --silent -j"$(nproc)" libs >/dev/null 2>&1
make --silent -C misc mke2fs >/dev/null
strip --output-target=elf64-littleaarch64 -o /output/mke2fs misc/mke2fs

cd /build/$LINUX
export KBUILD_BUILD_TIMESTAMP='2025-05-09 00:00:00 UTC' KBUILD_BUILD_USER=appifier KBUILD_BUILD_HOST=appifier
cp /linux/kernel.config arch/arm64/configs/appifier_defconfig
make --silent appifier_defconfig
make --silent savedefconfig
# Options that the kernel does not know, or that miss something they need, are
# dropped without a word otherwise.
diff /linux/kernel.config defconfig >&2 || { echo "kernel.config is not complete, see above." >&2; exit 1; }
make --silent -j"$(nproc)" Image >/dev/null
cp arch/arm64/boot/Image /output/vmlinux
