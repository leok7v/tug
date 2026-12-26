# tug

A minimalist, zero-dependency RISC-V Linux sandbox for agentic use on
execution-locked platforms (iOS/Android), with faster native paths where the
host allows. Guest = a Unix kernel in a box (toybox + tcc + later python/js).

The design rationale lives in `PLAN.md`. This README tracks what actually works.
Website: **https://leok7v.github.io/tug/** (source in `www/`, deployed via GitHub Pages).

## Why RISC-V (and not the host ISA)

iOS/Android App Store sandboxes forbid executing code generated at runtime
(W^X, no JIT entitlement), so on those platforms we **interpret**. RISC-V is the
simplest orthogonal ISA to interpret, so it's the portable guest everywhere.

Two speed tiers, deliberately separate:
- **Locked platforms (iOS/Android):** pure interpreter (TinyEMU core). The only
  viable path. This is the spine of the project.
- **Open platforms (macOS/Linux/Windows):** JIT/AOT-translate the *same* RISC-V
  image to host code — one payload everywhere.

Note: Hypervisor.framework / KVM cannot accelerate a RISC-V guest (no RISC-V
silicon on Apple/x86 hosts). A host-arch hypervisor VM is a *separate* product
with *different* (arm64/x86) images; it is deferred, not part of this spine.

## Status

### Milestone 0 — TinyEMU bring-up ✅

