"""Offline x64 cross-build checks. Does not launch a player or sign a release."""
from hashlib import sha256
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

TARGET = "x86_64-pc-windows-gnu"


def build(directory, headless=False):
    options = ["--no-default-features"] if headless else ["--features", "windows-player"]
    subprocess.run(
        ["cargo", "build", "--offline", "--locked", "--release", "--target", TARGET,
         "--bins", "--target-dir", directory, *options], check=True,
        env=dict(os.environ, RUSTFLAGS="-C link-arg=-Wl,--no-insert-timestamp"))
    release = Path(directory, TARGET, "release")
    expected = {"mpx.exe"} if headless else {"mpx.exe", "mpx-player.exe"}
    if {p.name for p in release.glob("*.exe")} != expected:
        raise SystemExit("Unexpected Windows target inventory")
    hashes = {}
    for name in sorted(expected):
        path = release / name
        imports = subprocess.check_output(["x86_64-w64-mingw32-objdump", "-p", path],
                                          text=True, env=dict(os.environ, LC_ALL="C"))
        gui = name == "mpx-player.exe"
        subsystem = 2 if gui else 3
        if not re.search(rf"^Subsystem\s+0*{subsystem}\s", imports, re.M):
            raise SystemExit(f"Unexpected subsystem for {name}")
        for symbol, required in {"GetOpenFileNameW": gui, "waveOutOpen": not headless,
                                 "waveOutWrite": not headless, "waveOutClose": not headless}.items():
            if (symbol in imports) != required:
                raise SystemExit(f"Unexpected {symbol} profile for {name}")
        hashes[name] = sha256(path.read_bytes()).hexdigest()
        print("controller" if headless else "player", name, path.stat().st_size, hashes[name])
    return hashes


if __name__ == "__main__":
    with TemporaryDirectory() as scratch:
        candidate = build("target/windows")
        if candidate != build(Path(scratch, "repeat")):
            raise SystemExit("Windows binaries differ between build directories")
        build(Path(scratch, "controller"), headless=True)
    print("PASS Windows PE profiles and repeated player builds. Physical checks pending.")
