#!/bin/bash
# From the checkout root on Apple Silicon. See docs/55-portability.md.
set -euo pipefail
vm=${SLAB_VM:-slab-arm}
arch=${SLAB_ARCH:-aarch64}
case $arch in
    aarch64) suffix= ;;
    x86_64) suffix=-x86_64 ;;
    *) echo "Unsupported SLAB_ARCH=$arch" >&2; exit 2 ;;
esac
prefix=zig-out/linux-desktop$suffix
bin=$prefix/bin/slab

case ${1:-help} in
    build)
        mkdir -p scratch
        deps=$(mktemp -d "$PWD/scratch/slab-x11.XXXXXX")
        trap 'rm -rf "$deps"' EXIT
        limactl shell --tty=false "$vm" sh -ec '
            cd "$HOME/.local/share/slab-raylib$1"
            tar chf - raylib.h libraylib.a -C "/usr/lib/$2-linux-gnu" libX11.so.6
        ' sh "$suffix" "$arch" > "$deps/libs.tar"
        tar xf "$deps/libs.tar" -C "$deps"
        zig build -Doptimize="${SLAB_OPTIMIZE:-Debug}" -Dtarget="$arch-linux-gnu.2.39" -Dlinux-raylib="$deps" --prefix "$prefix"
        exit
        ;;
    run|test)
        mode=$1
        shift
        test -x "$bin" || { echo "Run $0 build first" >&2; exit 1; }
        command -v play >/dev/null || { echo "Install SoX on the Mac (brew install sox)" >&2; exit 1; }
        guest() {
            limactl shell --tty=false "$vm" env SLAB_ARCH="$arch" bash "$0" --display "$mode" "$@" </dev/null
        }
        output() {
            play -q --buffer 4096 -t raw -e signed-integer -b 16 -L -r 48000 -c 2 -
        }
        if [ "$mode" = test ]; then
            pcm=$(mktemp)
            trap 'rm -f "$pcm"' EXIT
            guest "$@" | tee "$pcm" | output
            python3 - "$pcm" <<'PYMAC'
import array, sys
pcm = array.array('h', open(sys.argv[1], 'rb').read())
peak = max(map(abs, pcm), default=0)
print('Mac received', len(pcm)//2, 'stereo frames, peak', peak)
if len(pcm) % 2 or peak >= 32767:
    sys.exit('Misaligned or clipped audio stream')
if peak < 100:
    sys.exit('No signal reached the Mac')
PYMAC
        else
            guest "$@" | output
        fi
        exit
        ;;
    --display)
        shift
        # xvfb-run can merge diagnostics into stdout. Keep PCM separate.
        exec 9>&1
        exec xvfb-run -a -s "-screen 0 1600x1000x24 -nolisten tcp" bash "$0" --guest "$@" >&2
        ;;
    --guest) shift ;;
    *) echo "Usage: $0 build | test | run [project.slab]" >&2; exit 2 ;;
esac

exec 3>&9 9>&-
test "$(uname -sm)" = "Linux aarch64"
mode=$1
shift
ulimit -c 0
if [ "$arch" = x86_64 ]; then
    grep -qx enabled /proc/sys/fs/binfmt_misc/rosetta || {
        echo "Enable Rosetta on the Lima VM first" >&2
        exit 1
    }
    ulimit -s 65536
    export LP_NUM_THREADS=1
fi
dir=$(mktemp -d)
cleanup() {
    for pid in ${app:-} ${relay:-} ${stream:-} ${viewer:-} ${wm:-}; do
        kill "$pid" 2>/dev/null || true
    done
    if [ -n "${module:-}" ]; then pactl unload-module "$module" || true; fi
    rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
cp "$bin" "$dir/slab"
# Check ELF e_machine before starting the audio bridge.
machine=$(od -An -tu2 -j18 -N2 "$dir/slab" | tr -d ' ')
case "$arch:$machine" in
    x86_64:62|aarch64:183) ;;
    *) echo "Wrong ELF architecture for $arch" >&2; exit 1 ;;
esac
export LIBGL_ALWAYS_SOFTWARE=1 LP_NUM_THREADS=${LP_NUM_THREADS:-2} SLAB_NO_UPDATE=1
# Give this instance its own clocked PulseAudio sink. Only Slab is
# routed here. No microphone or system mix is sent to the host.
sink=slab_$$
module=$(pactl load-module module-null-sink sink_name="$sink" rate=48000 channels=2 format=s16le)
export PULSE_SINK="$sink" SLAB_AUDIO_BLOCK_FRAMES=${SLAB_AUDIO_BLOCK_FRAMES:-1024}
parec --device="$sink.monitor" --rate=48000 --channels=2 --format=s16le --latency-msec=40 >&3 &
stream=$!
if [ "$arch" = x86_64 ]; then
    # Keep PulseAudio scheduling native in this VM. The x86 ALSA file
    # device writes stereo float PCM to a private FIFO. The ARM64 client
    # drains it at device speed, independently of Rosetta callback jitter.
    mkfifo "$dir/slab.pcm"
    cat > "$dir/asound.conf" <<END
pcm.null { type null }
pcm.!default {
    type file
    slave.pcm "null"
    file "$dir/slab.pcm"
    format "raw"
}
END
    pacat --playback --device="$sink" --format=float32le --rate=48000 --channels=2 --latency-msec=64 <"$dir/slab.pcm" &
    relay=$!
    export ALSA_CONFIG_PATH="$dir/asound.conf"
