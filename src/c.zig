// C headers, translated by build.zig (src/c_raylib.h, src/c_miniaudio.h).
// Track colors are part of the project model, even without the renderer.
const root = @import("root");
pub const desktop = @import("builtin").os.tag == .macos or (@hasDecl(root, "desktop") and root.desktop);
pub const rl = if (!desktop) struct {
    pub const Color = extern struct { r: u8, g: u8, b: u8, a: u8 };
} else @import("raylib_c");
pub const ma = @import("miniaudio_c");

pub fn commandDown() bool {
    if (@import("builtin").os.tag == .linux)
        return rl.IsKeyDown(rl.KEY_LEFT_CONTROL) or rl.IsKeyDown(rl.KEY_RIGHT_CONTROL);
    return rl.IsKeyDown(rl.KEY_LEFT_SUPER) or rl.IsKeyDown(rl.KEY_RIGHT_SUPER);
}
