#!/usr/bin/env bash
set -euo pipefail

TUG="${1:?}"; IMG_DIR="${2:?}"; ROOTFS_DIR="${3:?}"; APK_INIT="${4:?}"
ALPINE_TGZ="${5:?}"; DATA_DISK="${6:?}"; MODE="${7:-interactive}"
KERNEL="$IMG_DIR/Image-c2w"; BBL="$IMG_DIR/bbl64.bin"
BOOT=apkboot
. "$(dirname "$0")/boot-lib.sh"

[ -f "$KERNEL" ]     || fail "missing $KERNEL (make kernel)"
[ -f "$BBL" ]        || fail "missing $BBL (make vendors)"
[ -f "$ALPINE_TGZ" ] || fail "missing Alpine seed $ALPINE_TGZ (make alpine)"
[ -f "$DATA_DISK" ]  || fail "missing data disk $DATA_DISK (make disk)"
fresh_root "$ROOTFS_DIR"

sh "$REPO/scripts/tug-seed.sh" "$WORK" "$ALPINE_TGZ"

if [ "$MODE" = test ]; then
    cat > "$WORK"/init <<'EOF'
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
mount -t devtmpfs dev /dev   2>/dev/null
mount -t proc     proc /proc 2>/dev/null
mount -t sysfs    sys /sys   2>/dev/null
mkdir -p /mnt
if mount -t ext4 /dev/vda /mnt 2>/dev/null || mount /dev/vda /mnt 2>/dev/null; then
    echo APK_VDA_MOUNT_OK
else
    echo APK_VDA_MOUNT_FAIL; poweroff -f
fi
if [ ! -x /mnt/sbin/apk ]; then
    echo APK_SEEDING
    ( cd /mnt && tar xpf /tug/alpine-minirootfs.tar.gz ) && echo APK_SEED_OK || echo APK_SEED_FAIL
else
    echo APK_ALREADY_SEEDED
fi
echo 'nameserver 10.0.2.3' > /mnt/etc/resolv.conf
mkdir -p /mnt/etc/ssl/certs
[ -f /tug/cacert.pem ] && cp /tug/cacert.pem /mnt/etc/ssl/certs/ca-certificates.crt
ifconfig lo 127.0.0.1 up 2>/dev/null
ifconfig eth0 10.0.2.15 up 2>/dev/null
route add default gw 10.0.2.2 2>/dev/null
mount -t devtmpfs dev /mnt/dev 2>/dev/null
mount -t proc proc /mnt/proc 2>/dev/null
mount -t sysfs sys /mnt/sys 2>/dev/null
APKVER=$(chroot /mnt /sbin/apk --version 2>&1 | head -1)
echo "APK_VERSION: $APKVER"
if [ -f /mnt/tug-persist-marker ]; then
    echo "APK_PERSIST_MARKER_PRESENT: $(cat /mnt/tug-persist-marker)"
else
    echo "tug-first-run-$(date +%s 2>/dev/null || echo X)" > /mnt/tug-persist-marker
    echo APK_PERSIST_MARKER_WRITTEN
fi
sync
echo APK_TEST_COMPLETE
echo "APK_UPDATE_START up=$(cut -d. -f1 /proc/uptime 2>/dev/null)"
if chroot /mnt /sbin/apk update 2>&1; then
    echo "APK_UPDATE_DONE up=$(cut -d. -f1 /proc/uptime 2>/dev/null)"
else
    echo "APK_UPDATE_FAIL rc=$?"
fi
sync
poweroff -f
EOF
else
    cp "$APK_INIT" "$WORK"/init
fi
chmod +x "$WORK"/init

sh "$REPO/scripts/pack-initramfs.sh" "$WORK" "$IMG_DIR/tug-apk.cpio.gz"

CMDLINE="console=hvc0 virtio_net.napi_tx=false"
set -- -m 1024 -d "$DATA_DISK" -a "$CMDLINE" "$BBL" "$KERNEL" "$IMG_DIR/tug-apk.cpio.gz"

if [ "$MODE" = test ]; then
    mkfifo "$SCRATCH/console"
    STATUS=0
    "$TUG" -c "${TUG_BUDGET:-30000}" "$@" <>"$SCRATCH/console" >"$LOG" 2>&1 ||
        STATUS=$?
    echo "---- apk boot (matched lines) ----"
    grep -aE 'APK_VDA_MOUNT_OK|APK_SEED_OK|APK_ALREADY_SEEDED|APK_VERSION:|APK_PERSIST|APK_UPDATE_DONE|APK_TEST_COMPLETE' "$LOG" | sed 's/\r$//' || true
    echo "----------------------------------"
    if [ "$STATUS" -eq 0 ] && grep -aq APK_TEST_COMPLETE "$LOG" &&
       grep -aqE 'APK_SEED_OK|APK_ALREADY_SEEDED' "$LOG" &&
       grep -aq 'APK_VERSION:' "$LOG"; then
        echo "APKBOOT: PASS — /dev/vda mounts (tug block backend), Alpine seeds, apk runs"
    else
        tail -40 "$LOG"
        fail "tug status $STATUS, log $LOG"
    fi
else
    echo "Booting the persistent Alpine/apk guest. Exit emulator: Ctrl-a x"
    exec "$TUG" "$@"
fi
