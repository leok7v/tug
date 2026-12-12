#!/usr/bin/env python3
# build-sparse.py — pack a sparse disk image into a compact manifest Boat can
# expand on first launch (iOS can't create an ext4 fs, so we ship a pre-seeded
# one; bundling the raw 32G sparse file would balloon to 32G once the .ipa is
# unpacked on device, so we ship only the allocated extents).
#
# Format (little-endian):
#   magic   "TUGSPRS1"            (8 bytes)
#   total   UInt64                full image size in bytes
#   repeated until EOF:
#     offset UInt64, length UInt64, data[length]
#
# Usage: build-sparse.py <disk.img> <out.sparse>
import os, sys, struct


def data_start(fd: int, off: int, size: int) -> int:
    try:
        start = os.lseek(fd, off, os.SEEK_DATA)
    except OSError:
        start = size
    return start


def copy_extent(fd: int, out, start: int, length: int) -> None:
    remaining = length
    chunk = b"-"
    os.lseek(fd, start, os.SEEK_SET)
    while remaining > 0 and chunk:
        chunk = os.read(fd, min(1 << 20, remaining))
        out.write(chunk)
        remaining -= len(chunk)
    if remaining > 0:
        raise IOError("short read packing sparse image")


def pack(src: str, dst: str) -> tuple[int, int]:
    size = os.path.getsize(src)
    fd = os.open(src, os.O_RDONLY)
    data_bytes = 0
    with open(dst, "wb") as out:
        out.write(b"TUGSPRS1")
        out.write(struct.pack("<Q", size))
        start = data_start(fd, 0, size)
        while start < size:
            end = os.lseek(fd, start, os.SEEK_HOLE)
            out.write(struct.pack("<QQ", start, end - start))
            copy_extent(fd, out, start, end - start)
            data_bytes += end - start
            start = data_start(fd, end, size)
    os.close(fd)
    return size, data_bytes


def main() -> None:
    src, dst = sys.argv[1], sys.argv[2]
    size, data_bytes = pack(src, dst)
    print(f"sparse: {dst}  total={size/1e9:.1f}GB data={data_bytes/1e6:.1f}MB "
          f"manifest={os.path.getsize(dst)/1e6:.1f}MB")


main()
