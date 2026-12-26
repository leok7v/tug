#!/usr/bin/env bash
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
ALPINE_TGZ="${1:?usage: build-arm64-initramfs.sh <alpine-aarch64-minirootfs.tar.gz>}"
OUT="$REPO/generated/tug-arm64-apk.cpio.gz"
WORK="$REPO/tmp/arm64-initramfs"
R="$WORK/r"
mkdir -p "$REPO/generated"
rm -rf "$WORK"
mkdir -p "$R"
tar xzf "$ALPINE_TGZ" -C "$R"

cat > "$R/init" <<'INIT'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin TERM=vt100
mount -t devtmpfs dev /dev 2>/dev/null
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
NEWROOT=/mnt; mkdir -p "$NEWROOT"
[ -b /dev/vda ] && mount -t ext4 /dev/vda "$NEWROOT" 2>/dev/null
if grep -q " $NEWROOT " /proc/mounts 2>/dev/null; then
  if [ ! -f "$NEWROOT/.tug-seeded" ]; then
    printf '\n  tug: first boot — seeding Alpine aarch64 onto /dev/vda ...\n'
    ( cd / && tar --exclude=./proc --exclude=./sys --exclude=./dev \
          --exclude=./mnt --exclude=./run --exclude=./tmp -cf - . ) \
      | ( cd "$NEWROOT" && tar -xf - ) && sync && : > "$NEWROOT/.tug-seeded"
    printf '  tug: seeded. apk is now persistent on /dev/vda.\n'
  fi
  mkdir -p "$NEWROOT/sbin" "$NEWROOT/usr/local/sbin" "$NEWROOT/usr/local/bin" "$NEWROOT/etc/profile.d" \
           "$NEWROOT/etc/tug-acpi/PWRF"
  for f in /sbin/tug-login /usr/local/sbin/tug-winsize /usr/local/bin/essentials \
           /usr/local/sbin/tug-beat /etc/profile.d/tug.sh /etc/profile.d/zz-essentials.sh \
           /etc/tug-acpi/PWRF/00000080; do
    [ -e "$f" ] && cp "$f" "$NEWROOT$f" 2>/dev/null
  done
  chmod +x "$NEWROOT/sbin/tug-login" "$NEWROOT/usr/local/sbin/tug-winsize" \
           "$NEWROOT/usr/local/sbin/tug-beat" "$NEWROOT/usr/local/bin/essentials" \
           "$NEWROOT/etc/tug-acpi/PWRF/00000080" 2>/dev/null
  mkdir -p "$NEWROOT/dev" "$NEWROOT/proc" "$NEWROOT/sys" "$NEWROOT/tmp"
  mount --move /dev  "$NEWROOT/dev"  2>/dev/null
  mount --move /proc "$NEWROOT/proc" 2>/dev/null
  mount --move /sys  "$NEWROOT/sys"  2>/dev/null
  mount -t tmpfs tmpfs "$NEWROOT/tmp" 2>/dev/null
  mkdir -p "$NEWROOT/dev/pts"
  mount -t devpts devpts "$NEWROOT/dev/pts" 2>/dev/null
  exec switch_root "$NEWROOT" /sbin/tug-login
else
  printf '\n  tug: no /dev/vda — running RAM-only (apk will not persist)\n\n'
  exec /sbin/tug-login
fi
INIT
chmod +x "$R/init"

mkdir -p "$R/sbin"
cat > "$R/sbin/tug-login" <<'LOGIN'
#!/bin/sh
export HOME=/root TERM=vt100 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
echo tug > /etc/hostname 2>/dev/null; hostname tug 2>/dev/null
ip link set lo up 2>/dev/null; ip link set eth0 up 2>/dev/null
udhcpc -i eth0 -q -n >/dev/null 2>&1
[ -s /etc/resolv.conf ] || echo 'nameserver 1.1.1.1' > /etc/resolv.conf
[ -x /usr/local/sbin/tug-winsize ] && /usr/local/sbin/tug-winsize &
grep -q tug.beat /proc/cmdline && [ -x /usr/local/sbin/tug-beat ] && /usr/local/sbin/tug-beat &
n=0
while [ ! -e /dev/input/event0 ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
[ -x /etc/tug-acpi/PWRF/00000080 ] && acpid -c /etc/tug-acpi -l /dev/null
cd /root 2>/dev/null || cd /
SH=/bin/ash; [ -x /bin/bash ] && SH=/bin/bash
export SHELL="$SH"
TTY=/dev/console; [ -c /dev/hvc0 ] && TTY=/dev/hvc0
exec setsid -c <>"$TTY" >&0 2>&1 "$SH" -l
LOGIN
chmod +x "$R/sbin/tug-login"

REPO_TC="$REPO/vendors/aarch64-linux-musl-cross"
mkdir -p "$R/usr/local/sbin"
cp "$REPO/config/tug-beat" "$R/usr/local/sbin/tug-beat"
chmod +x "$R/usr/local/sbin/tug-beat"
mkdir -p "$R/etc/tug-acpi/PWRF"
cp "$REPO/config/tug-power" "$R/etc/tug-acpi/PWRF/00000080"
chmod +x "$R/etc/tug-acpi/PWRF/00000080"
if [ -d "$REPO_TC" ]; then
  CLANG="$(brew --prefix llvm)/bin/clang"; LLD="$(brew --prefix lld)/bin/ld.lld"
  "$CLANG" --target=aarch64-linux-musl --sysroot="$REPO_TC/aarch64-linux-musl" \
    --gcc-toolchain="$REPO_TC" --ld-path="$LLD" -static -O2 -Wall -Werror \
    "$REPO/config/tug-winsize.c" -o "$R/usr/local/sbin/tug-winsize"
  chmod +x "$R/usr/local/sbin/tug-winsize"
fi

mkdir -p "$R/etc/profile.d"
cat > "$R/etc/profile.d/tug.sh" <<'BANNER'
if [ -t 0 ]; then
  echo
  echo "  tug — Alpine $(. /etc/os-release 2>/dev/null; echo "$VERSION_ID") aarch64 on Apple Virtualization (HVF)"
  echo "  setup:    run 'essentials' to install the dev toolchain (build-base clang node python ...)"
  echo "  packages: apk update && apk add <pkg>   e.g.  build-base clang  nodejs npm  python3 py3-pip  cargo"
  echo "  storage:  persistent /  on /dev/vda ($(df -h / 2>/dev/null | awk 'NR==2{print $2}'))   scratch: /tmp"
  echo "  keys:     poweroff -> shutdown"
  echo
fi
BANNER

mkdir -p "$R/usr/local/bin"
python3 - "$REPO/config/tug-apk-init" "$R" <<'EX'
import re, sys
src = open(sys.argv[1]).read(); out = sys.argv[2]
def grab(name): return re.search(r"<<'%s'\n(.*?)\n%s\n" % (name, name), src, re.S).group(1)
open(out + "/usr/local/bin/essentials", "w").write(grab("ESS"))
open(out + "/etc/profile.d/zz-essentials.sh", "w").write(grab("HOOK"))
EX
chmod +x "$R/usr/local/bin/essentials"

sh "$REPO/scripts/pack-initramfs.sh" "$R" "$OUT"
echo "initrd: generated/tug-arm64-apk.cpio.gz ($(du -h "$OUT" | cut -f1))"
