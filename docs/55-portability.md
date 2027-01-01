# 55 — Porting Slab from an Apple Silicon Mac

Linux ARM64 and x86-64 have experimental X11 desktops with live miniaudio
playback and separate static builds for offline work. Both run fy code
generated for their own architecture. The x86-64 build needs SSE4.1,
AVX and FMA3. Windows x86-64 supports offline rendering and an experimental
desktop with the same CPU requirements.

## ReleaseFast packages on GitHub Actions

The **ReleaseFast desktop packages** workflow runs on pushes to
`codex/windows-x86_64` and `master`, pull requests to `master`, and
release tags matching `v*`. It also supports manual dispatch once it
is on the default branch. The workflow has read-only repository access.
It leaves public release assets and the Mac release script unchanged.

Download the artifact for your CPU from the run summary. Extract the
artifact and verify the included SHA-256 checksum against the inner
archive. Unpack that archive and keep its contents together. In a
terminal opened in the extracted folder, run `./slab songs/organ_demo.slab`
on Linux or `.\slab.exe songs/organ_demo.slab` in Windows PowerShell.
Linux builds target glibc 2.39 and need X11 or XWayland, OpenGL and
a working audio backend. Use a writable directory for the demo projects.

Each native package runner tests fy and renders the organ and Rhodes
demos from an extracted package without a display or audio device.
The checks cover format, duration, finite samples and signal in both
channels. The full Slab unit suite runs on Apple Silicon macOS. All
jobs use ReleaseFast. Check UI, live playback and latency on hardware.

## Run the Linux desktop on this Mac

Use Lima, Python 3 and SoX (`brew install sox`) on the Mac. The local
`slab-arm` Lima VM has the guest dependencies below. From the Mac
checkout root, start the VM if stopped, build with Zig 0.17 and run Slab.

```sh
limactl start slab-arm
SLAB_OPTIMIZE=ReleaseFast tools/linux_desktop.sh build
tools/linux_desktop.sh run songs/organ_demo.slab
```

To run the **x86-64 desktop via Rosetta** in the same ARM64 VM,
select the architecture for both build and run. Use the x86-64 setup
below first on a new guest. The two builds live in separate directories.

```sh
export SLAB_ARCH=x86_64
SLAB_OPTIMIZE=ReleaseFast tools/linux_desktop.sh build
tools/linux_desktop.sh test
tools/linux_desktop.sh run songs/organ_demo.slab
```

Use `unset SLAB_ARCH` to return to ARM64. The x86-64 launcher checks
that Rosetta is enabled and verifies the ELF architecture. The test
also checks the running interpreter against Linux's Rosetta registration.
Slab, its JIT, Mesa and the ALSA client are x86-64. The display server,
window manager and PulseAudio services stay native ARM64.

The local VM has six virtual CPUs and 3 GiB RAM. With three CPUs the
organ demo showed repeated audio gaps under load. For x86-64 the launcher
uses one lower-priority llvmpipe worker and a private ALSA configuration.
Slab writes 48 kHz stereo float samples through a named pipe to native
ARM64 `pacat`, which requests 64 ms buffering. The pipe and host playback
add latency. This routing is private to the VM session and disappears
when Slab closes. Native Linux launches use normal device discovery.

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
The Mac build stays in its own prefix. On an Ubuntu desktop with X11
or XWayland and Mesa,
run `zig-out/linux-desktop/bin/slab` for ARM64 or
`zig-out/linux-desktop-x86_64/bin/slab` for x86-64 from the repository root.
Each build targets glibc 2.39 and links raylib
statically. It needs libX11, a working OpenGL driver and a miniaudio
backend at runtime. Zenity handles file panels and GIO handles file actions.

Run `tools/linux_desktop.sh test` to play a short **audible** check.
It opens the organ demo, waits for the framebuffer, starts playback with
Space, clicks Stop, measures both channels of the PulseAudio output monitor
at each stage and closes the window. It fails on 1024 consecutive silent
stereo frames during the sustained chord. It also checks the stream received
on the Mac for signal and clipping. It does not record a microphone
or measure speaker output or end-to-end latency.

### Provision a new VM only

Use a fresh name and set `SLAB_VM` to that name if `slab-arm` exists.
The setup installs packages and builds raylib in the guest.
Run these commands from the Slab checkout on the Mac.

```sh
limactl start --name=slab-arm --tty=false --vm-type=vz \
  --cpus=6 --memory=3 --disk=20 --mount-only="$PWD" \
  --set='.containerd.system = false | .containerd.user = false' template:ubuntu-24.04
limactl shell slab-arm sh tools/setup_linux_desktop.sh
limactl stop slab-arm
limactl start slab-arm
```

For x86-64 on Apple Silicon use `--rosetta` when creating the VM, or
enable it on an existing stopped VZ instance as described below. Run
this once per dedicated Ubuntu 24.04 guest. It enables Ubuntu amd64
packages alongside arm64, installs x86-64 graphics and audio libraries
and builds a separate raylib archive with the cross compiler.

