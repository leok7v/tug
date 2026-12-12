#!/bin/sh
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
version=${LINUX_RISCV_VER:-7.3.8}
toolchain="$repo/vendors/toolchain"
cross="$toolchain/bin/riscv64-linux-musl-"
image="$repo/vendors/diskimage/Image-c2w"
brew=$(brew --prefix)
gnu="$brew/opt/make/libexec/gnubin:$brew/opt/bison/bin:$brew/opt/flex/bin"
gnu="$gnu:$brew/opt/coreutils/libexec/gnubin:$brew/opt/gnu-sed/libexec/gnubin"
PATH="$gnu:$brew/opt/gawk/libexec/gnubin:$brew/bin:$PATH"
export PATH

if [ ! -x "${cross}gcc" ]; then
    echo "missing ${cross}gcc (make toolchain)" >&2
    exit 1
fi
src=$(sh "$repo/scripts/kernel-source.sh" "$version" \
    "$toolchain/riscv64-linux-musl/include/elf.h")
hostfix="-I$src/khostinc -D_UUID_T -D__GETHOSTUUID_H"
hostfix="$hostfix -include $src/khostinc/darwin-host.h"
cd "$src"
cp "$repo/config/linux-riscv64.config" .config
printf 'CONFIG_BLK_DEV_INITRD=y\nCONFIG_RD_GZIP=y\n' >> .config
make ARCH=riscv CROSS_COMPILE="$cross" olddefconfig
make ARCH=riscv CROSS_COMPILE="$cross" HOSTCFLAGS="$hostfix" \
    -j"$(sysctl -n hw.ncpu)" Image
mkdir -p "$repo/vendors/diskimage"
cp arch/riscv/boot/Image "$image"
echo "kernel: $image ($(du -h "$image" | cut -f1))"
