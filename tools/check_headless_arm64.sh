#!/bin/sh
# From the repository root on Apple Silicon, with an ARM64 Lima guest.
set -eu
ulimit -c 0
render() (
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    cp "$1/bin/bench" "$1/bin/slab" "$dir/"
    # Use only the checkout's machines, presets and song packages.
    export HOME="$dir"
    "$dir/bench" ms20 --case=held --no-sheets --out="$dir" >&2
    "$dir/bench" rhodes organ juno2 --case=chord --no-sheets --out="$dir" >&2
    "$dir/bench" verb2 delay2 comp2 --case=burst --no-sheets --out="$dir" >&2
    for song in organ_demo rhodes_demo; do
        "$dir/slab" "songs/$song.slab" --render "$dir/$song.wav" --threads 1 --bits 32f >&2
        "$dir/slab" "songs/$song.slab" --render "$dir/$song-parallel.wav" --threads 4 --bits 32f >&2
        cmp "$dir/$song.wav" "$dir/$song-parallel.wav"
    done
    cd "$dir"
    set -- ms20/held.wav rhodes/chord.wav organ/chord.wav juno2/chord.wav \
        verb2/burst.wav delay2/burst.wav comp2/burst.wav organ_demo.wav rhodes_demo.wav
    for file do test -s "$file"; done
    if [ "$(uname -s)" = Darwin ]; then
        shasum -a 256 "$@"
    else
        sha256sum "$@"
    fi
)

if [ "${1:-}" = --guest ]; then
    test "$(uname -s)" = Linux
    case ${3:-aarch64} in
        aarch64) test "$(uname -m)" = aarch64 ;;
        x86_64) ulimit -s 65536 ;; # Rosetta's default stack is too small for debug builds
        *) exit 2 ;;
    esac
    render "$2"
    exit
fi
vm=${1:?pass a running Lima instance}
arch=${2:-aarch64}
case $arch in aarch64|x86_64) ;; *) echo "Unsupported arch $arch" >&2; exit 2 ;; esac
mkdir -p scratch
work=$(mktemp -d "$PWD/scratch/headless-$arch.XXXXXX")
trap 'rm -rf "$work"' EXIT
zig build headless -Dtarget="$arch-linux-musl" --prefix "$work/linux"
zig build headless --prefix "$work/mac"
render "$work/mac" > "$work/mac.sha"
limactl shell "$vm" sh tools/check_headless_arm64.sh --guest "$work/linux" "$arch" > "$work/linux.sha"
diff -u "$work/mac.sha" "$work/linux.sha"
cat "$work/mac.sha"
