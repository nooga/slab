#!/bin/sh
# Boot a provisioned BIOS Windows x64 VM on Apple Silicon. See docs/55.
set -eu
cd "${SLAB_WINDOWS_VM:-$HOME/.local/share/slab-win64}"
test -f desktop.qcow2 && test -f fixtures.img || {
    echo 'Expected desktop.qcow2 and fixtures.img in the Windows VM directory' >&2
    exit 1
}
if test -f qemu.pid && kill -0 "$(cat qemu.pid)" 2>/dev/null; then
    echo 'The Windows guest is already running' >&2
    exit 1
fi
umask 077
exec qemu-system-x86_64 -name Slab-Win64 -machine pc \
    -accel tcg,thread=multi,tb-size=512 -cpu max -smp "${SLAB_VM_CPUS:-4}" -m "${SLAB_VM_RAM:-8192}" \
    -nic none -vga std -usb -device usb-tablet -rtc base=localtime \
    -drive file=desktop.qcow2,if=ide,index=0,format=qcow2,discard=unmap \
    -drive file=fixtures.img,if=ide,index=1,format=raw \
    -display cocoa -monitor unix:monitor.sock,server=on,wait=off \
    -serial file:progress.log -pidfile qemu.pid
