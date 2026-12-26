#!/bin/sh
set -eu
root=$1
seed=$2
repo=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/tug"
cp "$seed" "$root/tug/alpine-minirootfs.tar.gz"
cp "$repo/config/tug-beat" "$root/tug/tug-beat"
cp "$repo/config/tug-power" "$root/tug/tug-power"
if [ -n "${TUG_CACERT:-}" ] && [ -f "$TUG_CACERT" ]; then
    cp "$TUG_CACERT" "$root/tug/cacert.pem"
fi