[TinyEMU](https://bellard.org/tinyemu/) (Bellard, MIT) builds headless on Apple
Silicon and boots Bellard's stock riscv64 Linux 4.15 to a shell.

- ~260 KB arm64 `temu`, **no external libraries** (FS_NET/SDL/x86/int128 off).
- macOS *build* portability is isolated in `compat/` shim headers; the only
  *functional* changes are commits over the tracked source in
  `vendors/tinyemu` (see Milestone 1).

```sh
make deps      # (macOS, one-time) Homebrew GNU build userland
make vendors   # checksum + unpack the tracked riscv64 disk image
make build     # compile temu from the tracked source in vendors/tinyemu
make gate      # boot the stock image through ./tug and assert
make boot6 MODE=test   # boot OUR 6.x kernel + rootfs, assert -> BOOT6: PASS
```

### Milestone 1 — our own payload, incl. a modern kernel ✅

Built entirely **natively on macOS, no Docker / no fork / no heavy deps**:

- **Toolchain:** riscv64-linux-musl GCC 13.3 via musl-cross-make (`make toolchain`).
- **toybox** rootfs via mkroot (`make rootfs`); the guest also gets static
  bash/curl/busybox-vi (`make bash curl busyboxvi`), overlaid into the image.
- **Our own Linux 7.3.8 kernel** (latest stable; 6.1.176 also works) boots on
  TinyEMU running our toybox userspace (`uname` → `7.3.8 … riscv64 Toybox`). Two
  ingredients TinyEMU lacked: the unprivileged `time` CSR (`rdtime`) modern
  userspace needs, and a `/reserved-memory` node so a 6.4+ kernel leaves the
  firmware's 2 MB alone (both commits over `vendors/tinyemu`). See
  [`docs/kernel.md`](docs/kernel.md) for the full reproducible recipe.
  `make boot6` boots it to an interactive shell (`make boot6 MODE=test` asserts).

### Phase 2 — standalone host orchestrator ✅ (in progress)

`src/tug.c` (`make orchestrator` → `./tug`) is a ~200 KB pure-C program that drives
the TinyEMU core **programmatically** — no JSON config, no SDL/x86/net — loading
bios/kernel/initrd into memory and wiring the guest console to host stdio. This is
the embeddable "kernel in a box" core for the iOS/Android path.

Measured booting our 7.3.8 kernel + a toybox initramfs whose init prints a
marker and powers off (`./tug -b …`, wall time = whole process, start to exit):

| guest RAM | peak RSS (7.3.8) | peak RSS (6.1.176) | wall-time (both) |
|----------:|-----------------:|-------------------:|-----------------:|
| 32 MiB    | 41.9 MiB         | 40.7 MiB           | 0.31 s |
| 64 MiB    | 73.9 MiB         | 72.7 MiB           | 0.31 s |
| 128 MiB   | 137.9 MiB        | 136.7 MiB          | 0.31 s |

→ **~10 MiB fixed overhead** (RSS = guest RAM + ~10), boots in as little as
**32 MiB**, ~0.3 s from launch to power-off. 7.3.8 costs 1.2 MiB more RSS than
6.1 and no measurable time. Conditions: 2026-12-12, Apple M5 Max, `-O2` build,
4 interleaved rounds with a 5 s idle before each boot; the wall times of all 24
boots fall within 0.303-0.315 s. One other process used ~44% of one core.

`make embed` goes one step further: it `.incbin`s the bios + kernel + an
interactive rootfs into the binary, producing **`./tug-embedded`** — a single
**~8 MB self-contained executable** that boots our Linux to a shell with **no
external files and no arguments** (run it from anywhere). That's the iOS/Android
app-bundle shape: one binary = the whole sandbox.

## Run it interactively (macOS Terminal.app)

The `boot6 MODE=test` and `apkboot MODE=test` targets assert
non-interactively. To actually *use* the guest from your `zsh` prompt, run one of
these in the foreground (your terminal is attached, so typing works):

**Our own Linux -> interactive toybox shell** (needs our kernel, built by
`make kernel`, see [`docs/kernel.md`](docs/kernel.md); the artifacts live in
`vendors/diskimage/`):
```sh
make boot6                # boots our kernel to a toybox shell
# at the  $  prompt, try:
#   uname -a
#   cat /proc/cpuinfo
#   ls -l / ; echo hi > /tmp/x ; cat /tmp/x
# leave with:  poweroff -f   (clean) — or Ctrl-a x to kill the emulator
```

**Two modes.** `tug` runs code a model wrote, so the default is the **safe**
mode: no network device at all, no TCP forwards, and the shared folder (`-S`) is
a wall that `..`, links and renames cannot leave. **`-o`** asks for the **open**
mode, for a person at the keyboard: the slirp NAT, `apk`, `-L` forwards and the
host's loopback through `10.0.2.2`. The examples below that need the network
carry `-o`.

**The standalone orchestrator (`./tug`)** — same guest, driven by our own binary
instead of `temu`. Run `make boot6` once first (it leaves an interactive rootfs at
`vendors/diskimage/tug6.cpio.gz`), then:
```sh
make orchestrator
./tug -o -a "console=hvc0 virtio_net.napi_tx=false" \
      vendors/diskimage/bbl64.bin \
      vendors/diskimage/Image-c2w \
      vendors/diskimage/tug6.cpio.gz
# add -b for boot-time + peak-RSS stats; poweroff -f to exit
```

**Self-contained binary — nothing external:**
```sh
make embed                # -> ./tug-embedded (~8 MB, payload baked in)
./tug-embedded            # boots our Linux to a shell, safe mode, no network
./tug-embedded -o         # the same with the network (open mode)
```

### Phase 4 — persistent Alpine userland with `apk` ✅

The toybox guest above is read-only and ephemeral. For an installable, persistent
userland we vendor the **Alpine 3.24 riscv64 minirootfs** and a **persistent ext4
data disk**, so inside the guest you can:

```sh
apk update && apk add bash clang nodejs npm python3 py3-pip cargo
```

…and it **persists across runs**, with room for agents to build code and use `/tmp`.

```sh
make alpine               # vendor the Alpine minirootfs (apk seed), sha256-checked
make disk                 # create tug-data.img — a sparse 32G ext4 disk (~13M on host)
                          #   override size: make disk DISK_SIZE=64G
                          #   (forcing a rebuild ERASES tug-data.img and its contents)
make apkboot              # boot it interactively; first run seeds /dev/vda from the
                          #   baked Alpine seed, then switch_roots into Alpine
make apkboot MODE=test    # non-interactive: assert mount + seed + apk + (slow) update
```

How it works: our kernel already has `VIRTIO_BLK` + `EXT4` built in, so the
data disk attaches as `/dev/vda` (no kernel rebuild, no TinyEMU patch — the
orchestrator drives the existing block-device API). A toybox initramfs (`/init`
= `config/tug-apk-init`) mounts `/dev/vda`, and on first boot extracts the Alpine
tarball onto it, drops in DNS (`10.0.2.3`) + our CA bundle, then `switch_root`s
into Alpine. `apk` then reaches `dl-cdn.alpinelinux.org` over the slirp NAT with
TLS — verified: `apk update` pulls both main+community indexes and `apk add bash`
installs and survives a reboot.

Self-contained apk binary (Alpine seed baked in):
```sh
make embed-apk            # -> ./tug-embedded-apk (Alpine seed + apk-init inside)
make disk && ./tug-embedded-apk -o  # auto-attaches ./tug-data.img (or $TUG_DISK / -d);
                                    #   -o for the network that apk needs
```

The disk attaches via `./tug -d tug-data.img …` for the plain orchestrator, or is
auto-detected (`tug-data.img` beside the binary, or `$TUG_DISK`) for the embedded
builds; `-d ""` disables it.

## Layout

```
Makefile            download → toolchain → toybox → rootfs → boot6 → embed
src/tug.c           standalone programmatic orchestrator (+ virtio-blk, 9p, ssh fwd)
config/tug-init     TinyEMU-appropriate pid-1 init for the full-system boot
config/tug-apk-init pid-1 init that seeds + switch_roots into the Alpine apk disk
compat/             macOS build shims (keep vendored source pristine)
scripts/            boot6.sh, apkboot.sh, build-*.sh, embed-gen.sh
docs/kernel.md      reproducible "our 6.x kernel on TinyEMU" recipe
www/                self-contained landing page (GitHub Pages); `make -C www`
vendors/tinyemu/    the TinyEMU source, tracked, our changes as commits over 2019-12-21
vendors/            every other download + extracted source + build (gitignored)
```

## Next

- An Android target. The iOS app runs on device, and the 9p share stays.
- Phase 3, from the baseline of about 6.5 MiB overhead and a 0.31 s boot:
  a direct-threaded interpreter, register pinning and AOT, and a
  Mach-exception MMU where the host permits one (see `PLAN.md` §3).
