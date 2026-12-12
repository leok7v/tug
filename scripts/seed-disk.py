import os
import pty
import sys

ASK = b"Install these?"
PROMPT = b"localhost:~#"
NODISK = b"apk persistence unavailable"
DOWN = (b"reboot: Power down", b"Power off")
CLEAR = b"rm -f /root/.config/tug/essentials-asked; sync; poweroff -f\n"


def chunk_read(fd: int) -> bytes:
    try:
        chunk = os.read(fd, 8192)
    except OSError:
        chunk = b""
    return chunk


def marker_seen(seen: bytearray, markers: tuple) -> bytes | None:
    return next((m for m in markers if m in seen), None)


def output_until(fd: int, markers: tuple, seen: bytearray) -> bytes | None:
    chunk = None
    while chunk != b"" and marker_seen(seen, markers) is None:
        chunk = chunk_read(fd)
        seen.extend(chunk)
        sys.stdout.write(chunk.decode("latin1", "replace"))
        sys.stdout.flush()
    return marker_seen(seen, markers)


def seeded(binary: str, disk: str) -> bool:
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(binary, [binary, "-d", disk])
    seen = bytearray()
    hit = output_until(fd, (ASK, PROMPT, NODISK), seen)
    if hit == ASK:
        os.write(fd, b"n\n")
        hit = output_until(fd, (PROMPT,), seen)
    if hit == PROMPT:
        os.write(fd, CLEAR)
        hit = output_until(fd, DOWN, seen)
    elif hit == NODISK:
        os.write(fd, b"poweroff -f\n")
    output_until(fd, (), seen)
    status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    return hit in DOWN and status == 0


def main(argv: list) -> int:
    ready = (len(argv) == 3 and os.access(argv[1], os.X_OK) and
             os.path.isfile(argv[2]))
    done = ready and seeded(argv[1], argv[2])
    verdict = "disk seeded and powered off cleanly" if done else (
        "FAIL: no clean seed (args: <tug-embedded-apk> <disk.img>)")
    print(f"\nseed-disk: {verdict}")
    return 0 if done else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
