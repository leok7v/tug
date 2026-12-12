#!/bin/sh
set -eu

root=$1

replaced() {
    if [ -n "$2" ] && [ -f "$2" ]; then
        rm -f "$root/usr/bin/$1"
        cp "$2" "$root/usr/bin/$1"
        chmod 755 "$root/usr/bin/$1"
    fi
}

replaced bash "${TUG_BASH:-}"
replaced curl "${TUG_CURL:-}"
replaced busybox "${TUG_BUSYBOX:-}"
if [ -n "${TUG_CACERT:-}" ] && [ -f "$TUG_CACERT" ]; then
    mkdir -p "$root/etc/ssl/certs"
    cp "$TUG_CACERT" "$root/etc/ssl/certs/ca-certificates.crt"
fi
if [ -f "$root/usr/bin/busybox" ]; then
    rm -f "$root/usr/bin/vi"
    ln -s busybox "$root/usr/bin/vi"
fi
