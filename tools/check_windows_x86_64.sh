#!/bin/sh
# Run from the checkout root with Zig and x86-64 Wine on PATH.
set -eu
command -v wine >/dev/null
export ROSETTA_ADVERTISE_AVX=1
mkdir -p scratch
# Keep paths relative so both macOS and the Windows CRT can open them.
work=$(mktemp -d scratch/windows-x86_64.XXXXXX)
trap 'rm -rf "$work"' EXIT
(cd fy && zig build test-build -Dtarget=x86_64-windows-gnu --prefix "../$work/win")
(cd fy && wine "../$work/win/bin/fy-tests.exe")
zig build kernel-probe-build headless -Dtarget=x86_64-windows-gnu --prefix "$work/win"
zig build kernel-probe-build headless --prefix "$work/mac"

render() (
    dir=$work/$1
    run() {
        tool=$1
        shift
        if [ "$dir" = "$work/win" ]; then
            wine "$dir/bin/$tool.exe" "$@"
        else
            HOME="$PWD/$dir" "$dir/bin/$tool" "$@"
        fi
    }
    run kernel-probe --kernel=kernels/05-drums/kick.fy --word=k-kick-render \
        --case=drum-kick-render --iters=96000 --out="$dir/kick"
    run bench ms20 --case=held --no-sheets --out="$dir"
    run bench rhodes organ juno2 --case=chord --no-sheets --out="$dir"
    run bench verb2 delay2 comp2 --case=burst --no-sheets --out="$dir"
    for song in organ_demo rhodes_demo; do
        run slab "songs/$song.slab" --render "$dir/$song.wav" --threads 1 --bits 32f
        run slab "songs/$song.slab" --render "$dir/$song-parallel.wav" --threads 4 --bits 32f
        cmp "$dir/$song.wav" "$dir/$song-parallel.wav"
    done
)
render mac
render win
for file in kick.wav ms20/held.wav rhodes/chord.wav organ/chord.wav juno2/chord.wav \
    verb2/burst.wav delay2/burst.wav comp2/burst.wav organ_demo.wav rhodes_demo.wav; do
    test -s "$work/mac/$file"
    cmp "$work/mac/$file" "$work/win/$file"
    echo "Identical $file"
done