```sh
limactl shell slab-arm sh tools/setup_linux_desktop.sh x86_64
```

The build script copies the Linux raylib 6 header, archive and X11 shared
library into a temporary directory, then invokes Zig on the Mac. Use
`-Dlinux-raylib=<directory>` with `-Dtarget=aarch64-linux-gnu.2.39` or
`-Dtarget=x86_64-linux-gnu.2.39` to supply the matching files directly.

### Current limits

Playback and export use [parallel rendering](07-transport.md#parallel-rendering).
Low-latency scheduling, microphone recording and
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
exporter with configurable render threads. WAV, AIFF and FLAC use the built-in
encoders. MP3, AAC and ALAC are unavailable. The headless build omits live
device I/O. The static binary resolves
the seven libSystem math symbols used by stock fy files against linked
libc. User machines that load arbitrary dynamic libraries need more work.

## Linux x86-64 on Apple Silicon

Cross-compile the static binaries on the Mac. Run them in a Linux guest
with this repository mounted at the same path. The current `slab-arm`
instance has Rosetta enabled. To configure another stopped VZ instance
with Rosetta already installed on macOS, use `limactl edit --rosetta=true NAME`
before starting the instance. The kernel stays ARM64. Linux binfmt sends
x86-64 ELF executables to Apple's translator.

```sh
zig build kernel-probe-build headless -Dtarget=x86_64-linux-musl --prefix zig-out/x86
limactl start slab-arm
tools/check_linux_x86_64.sh slab-arm
```

The check builds and runs fy's unit tests, the two kernel probes and the
machine and song comparisons below. It runs from the checkout root and
removes its temporary binaries, logs and audio. For manual debug renders
use a 64 MiB stack in the guest shell. The default 8 MiB under Rosetta
can overflow while reading a machine description.

```sh
ulimit -s 65536
zig-out/x86/bin/slab songs/organ_demo.slab --render /tmp/organ.wav --threads 1 --bits 32f
```

The x86-64 backend in `fy/src/x86.zig` lowers fy's existing fixed-width
ARM instruction subset at link time. A System V adapter gives each
external call a register file on the stack. Calls within the image share
that frame. External functions follow the C ABI. Local branches use an
offset map because native instructions vary in size. Each entry keeps
its source words for the existing inliner, disassembler and reports.
Only generated x86-64 instructions execute in the render loop. The
backend includes scalar and two-lane double operations and fused
multiply-add. It rejects unsupported CPUs during fy initialization.

This first implementation favors parity over speed. The register file
adds memory traffic and code size. Compiler reports count the input
instructions, so use a native profiler for x86 performance. Native x86-64
hardware timing and real-time scheduling remain unverified.

## Windows x86-64 on Apple Silicon

Cross-compile the console programs on the Mac from the checkout root.

```sh
zig build kernel-probe-build headless -Dtarget=x86_64-windows-gnu --prefix zig-out/win
(cd fy && zig build test-build -Dtarget=x86_64-windows-gnu --prefix ../zig-out/win)
```

With x86-64 Wine on PATH and Rosetta installed, use a dedicated Wine
prefix. The local test used Wine Devel 11.23. Enable AVX reporting for
Rosetta so fy can check CPU features and OS vector state at startup.

```sh
export WINEPREFIX="$HOME/.slab-wine" ROSETTA_ADVERTISE_AVX=1
wine zig-out/win/bin/bench.exe ms20 --case=held --no-sheets --out=scratch/bench
wine zig-out/win/bin/slab.exe songs/organ_demo.slab --render scratch/organ.wav --threads 1 --bits 32f
tools/check_windows_x86_64.sh
```

The check builds Debug executables, runs the Windows fy suite, then
compares ten complete WAV files with macOS using `cmp`. It removes its
temporary builds and WAVs on exit. Wine manages its prefix separately.
Run from the checkout so the executables can find machines, kernels,
presets and songs. Use relative paths with forward slashes. Non-ASCII
asset paths and Windows drive paths still need coverage.

The Win64 adapter assigns the first four arguments by position to
RCX/RDX/R8/R9 or XMM0–3. Calls reserve 32 bytes of shadow space. Typed
bindings and callbacks support up to eight scalar arguments. DLL lookup
uses LoadLibraryA and GetProcAddress. Slab's existing libSystem math
imports resolve from the linked C runtime.

### QEMU on the Mac

On Windows Server 2022 Standard Evaluation with Desktop Experience
under QEMU on Apple Silicon, all 83 Windows fy tests passed on the
0.0.23-based port before the merge of upstream 7b83a13. Debug
builds produced byte-identical WAVs to macOS for the kick probe,
seven machine cases and both full songs listed below. The guest
checked each file with `fc /b` and macOS checked the copies with `cmp`.
These comparisons cover offline output only.

`tools/windows_vm.sh` starts a **provisioned**, offline x86-64 guest.
It expects a BIOS Windows installation named `desktop.qcow2` and an
MBR data disk named `fixtures.img` under `~/.local/share/slab-win64`.
Set `SLAB_WINDOWS_VM` to change this directory. The launcher uses
software emulation with four virtual CPUs and 8192 MiB of RAM.
Override these with `SLAB_VM_CPUS` and `SLAB_VM_RAM`. Use a Windows
edition with a desktop for the UI test. Shut down the guest before
changing either disk from the Mac.

For the comparison, put the four console executables, `machines`,
`kernels`, `songs/organ_demo.slab`, `songs/rhodes_demo.slab` and
`tools/check_windows_vm.cmd` in the same folder on the data disk,
retaining the project subdirectories. Put the ten macOS reference WAVs
under `mac` in that folder, using the paths in the script. Run
`check_windows_vm.cmd` inside Windows. Each run creates a fresh output
directory, compares the full files with `fc /b` and runs the fy tests.
Render times in QEMU include x86 CPU emulation.

### Experimental Windows desktop

Run `tools/windows_desktop.sh` on macOS to build ReleaseFast. The script
downloads and checks raylib 6.0 and uses its OpenGL 1.1 backend for
the Windows software display driver. It enables software pixel formats
in GLFW's legacy WGL path so the VM can use GDI Generic. Set `RAYLIB_ARCHIVE` to reuse a
local source archive. Copy `zig-out/win-desktop/bin/slab.exe` to the
fixture directory as `slab-ui.exe` so the console build stays available.
Copy `splash.png` and `slab.png` alongside it for the startup artwork
and transport logo. The ReleaseFast desktop opened `organ_demo.slab`
on the 1024×768 QEMU display using the null backend. Software rendering
under emulation can take seconds per frame.

### Wine desktop playback on Apple Silicon

With x86-64 Wine on PATH, run from the checkout root after building the
Windows desktop. Use the same dedicated prefix as the console checks.

```sh
export WINEPREFIX="$HOME/.slab-wine" ROSETTA_ADVERTISE_AVX=1
unset SLAB_NULL_AUDIO
wine zig-out/win-desktop/bin/slab.exe songs/organ_demo.slab
```

With upstream 7b83a13 merged, ReleaseFast on Wine 11.23 under Rosetta
used the Apple M1 Pro renderer and played through WASAPI to Core Audio.
The updated Verb panel showed Bloom. Playback broke up with both the
default 256-frame request and `SLAB_AUDIO_BLOCK_FRAMES=1024`. Check
playback and latency on physical Windows hardware before drawing
conclusions about native performance.

For a UI check without a sound device, run the following in cmd.exe.

```bat
set SLAB_NULL_AUDIO=1
slab-ui.exe songs/organ_demo.slab
```

Omit the environment variable for normal miniaudio device discovery.
The null backend is silent. Windows uses [parallel rendering](07-transport.md#parallel-rendering)
with Pro Audio workers during playback. Use `--threads 1` for comparison.
MIDI, pack import, sheet images, Core ML and MP3/AAC/ALAC export are
unavailable. The default content folder is `%USERPROFILE%/Music/Slab`
and settings live at `%APPDATA%/Slab/settings.json`.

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
matched byte for byte in debug builds on Apple Silicon macOS, Linux ARM64
and Linux x86-64 under Rosetta.

| Input | Render |
| --- | --- |
| ms20 | held note |
| rhodes, organ, juno2 | chord |
| verb2, delay2, comp2 | burst |
| organ_demo.slab | 4 tracks, full 76.0 s mix |
| rhodes_demo.slab | 5 tracks, full 71.6 s mix |

Song comparisons use 48 kHz stereo float32 and default tails. Compare
one and four threads on each target, then compare serial output across targets. This checks offline output only. Deadline performance
and device compatibility require separate testing.

## JIT constraints

Linux uses mprotect to switch between RW and RX. Windows reserves the
image with VirtualAlloc, commits pages as code grows, switches protection
with VirtualProtect and calls FlushInstructionCache after publishing
code or patching a branch. Both systems change access process-wide. Only
compile or patch an image while it has no executing callers. Keep published
images immutable. Future live replacement needs separate prepared images
and safe retirement after readers finish.

## Proposed order

1. **ARM64 Linux** — Extend coverage to sample packages, automation,
   stems and external assets. Port Mach worker scheduling and semaphores.
   Verify duplex recording and hotplug, then add ALSA MIDI, diagnostics
   and desktop packaging.
2. **x86-64 Linux** — Expand the machine corpus, measure native performance,
   reduce register spills and verify desktop playback on native hardware.
3. **x86-64 Windows** — Extend path, asset and file dialog coverage.
   Test WASAPI playback, recording and device latency on physical hardware.
   Add render workers, sockets and MIDI.
