#!/bin/sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
tug="$root/tug"
image="$root/vendors/diskimage"
work="$root/tmp/gate"
bios="$image/bbl64.bin"
kernel="$image/kernel-riscv64.bin"

fail() {
    echo "GATE: FAIL: $1" >&2
    exit 1
}

present() {
    [ -e "$1" ] || fail "missing $1 (make vendors build orchestrator)"
}

boot() {
    log=$1
    shift
    "$tug" "$@" -m 128 -a "console=hvc0 root=/dev/vda rw" \
        -d "$work/root.bin" -S "$work/share" "$bios" "$kernel" > "$log" 2>&1
}

printed_once() {
    [ "$(grep -c "$2" "$1")" = 1 ] || fail "$3: not one '$2' in $1"
}

printed() {
    grep -q "$2" "$1" || fail "$3: no '$2' in $1"
}

absent() {
    if grep -q "$2" "$1"; then
        fail "$3: '$2' in $1"
    fi
}

refused() {
    what=$1
    shift
    if "$tug" "$@" > "$work/refused.log" 2>&1 < /dev/null; then
        fail "tug accepted $what"
    fi
}

present "$tug"
present "$bios"
present "$kernel"
present "$image/root-riscv64.bin"
rm -rf "$work"
mkdir -p "$work/share"
cp "$image/root-riscv64.bin" "$work/root.bin"
echo "share-from-host" > "$work/share/in.txt"

printf '%s\n' 'uname -m' 'echo shell-$((6 * 7))' 'stty size' 'ifconfig -a' \
    'mkdir -p /mnt/s && mount -t 9p -o trans=virtio tugshare /mnt/s' \
    'cat /mnt/s/in.txt' 'echo share-from-guest > /mnt/s/out.txt' \
    'echo disk-kept > /root/mark.txt' 'sync' 'halt -f' |
    boot "$work/boot1.log" || fail "boot 1 left with a non-zero status"
printed "$work/boot1.log" '^riscv64' "the guest"
printed "$work/boot1.log" '^shell-42' "the console"
printed "$work/boot1.log" '^25 80' "the resize to the default size"
printed "$work/boot1.log" '^share-from-host' "the share, host to guest"
printed "$work/share/out.txt" '^share-from-guest' "the share, guest to host"
printed "$work/boot1.log" 'System halted' "the power off"
printed "$work/boot1.log" '^lo ' "the interface list of the safe mode"
absent "$work/boot1.log" 'eth0' "the safe mode has no network"

printf '%s\n' 'ifconfig -a' 'halt -f' | boot "$work/open.log" -o ||
    fail "the open boot left with a non-zero status"
printed "$work/open.log" 'eth0' "the open mode has the network"

printf '%s\n' 'cat /root/mark.txt' 'halt -f' |
    boot "$work/boot2.log" -b || fail "boot 2 left with a non-zero status"
printed "$work/boot2.log" '^disk-kept' "the data disk across two boots"
printed_once "$work/boot2.log" 'wall=' "the statistics of -b"

printf 'echo a\001\001b\n\001x' | boot "$work/quit1.log" ||
    fail "the Ctrl-A x escape left with a non-zero status"
printed "$work/quit1.log" 'tug. terminated' "the Ctrl-A x escape"
printf '\003\003\003\003' | boot "$work/quit2.log" ||
    fail "the fourth Ctrl-C left with a non-zero status"
printed "$work/quit2.log" 'press Ctrl-C again' "the third Ctrl-C"
printed "$work/quit2.log" 'tug. terminated' "the fourth Ctrl-C"

status=0
boot "$work/budget.log" -c 200 < /dev/null || status=$?
[ "$status" = 2 ] || fail "the budget: status $status, not 2"
printed "$work/budget.log" 'budget of 200 slices spent' "the budget"

refused "no payload"
refused "an absent data disk" -d "$work/absent.img" "$bios" "$kernel"
refused "an absent share" -S "$work/absent" "$bios" "$kernel"
refused "a bad forward" -L nonsense "$bios" "$kernel"
: > "$work/empty.bin"
refused "an empty kernel" "$bios" "$work/empty.bin"

echo "GATE: PASS"
