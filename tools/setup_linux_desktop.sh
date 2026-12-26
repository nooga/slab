#!/bin/sh
# One-time provisioning inside a dedicated Ubuntu 24.04 ARM64 Lima guest.
set -eu
test "$(uname -sm)" = "Linux aarch64"
sudo apt-get update
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    gcc make libc6-dev libgl1-mesa-dev libx11-dev libxcursor-dev libxrandr-dev \
    libxinerama-dev libxi-dev libgl1-mesa-dri xvfb xauth xdotool x11vnc openbox \
    pulseaudio pulseaudio-utils zenity xdg-utils curl python3

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL https://codeload.github.com/raysan5/raylib/tar.gz/refs/tags/6.0 -o raylib.tgz
echo '2b3ee1e2120c7a0796b33062c7e9a694dd8a8caa56a96319ac8c8ecf54a90d0b  raylib.tgz' | sha256sum -c -
tar xzf raylib.tgz
cd raylib-6.0/src
make -j2 PLATFORM=PLATFORM_DESKTOP RAYLIB_LIBTYPE=STATIC
mkdir -p "$HOME/.local/share/slab-raylib"
cp raylib.h libraylib.a "$HOME/.local/share/slab-raylib/"
echo "Restart the guest to start PulseAudio."
