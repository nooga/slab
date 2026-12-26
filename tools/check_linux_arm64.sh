#!/bin/sh
# Run from the Mac checkout. Lima must mount the repo at the same path.
set -eu
# Run the same fixtures in private writable directories (the host mount
# can be read-only). Keep only the WAV digest on stdout.
check() (
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    cp "$1" "$dir/probe"
    ln -s "$PWD/kernels" "$dir/kernels"
    cd "$dir"
    ./probe --iters=1000 >&2
    ./probe --kernel=kernels/05-drums/kick.fy --word=k-kick-render \
        --case=drum-kick-render --iters=96000 --out=scratch/kick >&2
    if [ "$(uname -s)" = Darwin ]; then
        shasum -a 256 scratch/kick.wav
    else
        sha256sum scratch/kick.wav
    fi
)

if [ "${1:-}" = --guest ]; then
    test "$(uname -sm)" = "Linux aarch64"
    check "$2"
    exit
fi

vm=${1:?pass the name of a running ARM64 Lima instance}
mkdir -p scratch
work=$(mktemp -d "$PWD/scratch/linux-arm64.XXXXXX")
trap 'rm -rf "$work"' EXIT
zig build kernel-probe-build -Dtarget=aarch64-linux-musl --prefix "$work/linux"
zig build kernel-probe-build --prefix "$work/mac"

mac=$(check "$work/mac/bin/kernel-probe")
linux=$(limactl shell "$vm" sh tools/check_linux_arm64.sh --guest "$work/linux/bin/kernel-probe")
printf 'macOS  %s\nLinux  %s\n' "$mac" "$linux"
test -n "$mac" && test "$mac" = "$linux"
