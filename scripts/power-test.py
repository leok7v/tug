import os
import signal
import subprocess
import sys

READY = b"POWER_READY"
GOT = b"GOT-"


def output_until(proc, marker, seen):
    chunk = None
    while chunk != b"" and marker not in seen:
        chunk = proc.stdout.read1(4096)
        seen.extend(chunk)
    return marker in seen


def powered_off(arm, command, log):
    proc = subprocess.Popen(command, stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    seen = bytearray()
    ready = output_until(proc, READY, seen)
    if ready and arm == "typed":
        proc.stdin.write(b"poweroff -f\n")
        proc.stdin.flush()
    elif ready:
        os.kill(proc.pid, signal.SIGTERM)
    seen.extend(proc.stdout.read())
    status = proc.wait()
    with open(log, "wb") as f:
        f.write(seen)
    read_by_guest = GOT in seen
    print(f"POWER: arm {arm}, ready {int(ready)}, tug status {status}, "
          f"a guest program read the request {int(read_by_guest)}")
    return ready and status == 0 and not read_by_guest


def main(argv):
    done = len(argv) > 3 and powered_off(argv[1], argv[3:], argv[2])
    print("POWER: " + ("PASS" if done else "FAIL"))
    return 0 if done else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
