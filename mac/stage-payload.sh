#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
out="$here/payload"
bios="$repo/vendors/diskimage/bbl64.bin"
kernel="$repo/vendors/diskimage/Image-c2w"
initrd="$repo/generated/tug-embed-apk.cpio.gz"
seed="$repo/tug-seed.img"
karm="$repo/vendors/diskimage/Image-arm64"
iarm="$repo/generated/tug-arm64-apk.cpio.gz"
darm="$repo/generated/data-arm64.sparse"

fail() {
    echo "stage-payload: FAIL: $1" >&2
    exit 1
}

present() {
    [ -f "$1" ] || fail "missing $1 ($2)"
}

present "$bios" "make vendors"
present "$kernel" "make kernel"
present "$initrd" "make embed-apk"
present "$seed" "make disk-seeded"
mkdir -p "$out"
cp -f "$bios" "$out/bios.bin"
cp -f "$kernel" "$out/kernel.bin"
cp -f "$initrd" "$out/initrd.cgz"
python3 "$here/build-sparse.py" "$seed" "$out/data.sparse"
if [ -f "$karm" ] && [ -f "$iarm" ] && [ -f "$darm" ]; then
    cp -f "$karm" "$out/kernel-arm64.bin"
    cp -f "$iarm" "$out/initrd-arm64.cgz"
    cp -f "$darm" "$out/data-arm64.sparse"
    echo "staged payload -> $out  (riscv + arm64)"
else
    rm -f "$out/kernel-arm64.bin" "$out/initrd-arm64.cgz" \
        "$out/data-arm64.sparse"
    echo "staged payload -> $out  (riscv only, make arm64 for arm64)"
fi
