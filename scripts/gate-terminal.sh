#!/bin/sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
work="$root/tmp/gate-terminal"
tinyemu="$root/vendors/tinyemu"
pinned="$root/mac/gate/terminal.md5"

fail() {
    echo "GATE-TERMINAL: FAIL: $1" >&2
    exit 1
}

mkdir -p "$work"
cc -I"$root/compat" -include "$root/compat/darwin_compat.h" -I"$tinyemu" \
    -I"$root/src" -O2 -DCONFIG_SLIRP -D_FILE_OFFSET_BITS=64 -D_GNU_SOURCE \
    -DCONFIG_RISCV_MAX_XLEN=64 -c "$root/src/tug.c" -o "$work/tug.o" ||
    fail "src/tug.c did not compile"
objects=$(ls "$tinyemu"/*.o "$tinyemu"/slirp/*.o | grep -v '/temu\.o$')
swiftc -swift-version 5 -import-objc-header "$root/mac/Boat-Bridging.h" \
    -I "$root/src" "$root/mac/gate/main.swift" "$root/mac/Terminal.swift" \
    "$root/mac/Boat.swift" "$root/mac/Diag.swift" \
    "$root/mac/Platform-macOS.swift" \
    "$root/mac/GuestSession-macOS.swift" "$work/tug.o" $objects \
    -o "$work/terminal" > "$work/build.log" 2>&1 ||
    fail "the harness did not compile, see $work/build.log"
python3 - "$work/disk.img" <<'EOF' || fail "the test image was not written"
import sys
with open(sys.argv[1], "wb") as image:
    image.truncate(64 << 20)
    image.write(b"A" * 5000)
    image.seek((32 << 20) + 123)
    image.write(bytes(range(256)) * 40)
    image.seek((64 << 20) - 1)
    image.write(b"Z")
EOF
python3 "$root/mac/build-sparse.py" "$work/disk.img" "$work/disk.sparse" \
    > "$work/sparse.log" || fail "mac/build-sparse.py left with a status"
"$work/terminal" expand "$work/disk.sparse" "$work/disk.out" ||
    fail "DiskStore.expand refused a good manifest"
cmp "$work/disk.img" "$work/disk.out" ||
    fail "the image differs after the pack and the expand"
head -c 5030 "$work/disk.sparse" > "$work/cut.sparse"
if "$work/terminal" expand "$work/cut.sparse" "$work/cut.out" > /dev/null; then
    fail "DiskStore.expand accepted a cut manifest"
fi
"$work/terminal" > "$work/out.txt" || fail "the harness left with a status"
now=$(md5 -q "$work/out.txt" 2>/dev/null || md5sum "$work/out.txt" | cut -d' ' -f1)
if [ "${1:-}" = "pin" ]; then
    echo "$now" > "$pinned"
    cp "$work/out.txt" "$work/pinned.txt"
    echo "GATE-TERMINAL: pinned $now"
elif [ "$now" = "$(cat "$pinned")" ]; then
    echo "GATE-TERMINAL: PASS"
else
    fail "the output is $now, pinned $(cat "$pinned"); diff $work/out.txt"
fi
