#!/bin/sh
# One-time provisioning inside a dedicated Ubuntu 24.04 ARM64 Lima guest.
set -eu
test "$(uname -sm)" = "Linux aarch64"
# Ubuntu Ports serves ARM64. Use the main Ubuntu archive for amd64.
case ${1:-aarch64} in
    aarch64) suffix=; set -- ;;
    x86_64)
        grep -qx enabled /proc/sys/fs/binfmt_misc/rosetta
        suffix=-x86_64
        set -- CC=x86_64-linux-gnu-gcc AR=x86_64-linux-gnu-ar 'CUSTOM_CFLAGS=-idirafter /usr/include'
        sources=/etc/apt/sources.list.d/ubuntu.sources
        grep -q '^URIs: .*ports.ubuntu.com/ubuntu-ports' "$sources"
        if ! grep -q '^Architectures:' "$sources"; then
            sudo sed -i '/^Types: deb$/a Architectures: arm64' "$sources"
        fi
        sudo dpkg --add-architecture amd64
        sudo tee /etc/apt/sources.list.d/slab-amd64.sources >/dev/null <<'SOURCES'
Types: deb
Architectures: amd64
URIs: https://archive.ubuntu.com/ubuntu
Suites: noble noble-updates noble-security
Components: main universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
SOURCES
        ;;
    *) echo "Usage: $0 [aarch64|x86_64]" >&2; exit 2 ;;
esac
sudo apt-get update
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    gcc make libc6-dev libgl1-mesa-dev libx11-dev libxcursor-dev libxrandr-dev \
    libxinerama-dev libxi-dev libgl1-mesa-dri xvfb xauth xdotool x11vnc openbox \
    pulseaudio pulseaudio-utils zenity xdg-utils curl python3

if [ -n "$suffix" ]; then
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove --no-install-recommends \
        gcc-x86-64-linux-gnu libc6-dev-amd64-cross libgl1:amd64 libglx-mesa0:amd64 \
        libgl1-mesa-dri:amd64 libx11-6:amd64 libxcursor1:amd64 libxrandr2:amd64 \
        libxinerama1:amd64 libxi6:amd64 libpulse0:amd64 libasound2t64:amd64
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL https://codeload.github.com/raysan5/raylib/tar.gz/refs/tags/6.0 -o raylib.tgz
echo '2b3ee1e2120c7a0796b33062c7e9a694dd8a8caa56a96319ac8c8ecf54a90d0b  raylib.tgz' | sha256sum -c -
tar xzf raylib.tgz
cd raylib-6.0/src
make -j2 PLATFORM=PLATFORM_DESKTOP RAYLIB_LIBTYPE=STATIC "$@"
mkdir -p "$HOME/.local/share/slab-raylib$suffix"
cp raylib.h libraylib.a "$HOME/.local/share/slab-raylib$suffix/"
echo "Restart the guest to start PulseAudio."
