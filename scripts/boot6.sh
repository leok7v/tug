#!/usr/bin/env bash
set -euo pipefail

TUG="${1:?}"; IMG_DIR="${2:?}"; ROOTFS_DIR="${3:?}"; TUG_INIT="${4:?}"
MODE="${5:-interactive}"
KERNEL="$IMG_DIR/Image-c2w"
BBL="$IMG_DIR/bbl64.bin"
BUDGET="${TUG_BUDGET:-3000}"
BOOT=boot6
. "$(dirname "$0")/boot-lib.sh"

[ -f "$KERNEL" ] || fail "missing $KERNEL (make kernel)"
fresh_root "$ROOTFS_DIR"
sh "$REPO/scripts/rootfs-overlay.sh" "$WORK"
if [ "$MODE" = test ]; then
    cat > "$WORK"/init <<'EOF'
#!/bin/sh
mount -t proc proc /proc 2>/dev/null
echo TUG6_SHELL_OK
uname -a
poweroff -f
EOF
else
    cp "$TUG_INIT" "$WORK"/init
fi
chmod +x "$WORK"/init
sh "$REPO/scripts/pack-initramfs.sh" "$WORK" "$IMG_DIR/tug6.cpio.gz"

set -- -a "console=hvc0 virtio_net.napi_tx=false" \
    "$BBL" "$KERNEL" "$IMG_DIR/tug6.cpio.gz"
if [ "$MODE" = test ]; then
    mkfifo "$SCRATCH/console"
    STATUS=0
    "$TUG" -c "$BUDGET" "$@" <>"$SCRATCH/console" >"$LOG" 2>&1 ||
        STATUS=$?
    grep -aE 'TUG6_SHELL_OK|riscv64 Toybox|budget' "$LOG" |
        sed 's/\r$//' || true
    if [ "$STATUS" -eq 0 ] && grep -aq TUG6_SHELL_OK "$LOG"; then
        echo "BOOT6: PASS — our kernel boots to a toybox shell on TinyEMU"
    else
        tail -20 "$LOG"
        fail "tug status $STATUS, log $LOG"
    fi
else
    echo "Booting our kernel to an interactive shell. Exit: Ctrl-a x"
    exec "$TUG" "$@"
fi
