#!/usr/bin/env bash
# Build from the repository root on Ubuntu 24.04.
set -euo pipefail
arch=$(uname -m)
case "$arch" in
    x86_64|aarch64) ;;
    *) echo "Unsupported CPU: $arch" >&2; exit 1 ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
(
    cd "$tmp"
    curl -fsSL --retry 3 https://codeload.github.com/raysan5/raylib/tar.gz/refs/tags/6.0 -o raylib.tgz
    echo '2b3ee1e2120c7a0796b33062c7e9a694dd8a8caa56a96319ac8c8ecf54a90d0b  raylib.tgz' | sha256sum -c -
    tar xzf raylib.tgz
    make -C raylib-6.0/src -j2 PLATFORM=PLATFORM_DESKTOP RAYLIB_LIBTYPE=STATIC
    cp raylib-6.0/src/{raylib.h,libraylib.a} .
    cp -L "/usr/lib/$arch-linux-gnu/libX11.so.6" .
)
zig build -Dtarget="$arch-linux-gnu.2.39" -Doptimize=ReleaseFast -Dlinux-raylib="$tmp" --prefix zig-out/linux-native
