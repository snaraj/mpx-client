"""Create a new private directory of silent, tagged, synthetic PCM16 WAVs."""
import os
from pathlib import Path
import struct
import sys


def chunk(kind, body):
    return kind + struct.pack("<I", len(body)) + body + bytes(len(body) % 2)


def wave(title, artist, album, channels, seconds):
    rate = 44100
    width = channels * 2
    fmt = struct.pack("<HHIIHH", 1, channels, rate, width * rate, width, 16)
    tags = b"INFO" + b"".join(chunk(key, value.encode("ascii") + b"\0") for key, value in
                              [(b"INAM", title), (b"IART", artist), (b"IPRD", album)])
    return chunk(b"RIFF", b"WAVE" + chunk(b"fmt ", fmt) + chunk(b"LIST", tags)
                 + chunk(b"data", bytes(rate * width * seconds)))


def generate(target):
    target.mkdir(mode=0o700)
    for i, title in enumerate(("Still Water", "Quiet Roads", "Last Light")):
        data = wave(title, "Paper Glass" if i < 2 else "Ridge",
                    "Inlet" if i < 2 else "Wind", i % 2 + 1, 11 + i)
        with (target / ("Field " + str(i + 1) + ".wav")).open("xb") as out:
            out.write(data)


if __name__ == "__main__":
    os.umask(0o077)
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 -IB android/tests/fixtures.py NEW_DIRECTORY")
    dest = Path(sys.argv[1]).resolve()
    if dest.exists() or Path(__file__).resolve().parents[2] in dest.parents:
        sys.exit("Choose a new private directory outside the source tree.")
    generate(dest)
    print("Generated three synthetic silent PCM16 recordings.")
