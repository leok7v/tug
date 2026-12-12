# Building & booting our own Linux kernel on TinyEMU (native macOS, no Docker)

This documents the proven recipe for building a modern Linux (7.3.8 stable,
6.1 LTS also works) riscv64 kernel **natively on macOS arm64** and booting it on
the vendored TinyEMU with our toybox rootfs. No Docker, no fork, no OpenSBI, no
QEMU required.

Two emulator changes over the tracked TinyEMU source in `vendors/tinyemu` matter
for a modern kernel: the rdtime commit, and the reserved-memory node for the
firmware (needed from 6.4 on); everything else is kernel-config + host-tool setup.

## Why it didn't "just work", and the fix

- The 2019 TinyEMU is **capable** of booting Linux 6.x — `ktock/container2wasm`
  does it on an unmodified copy. The blocker was a CPU-completeness gap:
- TinyEMU never implemented the unprivileged **`time` CSR (`rdtime`, `0xc01`)** —
  its own comment says *"the 'time' counter is usually emulated"* (by firmware).
  Linux 4.15 tolerated the trap; **6.x does not**, so musl userspace `rdtime`
  faults → `SIGILL` → *"Attempted to kill init"*. The rdtime commit
  adds the CSR (returns `insn_counter / RTC_FREQ_DIV`, matching the CLINT mtime).
- Boot firmware: the **stock `bbl64.bin`** (from Bellard's disk image) works as-is.
- bbl lives in the first 2 MB of RAM and never tells the kernel. 6.1 skips the
  memory below its load address on its own; **7.x uses all of it**, so a large
  write (any tmpfs file of 2 MB or more, e.g. the Alpine seed in the initramfs)
  overwrote the firmware and hung the guest. TinyEMU now writes a
  `/reserved-memory` node with `no-map` for `[0x80000000, kernel start)`.
- Use a **full-ish kernel config** (container2wasm's), not a bare `allnoconfig`.

## Build the kernel

```sh
make deps          # Homebrew GNU userland (make, gnu-sed, gawk, bison, flex, …)
make kernel        # the toolchain [~20-40 min], then the kernel -> vendors/diskimage/Image-c2w
make rootfs        # toybox initramfs (needs `make headers`, which it runs)
```

`make kernel` runs `scripts/build-riscv-kernel.sh`. Set `LINUX_RISCV_VER` for a
version other than 7.3.8 (6.1.176 builds and boots too); the major version
picks the kernel.org directory. The script takes care of the macOS host fixes
through `scripts/kernel-source.sh`, which the arm64 kernel build shares:

1. **Case-sensitive filesystem.** The Linux tree has files differing only in case
   (e.g. `xt_CONNMARK.h` vs `xt_connmark.h`) that collide on macOS's default
   case-insensitive APFS. The source is unpacked on a 16 GB sparse
   case-sensitive APFS image, `vendors/tugkbuild.sparseimage`, mounted at
   `/Volumes/tugkbuild`. The image stays mounted after the build.
2. **Host-tool headers.** Kernel host tools `#include <elf.h>` (absent on macOS)
   and clash with Darwin's `uuid_t`. The script writes `khostinc/` in the source
   tree (an `elf.h` copied from the musl sysroot, a builtin-based `byteswap.h`
   and an `endian.h`) and passes `-D_UUID_T -D__GETHOSTUUID_H` via `HOSTCFLAGS`.
3. **Linux-only host calls.** The 7.x `usr/gen_init_cpio.c` uses
   `copy_file_range` and `O_LARGEFILE`. `compat/kernel-host/darwin-host.h`,
   forced in with `-include`, defines `O_LARGEFILE` as 0 and a
   `copy_file_range` that fails, so the tool falls back to read and write.

The config is `config/linux-riscv64.config`, a copy of container2wasm's TinyEMU
config (`config/tinyemu/linux_rv64_config`, fetched 2026-12-11), plus initrd
support. It sets `CONFIG_RISCV_SBI_V01=y`, which the 2018 `bbl64.bin` needs.

## Boot it

`make build` produces a `temu` with the rdtime patch. Boot config
(`vendors/diskimage/*.cfg`), using the stock `bbl64.bin` + our kernel + an
initramfs:

```
{ version: 1, machine: "riscv64", memory_size: 256,
  bios: "bbl64.bin", kernel: "Image-c2w", initrd: "<rootfs>.cpio.gz",
  cmdline: "console=hvc0 virtio_net.napi_tx=false",
  eth0: { driver: "user" } }
```

`uname` inside the guest then reports `Linux ... 7.3.8 ... riscv64 Toybox`.

**`virtio_net.napi_tx=false` is required** on 6.x: newer kernels default the NAPI
TX path on, which mishandles TinyEMU's virtio-net notifications and triggers a
`NETDEV WATCHDOG ... transmit queue timed out` hang. With it disabled the
interface comes up cleanly. (Drop `eth0`/the option entirely if you don't need
networking.)

## Known issues / TODO

- **mkroot's `/init` still blocks on `sntp time.google.com`**: TinyEMU exposes no
  RTC, so the guest clock starts at epoch 0 and the init's NTP step (no timeout)
  hangs. Not a kernel/virtio bug — use a custom init (or one that skips NTP) for a
  clean shell. The `vendors/diskimage/*test*.cfg` files boot self-running inits.
- **virtio-net** TX is fixed by `napi_tx=false`; full NAT connectivity to the
  outside is environment-dependent (host network / slirp), so verify on a real
  host.
- A freshly built `riscv-pk` bbl (container2wasm static-HTIF recipe) did not work
  in our hands (empty binary); the stock `bbl64.bin` is used instead.
