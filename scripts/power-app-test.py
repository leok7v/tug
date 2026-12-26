import plistlib
import subprocess
import sys
from pathlib import Path

GOT = "GOT-"
EXITED = "exit status 0"
READER = 'line:echo R""EADY; head -n 1 | sed s/^/G""OT-/'
ARMS = {
    "key": ["quit"],
    "typed": ["line:poweroff -f", "wait:2", "quit"],
}


def log_folder(app):
    with open(Path(app) / "Contents" / "Info.plist", "rb") as f:
        bundle = plistlib.load(f)["CFBundleIdentifier"]
    return Path.home() / "Library" / "Caches" / bundle


def command(app, arm):
    steps = ["wait-for::~#", READER, "wait-for:READY"] + ARMS[arm]
    binary = Path(app) / "Contents" / "MacOS" / Path(app).stem
    args = [str(binary), "--guest", "arm64", "--wait-timeout", "120"]
    for step in steps:
        args += ["--script", step]
    return args


def powered_off(app, arm, log):
    subprocess.run(command(app, arm), stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, timeout=300)
    folder = log_folder(app)
    diag = (folder / "diag.log").read_text(errors="replace")
    transcript = (folder / "transcript.log").read_text(errors="replace")
    Path(log).write_text(diag + "\n" + transcript)
    exited = EXITED in diag
    read_by_guest = GOT in transcript
    print(f"POWER-APP: arm {arm}, guest exit status 0 {int(exited)}, "
          f"a guest program read the request {int(read_by_guest)}")
    return exited and not read_by_guest


def main(argv):
    done = len(argv) == 4 and argv[2] in ARMS and \
        powered_off(argv[1], argv[2], argv[3])
    print("POWER-APP: " + ("PASS" if done else "FAIL"))
    return 0 if done else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
