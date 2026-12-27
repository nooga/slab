#!/bin/sh
# On Apple Silicon, start an ARM64 Lima instance with --vm-type=vz --rosetta.
# Cross-compile here and execute the resulting ELF files through guest binfmt.
set -eu
if [ "${1:-}" = --guest ]; then
    ulimit -c 0
    ulimit -s 65536
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    cp "$2/bin/fy-tests" "$dir/"
    cd fy
    "$dir/fy-tests"
    exit
fi
vm=${1:-slab-arm}
mkdir -p scratch
work=$(mktemp -d "$PWD/scratch/fy-x86_64.XXXXXX")
trap 'rm -rf "$work"' EXIT
(cd fy && zig build test-build -Dtarget=x86_64-linux-musl --prefix "$work")
limactl shell "$vm" sh tools/check_linux_x86_64.sh --guest "$work"
tools/check_linux_arm64.sh "$vm" x86_64
tools/check_headless_arm64.sh "$vm" x86_64
