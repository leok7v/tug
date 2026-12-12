#!/usr/bin/env bash
# Build our own arm64 Linux Image for Apple Virtualization (VZ/HVF), natively on
# macOS. Mirrors the riscv docs/kernel.md recipe but LLVM=1 — clang is the only
# arm64-Linux compiler that runs on macOS. Output: vendors/diskimage/Image-arm64
#
# Prereqs:  make aarch64-toolchain   (brew llvm+lld + a musl.cc aarch64 sysroot)
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
KVER="${LINUX_ARM_VER:-6.12}"
SR="$REPO/vendors/aarch64-linux-musl-cross/aarch64-linux-musl"
BREW="$(brew --prefix)"
LLVM="$(brew --prefix llvm)/bin"
LLD="$(brew --prefix lld)/bin"
export PATH="$LLVM:$LLD:$BREW/opt/make/libexec/gnubin:$BREW/opt/bison/bin:$BREW/opt/flex/bin:$BREW/opt/findutils/libexec/gnubin:$BREW/opt/coreutils/libexec/gnubin:$BREW/opt/gnu-sed/libexec/gnubin:$BREW/opt/gawk/libexec/gnubin:$BREW/bin:$PATH"

SRC="$(sh "$REPO/scripts/kernel-source.sh" "$KVER" "$SR/include/elf.h")"
cd "$SRC"
SSL="$(brew --prefix openssl)"
HOSTFIX="-I$SRC/khostinc -I$SSL/include -D_UUID_T -D__GETHOSTUUID_H"
export HOSTLDFLAGS="-L$SSL/lib"

make LLVM=1 ARCH=arm64 defconfig
# initramfs + the virtio devices VZ exposes; KVM off (no nested virt under VZ,
# and its gen-hyprel host tool wants <endian.h>).
./scripts/config --enable BLK_DEV_INITRD --enable RD_GZIP \
  --enable VIRTIO --enable VIRTIO_PCI --enable PCI_HOST_GENERIC \
  --enable VIRTIO_MMIO --enable VIRTIO_CONSOLE --enable VIRTIO_BLK \
  --enable VIRTIO_NET --enable HW_RANDOM_VIRTIO \
  --enable VSOCKETS --enable VIRTIO_VSOCKETS \
  --enable DEVTMPFS --enable DEVTMPFS_MOUNT --disable KVM
make LLVM=1 ARCH=arm64 HOSTCFLAGS="$HOSTFIX" olddefconfig
make LLVM=1 ARCH=arm64 HOSTCFLAGS="$HOSTFIX" -j"$(sysctl -n hw.ncpu)" Image
mkdir -p "$REPO/vendors/diskimage"
cp arch/arm64/boot/Image "$REPO/vendors/diskimage/Image-arm64"
echo "kernel: vendors/diskimage/Image-arm64 ($(du -h "$REPO/vendors/diskimage/Image-arm64" | cut -f1))"