fi
launch() {
    if [ "$arch" = x86_64 ]; then export PULSE_SERVER="unix:$dir/disabled"; fi
    exec "$dir/slab" "$@"
}
# Lower just Mesa's software renderer priority, leaving the audio thread
# alone. The llvmpipe worker appears after GL initialization.
tune_renderer() {
    [ "$arch" = x86_64 ] || return 0
    local t i
    for i in $(seq 1 90); do
        kill -0 "$app" 2>/dev/null || return 0
        for t in /proc/"$app"/task/*; do
            if grep -q '^llvmpipe-' "$t/comm" 2>/dev/null; then
                renice 10 -p "${t##*/}" >/dev/null || true
                return 0
            fi
        done
        sleep 1
    done
}
openbox >"$dir/wm.log" 2>&1 &
wm=$!

if [ "$mode" = run ]; then
    # Only the private Xvfb display is shared. Lima forwards loopback.
    python3 -c 'import secrets; print(secrets.token_urlsafe(6))' > "$dir/password"
    printf 'Open vnc://127.0.0.1:5918 in Screen Sharing. Session password: '
    cat "$dir/password"
    x11vnc -display "$DISPLAY" -localhost -listen 127.0.0.1 -no6 -rfbport 5918 -forever -noremote \
        -nosel -passwdfile "rm:$dir/password" -quiet >"$dir/vnc.log" 2>&1 &
    viewer=$!
    sleep 1
    kill -0 "$viewer" || { cat "$dir/vnc.log" >&2; exit 1; }
    launch "$@" 3>&- &
    app=$!
    tune_renderer
    wait "$app"
    exit
fi

export SLAB_SHOT="$dir/frame.png" SLAB_SHOT_FRAME=20
launch songs/organ_demo.slab 3>&- >"$dir/slab.log" 2>&1 &
app=$!
tune_renderer
for i in $(seq 1 180); do
    test ! -s "$SLAB_SHOT" || break
    kill -0 "$app" || { tail -50 "$dir/slab.log"; exit 1; }
    sleep 1
done
test -s "$SLAB_SHOT" || { tail -50 "$dir/slab.log"; exit 1; }
if [ "$arch" = x86_64 ]; then
    interpreter=$(awk '$1 == "interpreter" {print $2}' /proc/sys/fs/binfmt_misc/rosetta)
    test "$(readlink "/proc/$app/exe")" = "$interpreter" || {
        echo "Expected Slab to run through Lima Rosetta" >&2
        exit 1
    }
    echo "x86-64 Linux under Rosetta"
fi
grep 'audio backend:' "$dir/slab.log"
window=$(xdotool search --name organ_demo | head -1)
xdotool windowactivate --sync "$window"
xdotool getwindowname "$window"
# Keep a single monitor stream open across the two transport changes.
timeout 100 python3 - "$sink.monitor" "$window" <<'PYTEST' || { tail -30 "$dir/slab.log"; exit 1; }
import array, math, subprocess, sys
source, window = sys.argv[1:]
def key(*args):
    subprocess.run(['xdotool', *args], check=True)

def capture(seconds):
    size = 48000 * 4 * seconds
    data = monitor.stdout.read(size)
    if len(data) != size:
        sys.exit('Monitor stopped early')
    return data

def rms(name):
    samples = array.array('h', capture(5 if name == "playing" else 2))
    levels = [math.sqrt(sum(x*x for x in samples[i::2]) / (len(samples)//2)) for i in range(2)]
    print(name, 'L/R RMS (s16)', *[round(v, 2) for v in levels], flush=True)
    if name == 'playing':
        # The opening organ chord sustains through this entire capture.
        # Report exact digital silence, which average RMS alone can hide.
        run = longest = total = 0
        for l, r in zip(samples[::2], samples[1::2]):
            run = run + 1 if l == r == 0 else 0
            longest = max(longest, run)
            total += int(run > 0)
        print('Longest silent gap during playback (frames)', longest, "total silent frames", total, flush=True)
        if longest >= 1024:
            sys.exit('At least one full 1024-frame block of silence during playback')
    return levels

with subprocess.Popen(['parec', '--device=' + source, '--rate=48000', '--channels=2',
                       '--format=s16le', '--latency-msec=40'], stdout=subprocess.PIPE) as monitor:
    try:
        before = rms('before')
        key('keydown', 'space', 'sleep', '0.25', 'keyup', 'space')
        capture(1)
        playing = rms('playing')
        # Click Stop in the default 1400x860 layout and let the reverb decay.
        key('mousemove', '--window', window, '236', '15', 'sleep', '0.4',
            'mousedown', '1', 'sleep', '0.4', 'mouseup', '1')
        capture(4)
        after = rms('after')
    finally:
        monitor.terminate()
if min(playing) < 100 or max(before + after) > min(playing) / 10:
    sys.exit('Expected Space to start stereo playback and Stop to silence it')
PYTEST
xdotool key alt+F4
for i in $(seq 1 15); do
    kill -0 "$app" 2>/dev/null || break
    sleep 1
done
if kill -0 "$app" 2>/dev/null; then echo 'Window failed to close' >&2; exit 1; fi
wait "$app" || { tail -50 "$dir/slab.log"; exit 1; }
app=
