#!/bin/sh
set -eu
url=$1
out=$2
if [ ! -f "$out" ]; then
    curl -fsSLo "$out.part" "$url"
    mv "$out.part" "$out"
fi
