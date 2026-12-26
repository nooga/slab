# 55 — Porting Slab from an Apple Silicon Mac

Linux ARM64 has an experimental X11 desktop with live miniaudio playback
and a separate static build for offline work. Both run fy's ARM64 JIT.

## Run the Linux desktop on this Mac

Use Lima, Python 3 and SoX (`brew install sox`) on the Mac. The local
`slab-arm` Lima VM has the guest dependencies below. From the Mac
checkout root, start the VM if stopped, build with Zig 0.17 and run Slab.

```sh
limactl start slab-arm
SLAB_OPTIMIZE=ReleaseFast tools/linux_desktop.sh build
tools/linux_desktop.sh run songs/organ_demo.slab
```

Open `vnc://127.0.0.1:5918` in macOS Screen Sharing and enter the
one-session password printed in the terminal. The viewer connects to an
isolated Xvfb desktop via Lima's localhost forwarding. X11 itself does
not listen on TCP. The launcher gives Slab a dedicated PulseAudio sink and
streams its monitor to SoX on the Mac at 48 kHz stereo. This bypasses
the virtual sound card, which stalled under software rendering load.
Audio runs independently of the viewer. Space toggles transport. Use Control
for shortcuts. Close the Slab window to end the session. Disconnecting
the viewer alone leaves it running. Stop the VM with `limactl stop slab-arm`.

The checkout is mounted read-only. Save As into a writable guest folder
such as `~/Music/Slab/Projects` and keep that VM if you store work in it.
The Mac build stays in its own prefix. On an ARM64 Ubuntu desktop with
X11 or XWayland and Mesa, run `zig-out/linux-desktop/bin/slab` directly
from the repository root. This build targets glibc 2.39 and links raylib
statically. It needs libX11, a working OpenGL driver and a miniaudio
backend at runtime. Zenity handles file panels and GIO handles file actions.

Run `tools/linux_desktop.sh test` to play a short **audible** check.
It opens the organ demo, waits for the framebuffer, starts playback with
Space, clicks Stop, measures both channels of the PulseAudio output monitor
at each stage and closes the window. It also checks the stream received
on the Mac for signal and clipping. It does not record a microphone
or measure speaker output or end-to-end latency.

### Provision a new VM only

Use a fresh name and set `SLAB_VM` to that name if `slab-arm` exists.
The setup installs packages and builds raylib in the guest.
Run these commands from the Slab checkout on the Mac.

```sh
limactl start --name=slab-arm --tty=false --vm-type=vz \
  --cpus=3 --memory=3 --disk=20 --mount-only="$PWD" \
  --set='.containerd.system = false | .containerd.user = false' template:ubuntu-24.04
limactl shell slab-arm sh tools/setup_linux_desktop.sh
limactl stop slab-arm
limactl start slab-arm
```

The build script copies the Linux raylib 6 header, archive and X11 shared
library into a temporary directory, then invokes Zig on the Mac. Use
`-Dlinux-raylib=<directory>` with `-Dtarget=aarch64-linux-gnu.2.39` to
supply these three files directly.

### Current limits

Rendering is serial. Low-latency scheduling, microphone recording and
device switching have not been verified. Linux estimates latency from
the negotiated buffers. The Mac-only system menu, CoreMIDI input, CoreML
extraction, pack importer and crash reporter are unavailable. Use the
in-window file menu. The VM uses software OpenGL, so its frame rate and
device latency are not representative of a native Linux workstation.

## Build and render

From the checkout on the Mac with Zig 0.17, cross-compile static Linux
binaries into a separate prefix to preserve the Mac build.

```sh
zig build headless -Dtarget=aarch64-linux-musl --prefix zig-out/linux
```

On Linux, run from the repository root with the same machines, kernels,
presets and project assets. Use a writable output directory.

```sh
zig-out/linux/bin/bench ms20 --case=held --out=/tmp/slab-bench
zig-out/linux/bin/slab songs/organ_demo.slab --render /tmp/organ.wav --bits 32f
```

The bench writes WAVs and text reports. PNG sheets require the Mac build.
The exporter uses the normal project loader, routing graph and offline
exporter with one render thread. WAV, AIFF and FLAC use the built-in
encoders. MP3, AAC and ALAC are unavailable. The headless build omits live
device I/O. The static binary resolves
the seven libSystem math symbols used by stock fy files against linked
libc. User machines that load arbitrary dynamic libraries need more work.

## Compare with macOS

Start a local ARM64 Lima VM with this checkout mounted at the same
absolute path. From the Mac checkout run the following, substituting
your VM name for `letgo`.

```sh
tools/check_linux_arm64.sh letgo
tools/check_headless_arm64.sh letgo
```

Both scripts build on the Mac and run the Linux binaries in the guest.
The guest needs a POSIX shell and sha256sum. The checkout can be read-only
there. Temporary builds and renders are removed on exit.

The first script checks the standalone kernel probe with vector addition
and a 96,000-frame kick. The second compares SHA-256 digests of the entire
WAV files. It fails on missing, empty or different outputs. These fixtures
matched byte for byte in debug builds on Apple Silicon and Linux ARM64.

| Input | Render |
| --- | --- |
| ms20 | held note |
| rhodes, organ, juno2 | chord |
| verb2, delay2, comp2 | burst |
| organ_demo.slab | 4 tracks, full 76.0 s mix |
| rhodes_demo.slab | 5 tracks, full 71.6 s mix |

Song comparisons use 48 kHz stereo float32 with one render thread and
default tails. This checks offline output only. Deadline performance
and device compatibility require separate testing.

## JIT constraints

Linux uses process-wide mprotect transitions between RW and RX. Only
compile or patch an image while it has no executing callers. Keep published
images immutable. Future live replacement needs separate prepared images
and safe retirement after readers finish.

## Proposed order

1. **ARM64 Linux** — Extend coverage to sample packages, automation,
   stems and external assets. Port Mach worker scheduling and semaphores.
   Verify duplex recording and hotplug, then add ALSA MIDI, diagnostics
   and desktop packaging.
2. **x86-64 Linux** — Keep the Linux host fixed. Cross-compiling Zig alone
   still leaves ARM instructions in generated code. Split lowering from
   the value graph in fy/src/dsp2.zig at Builder.emitWithArgAbi and
   emitLanes. Implement the System V ABI, scalar and packed double
   operations, branches, spills and raw callers. Also port the ordinary
   word compiler, macros, trampolines, relocations and FFI in
   fy/src/main.zig. Start with vector addition, then the kick, then
   compare the full machine corpus. Check FMA support explicitly and
   measure numerical differences before choosing tolerances. Use an x86-64
   Lima guest for correctness and native hardware for timing.
3. **x86-64 Windows** — Reuse the instruction emitter with Win64 calling
   conventions, shadow space and nonvolatile registers. Add VirtualAlloc,
   VirtualProtect and FlushInstructionCache, Windows paths, DLL loading,
   threads, sockets, dialogs, WASAPI and MIDI. Keep the saved format
   stable. Use native GitHub Actions runners for headless tests where
   local VMs fall short. Verify device latency separately on hardware.
