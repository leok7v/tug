REPO="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="$REPO/tmp/$BOOT"
WORK="$SCRATCH/root"
LOG="$SCRATCH/boot.log"

fail() {
    echo "$(echo "$BOOT" | tr '[:lower:]' '[:upper:]'): FAIL: $1" >&2
    exit 1
}

fresh_root() {
    rm -rf "$SCRATCH"
    mkdir -p "$WORK"
    cp -a "$1"/. "$WORK"/
    chmod -R u+w "$WORK"
}
