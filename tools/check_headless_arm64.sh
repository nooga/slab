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
    test "$(uname -sm)" = "Linux aarch64"
    render "$2"
    exit
fi
vm=${1:?pass the name of a running ARM64 Lima instance}
mkdir -p scratch
work=$(mktemp -d "$PWD/scratch/headless-arm64.XXXXXX")
trap 'rm -rf "$work"' EXIT
zig build headless -Dtarget=aarch64-linux-musl --prefix "$work/linux"
zig build headless --prefix "$work/mac"
render "$work/mac" > "$work/mac.sha"
limactl shell "$vm" sh tools/check_headless_arm64.sh --guest "$work/linux" > "$work/linux.sha"
diff -u "$work/mac.sha" "$work/linux.sha"
cat "$work/mac.sha"
