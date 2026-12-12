#!/bin/sh
set -eu
dir=$1
out="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
brew=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
PATH="$brew/opt/cpio/bin:$brew/opt/findutils/libexec/gnubin:$PATH"
export PATH
(cd "$dir" && find . > "$out.list")
(cd "$dir" && cpio -o -H newc -R +0:+0 --quiet < "$out.list" > "$out.cpio")
gzip -c "$out.cpio" > "$out.part"
mv "$out.part" "$out"
rm -f "$out.list" "$out.cpio"
