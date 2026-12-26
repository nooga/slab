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
    test "$(uname -s)" = Linux
    case ${3:-aarch64} in
        aarch64) test "$(uname -m)" = aarch64 ;;
        x86_64) ulimit -s 65536 ;; # Rosetta's default stack is too small for debug builds
        *) exit 2 ;;
    esac
    check "$2"
    exit
fi

vm=${1:?pass a running Lima instance}
arch=${2:-aarch64}
case $arch in aarch64|x86_64) ;; *) echo "Unsupported arch $arch" >&2; exit 2 ;; esac
mkdir -p scratch
work=$(mktemp -d "$PWD/scratch/linux-$arch.XXXXXX")
trap 'rm -rf "$work"' EXIT
zig build kernel-probe-build -Dtarget="$arch-linux-musl" --prefix "$work/linux"
zig build kernel-probe-build --prefix "$work/mac"

mac=$(check "$work/mac/bin/kernel-probe")
linux=$(limactl shell "$vm" sh tools/check_linux_arm64.sh --guest "$work/linux/bin/kernel-probe" "$arch")
printf 'macOS  %s\nLinux  %s\n' "$mac" "$linux"
test -n "$mac" && test "$mac" = "$linux"
