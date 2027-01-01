#!/usr/bin/env python3
"""Package a ReleaseFast desktop and test the extracted app outside the checkout."""
import argparse
import array
import filecmp
import hashlib
import math
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile


def check_mix(path, seconds):
    wav = path.read_bytes()
    if (wav[:4] != b"RIFF" or wav[8:16] != b"WAVEfmt " or
            struct.unpack_from("<HHI", wav, 20) != (3, 2, 48000) or
            wav[34:40] != b"\x20\x00data"):
        raise ValueError(f"{path}: expected a stereo 48 kHz float32 WAV")
    size = struct.unpack_from("<I", wav, 40)[0]
    if size % 8 or len(wav) < 44 + size or abs(size / (48000 * 8) - seconds) > 0.1:
        raise ValueError(f"{path}: unexpected render length")
    samples = array.array("f", wav[44:44 + size])
    if not all(map(math.isfinite, samples)):
        raise ValueError(f"{path}: non-finite samples")
    for channel in (samples[::2], samples[1::2]):
        peak = max(map(abs, channel))
        if not 0.01 < peak <= 1:
            raise ValueError(f"{path}: unexpected peak {peak}")
    print(f"{path.name}: {size // 8} stereo frames verified", flush=True)


def package(target, wine):
    windows = target == "windows-x86_64"
    exe = "slab.exe" if windows else "slab"
    build = "win-desktop" if windows else "linux-native"
    version = re.search(r'\.version = "([^"]+)"', Path("build.zig.zon").read_text()).group(1)
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    name = f"slab-{version}-{commit[:8]}-{target}"
    out = Path("zig-out/packages")
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / name
        root.mkdir()
        shutil.copy2(Path("zig-out", build, "bin", exe), root / exe)
        paths = subprocess.check_output([
            "git", "ls-files", "-z", "--", "machines", "kernels", "packs", "demos",
            "songs/organ_demo.slab", "songs/rhodes_demo.slab", "tools/library",
            "tools/extract", "slab.png", "splash.png", "LICENSE", "LICENSES",
            "NOTICE", "COPYING.md",
        ]).decode().split("\0")
        for path in filter(None, paths):
            dest = root / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest)
        run = "slab.exe" if windows else "./slab"
        (root / "README.txt").write_text(
            f"Slab {version} ReleaseFast {target}\nSource: https://github.com/nooga/slab/tree/{commit}\n"
            "Extract the whole folder. Open a terminal in it and run\n"
            f"  {run} songs/organ_demo.slab\n"
            "See NOTICE and COPYING.md for licensing.\n", encoding="utf-8")
        archive = Path(shutil.make_archive(str(out / name), "zip" if windows else "gztar", tmp, name))
        extracted = Path(tmp) / "check"
        shutil.unpack_archive(archive, extracted)
        cwd = extracted / name
        cmd = ["wine", exe] if wine else [str(cwd / exe)]
        for song, seconds in [("organ_demo", 76.0), ("rhodes_demo", 71.6)]:
            for threads in (1, 4):
                output = f"{song}-{threads}.wav"
                subprocess.run([*cmd, f"songs/{song}.slab", "--render", output,
                                "--threads", str(threads), "--bits", "32f"], cwd=cwd, check=True, timeout=600)
                check_mix(cwd / output, seconds)
            if not filecmp.cmp(cwd / f"{song}-1.wav", cwd / f"{song}-4.wav", shallow=False):
                raise ValueError(f"{song}: parallel output differs from serial output")
    with archive.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    Path(str(archive) + ".sha256").write_text(f"{digest}  {archive.name}\n", encoding="ascii")
    print(archive)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=["linux-arm64", "linux-x86_64", "windows-x86_64"])
    parser.add_argument("--wine", action="store_true", help="Run the Windows checks from macOS")
    args = parser.parse_args()
    package(args.target, args.wine)
