#!/bin/sh
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
version=$1
elf=$2
volume=/Volumes/tugkbuild
image="$repo/vendors/tugkbuild.sparseimage"
tarball="$repo/vendors/linux-$version.tar.xz"
url="https://cdn.kernel.org/pub/linux/kernel/v${version%%.*}.x"
src="$volume/linux-$version"

[ -f "$elf" ] || { echo "kernel-source: missing $elf" >&2; exit 1; }
mkdir -p "$repo/vendors"
if [ ! -f "$image" ]; then
    hdiutil create -size 16g -type SPARSE -fs 'Case-sensitive APFS' \
        -volname tugkbuild "$image" >&2
fi
if [ ! -d "$volume" ]; then
    hdiutil attach "$image" >&2
fi
if [ ! -f "$tarball" ]; then
    curl -fSL -o "$tarball.part" "$url/linux-$version.tar.xz" >&2
    mv "$tarball.part" "$tarball"
fi
if [ ! -d "$src" ]; then
    tar xf "$tarball" -C "$volume"
fi
mkdir -p "$src/khostinc"
cp "$elf" "$src/khostinc/elf.h"
cp "$repo/compat/kernel-host/byteswap.h" "$repo/compat/kernel-host/endian.h" \
    "$repo/compat/kernel-host/darwin-host.h" "$src/khostinc/"
echo "$src"
