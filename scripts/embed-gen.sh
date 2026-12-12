#!/bin/sh
set -eu

ROOTFS_FS=$1
TUG_INIT=$2
BBL=$3
KERNEL=$4
OUT_CPIO=$5
OUT_S=$6
REPO=$(cd "$(dirname "$0")/.." && pwd)
W="$REPO/tmp/embed-gen/root"

fail() {
    echo "embed: FAIL: $1" >&2
    exit 1
}

present() {
    [ -f "$1" ] || fail "missing $1 (make kernel vendors)"
}

present "$BBL"
present "$KERNEL"
rm -rf "$W"
mkdir -p "$W"
cp -a "$ROOTFS_FS"/. "$W"/
chmod -R u+w "$W"
cp "$TUG_INIT" "$W"/init
chmod +x "$W"/init
sh "$REPO/scripts/rootfs-overlay.sh" "$W"
if [ -n "${TUG_ALPINE_SEED:-}" ] && [ -f "$TUG_ALPINE_SEED" ]; then
    sh "$REPO/scripts/tug-seed.sh" "$W" "$TUG_ALPINE_SEED"
fi
sh "$REPO/scripts/pack-initramfs.sh" "$W" "$OUT_CPIO"

{
    echo '.section __TEXT,__const'
    for np in "tug_bbl:$BBL" "tug_kernel:$KERNEL" "tug_initrd:$OUT_CPIO"; do
        nm="${np%%:*}"
        path="${np#*:}"
        printf '.balign 16\n.global _%s_start\n_%s_start:\n' "$nm" "$nm"
        printf '.incbin "%s"\n.global _%s_end\n_%s_end:\n' \
            "$path" "$nm" "$nm"
    done
} > "$OUT_S"

echo "embed: rootfs=$(du -h "$OUT_CPIO" | cut -f1)  asm=$OUT_S"
