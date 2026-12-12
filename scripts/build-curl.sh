#!/usr/bin/env bash
set -euo pipefail

TC="${1:?usage: build-curl.sh <toolchain_dir> <vendor_dir>}"
VENDOR="${2:?missing vendor dir}"
CROSS="$TC/bin/riscv64-linux-musl-"
export PATH="$TC/bin:$PATH"
J="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
FETCH="$(dirname "$0")/fetch.sh"

OUT="$VENDOR/curl-build"; mkdir -p "$OUT"
MBEDVER=3.6.2
CURLVER=8.11.1
MBEDINST="$OUT/mbedtls-prefix"

if [ ! -f "$MBEDINST/lib/libmbedtls.a" ]; then
    sh "$FETCH" \
        "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$MBEDVER/mbedtls-$MBEDVER.tar.bz2" \
        "$VENDOR/mbedtls-$MBEDVER.tar.bz2"
    rm -rf "$OUT/mbedtls" && mkdir -p "$OUT/mbedtls"
    tar xjf "$VENDOR/mbedtls-$MBEDVER.tar.bz2" -C "$OUT/mbedtls" --strip-components=1
    make -C "$OUT/mbedtls" lib CC="${CROSS}gcc" AR="${CROSS}ar" CFLAGS="-Os" -j"$J"
    mkdir -p "$MBEDINST/lib" "$MBEDINST/include"
    cp "$OUT"/mbedtls/library/*.a "$MBEDINST/lib/"
    cp -r "$OUT"/mbedtls/include/* "$MBEDINST/include/"
fi

if [ ! -x "$OUT/curl/src/curl" ]; then
    sh "$FETCH" "https://curl.se/download/curl-$CURLVER.tar.gz" \
        "$VENDOR/curl-$CURLVER.tar.gz"
    rm -rf "$OUT/curl" && mkdir -p "$OUT/curl"
    tar xzf "$VENDOR/curl-$CURLVER.tar.gz" -C "$OUT/curl" --strip-components=1
    ( cd "$OUT/curl" && ./configure --host=riscv64-linux-musl \
        --with-mbedtls="$MBEDINST" \
        --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
        --disable-shared --enable-static \
        --disable-ldap --disable-ldaps --disable-docs --disable-manual \
        --without-libpsl --without-zlib --without-brotli --without-zstd \
        --without-nghttp2 --without-libidn2 \
        CC="${CROSS}gcc" CPPFLAGS="-I$MBEDINST/include" \
        LDFLAGS="-static -L$MBEDINST/lib" )
    make -C "$OUT/curl" -j"$J" LDFLAGS="-all-static -L$MBEDINST/lib"
    "${CROSS}strip" "$OUT/curl/src/curl"
fi

rm -f "$OUT/cacert.pem.next"
sh "$FETCH" https://curl.se/ca/cacert.pem "$OUT/cacert.pem.next"
mv "$OUT/cacert.pem.next" "$OUT/cacert.pem"

echo "curl: $OUT/curl/src/curl ($(du -h "$OUT/curl/src/curl" | cut -f1))"
echo "ca:   $OUT/cacert.pem ($(du -h "$OUT/cacert.pem" | cut -f1))"
file "$OUT/curl/src/curl" | grep -q 'RISC-V' ||
    { echo "curl: not RISC-V" >&2; exit 1; }
