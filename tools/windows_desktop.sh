#!/bin/sh
# Build the Windows desktop from the checkout root on macOS or Git Bash.
set -eu
mkdir -p scratch
tmp=$(mktemp -d "$PWD/scratch/slab-win.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
if [ -n "${RAYLIB_ARCHIVE:-}" ]; then
    cp "$RAYLIB_ARCHIVE" "$tmp/raylib.tgz"
else
    curl -fsSL --retry 2 https://codeload.github.com/raysan5/raylib/tar.gz/refs/tags/6.0 -o "$tmp/raylib.tgz"
fi
(
    cd "$tmp"
    if command -v sha256sum >/dev/null; then hash=sha256sum; else hash="shasum -a 256"; fi
    echo '2b3ee1e2120c7a0796b33062c7e9a694dd8a8caa56a96319ac8c8ecf54a90d0b  raylib.tgz' | $hash -c -
    tar xzf raylib.tgz raylib-6.0/src
    cd raylib-6.0/src
    cp raylib.h "$tmp/"
    # GLFW skips software pixel formats on its legacy WGL path. Windows
    # exposes only GDI Generic OpenGL 1.1 on the QEMU VGA adapter.
    wgl=external/glfw/src/wgl_context.c
    sed '/if (!(pfd.dwFlags & PFD_GENERIC_ACCELERATED) &&/,/^            }/d' "$wgl" > "$wgl.tmp"
    grep -q 'if (pfd.iPixelType != PFD_TYPE_RGBA)' "$wgl.tmp"
    mv "$wgl.tmp" "$wgl"
    # Slab owns audio through miniaudio, so leave out raudio.c.
    zig build-lib -target x86_64-windows-gnu -OReleaseFast -lc -Iexternal/glfw/include \
        -DPLATFORM_DESKTOP_GLFW -DGRAPHICS_API_OPENGL_11 -D_CRT_SECURE_NO_WARNINGS \
        -cflags -std=gnu99 -Wno-deprecated-declarations -- \
        rcore.c rglfw.c rshapes.c rtext.c rtextures.c rmodels.c -femit-bin="$tmp/libraylib.a"
)
deps=$tmp
if command -v cygpath >/dev/null; then deps=$(cygpath -m "$tmp"); fi
zig build -Dtarget=x86_64-windows-gnu -Doptimize="${SLAB_OPTIMIZE:-ReleaseFast}" \
    -Dwindows-raylib="$deps" --prefix zig-out/win-desktop
