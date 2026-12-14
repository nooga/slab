//! Draw list + the one renderer (docs/06 §The `Ui` core). Widgets append
//! commands in logical pixels; `Renderer.flush` is the only code that
//! talks to raylib. Solid fills sample the atlas's white texel (raylib's
//! shapes texture is pointed there), so fills, glyphs and sprites all
//! share one texture and one batch.

const std = @import("std");
const c = @import("../c.zig");
const geom = @import("geom.zig");
const style = @import("style.zig");
const atlas_mod = @import("atlas.zig");
const Rect = geom.Rect;
const Color = style.Color;
const Region = atlas_mod.Region;

pub const Cmd = union(enum) {
    rect: struct { r: Rect, c: Color },
    vgrad: struct { r: Rect, top: Color, bot: Color },
    /// A sprite at a (possibly fractional) logical position/size. Fractional
    /// sizes are for display dots, which are sized in device pixels.
    sprite: struct { src: Region, x: f32, y: f32, w: f32, h: f32, tint: Color },
    /// `src` tiled over `r`, anchored to the screen origin (noise).
    tile: struct { src: Region, r: Rect, tint: Color },
    line: struct { x0: f32, y0: f32, x1: f32, y1: f32, c: Color },
    /// A whole non-atlas texture stretched into `r` (logo image).
    texture: struct { tex: c.rl.Texture2D, r: Rect, tint: Color },
    clip_push: Rect,
    clip_pop,
};

pub const DrawList = struct {
    cmds: []Cmd,
    len: usize = 0,
    overflowed: bool = false,

    pub fn push(dl: *DrawList, cmd: Cmd) void {
        if (dl.len == dl.cmds.len) {
            dl.overflowed = true;
            return;
        }
        dl.cmds[dl.len] = cmd;
        dl.len += 1;
    }

    pub fn reset(dl: *DrawList) void {
        dl.len = 0;
        dl.overflowed = false;
    }

    pub fn slice(dl: *const DrawList) []const Cmd {
        return dl.cmds[0..dl.len];
    }
};

/// The same color as raylib's struct (zig 0.17 no longer bit-casts
/// between extern structs).
pub inline fn rl(col: Color) c.rl.Color {
    return .{ .r = col.r, .g = col.g, .b = col.b, .a = col.a };
}

pub inline fn fromRl(col: c.rl.Color) Color {
    return .{ .r = col.r, .g = col.g, .b = col.b, .a = col.a };
}

pub const Renderer = struct {
    tex: c.rl.Texture2D,
    /// UI zoom on top of the display's own DPI scale (1, 2, 3).
    zoom: f32 = 1,
    clip_stack: [16]Rect = undefined,
    clip_depth: usize = 0,
    /// A hardware scissor, once needed, stays valid until its clip pops.
    scissor_depth: usize = 0,
    draw_calls: usize = 0,

    pub fn init(a: *const atlas_mod.Atlas) Renderer {
        const img = c.rl.Image{
            .data = @ptrCast(@constCast(a.bytes().ptr)),
            .width = atlas_mod.SIZE,
            .height = atlas_mod.SIZE,
            .mipmaps = 1,
            .format = c.rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8,
        };
        const tex = c.rl.LoadTextureFromImage(img);
        c.rl.SetTextureFilter(tex, c.rl.TEXTURE_FILTER_POINT);
        c.rl.SetShapesTexture(tex, .{
            .x = @floatFromInt(a.white.x),
            .y = @floatFromInt(a.white.y),
            .width = 1,
            .height = 1,
        });
        return .{ .tex = tex };
    }

    pub fn deinit(r: *Renderer) void {
        c.rl.SetShapesTexture(.{ .id = 0 }, .{});
        c.rl.UnloadTexture(r.tex);
    }

    /// Device pixels per logical pixel (UI zoom × display DPI).
    pub fn deviceScale(r: *const Renderer) f32 {
        return r.zoom * c.rl.GetWindowScaleDPI().x;
    }

    /// Framebuffer units per window point. BeginMode2D replaces the
    /// modelview, so it drops raylib's screenScale. raylib 5.5 on macOS
    /// didn't need it (render size = window points, the viewport stretched
    /// to the retina framebuffer), so this is 1 there. raylib 6.0 sizes the
    /// render in device pixels and scales with screenScale, so a camera
    /// that doesn't carry it draws at half size on a 2x display.
    fn framebufferScale() f32 {
        // 5.x: the render size tracks the framebuffer after the window moves
        // between displays, so the ratio would double-scale there.
        if (comptime c.rl.RAYLIB_VERSION_MAJOR < 6) return 1;
        const sw = c.rl.GetScreenWidth();
        if (sw <= 0) return 1;
        return @as(f32, @floatFromInt(c.rl.GetRenderWidth())) / @as(f32, @floatFromInt(sw));
    }

    pub fn flush(r: *Renderer, lists: []const *const DrawList) void {
        const zoom = r.zoom * framebufferScale();
        const cam = c.rl.Camera2D{ .offset = .{ .x = 0, .y = 0 }, .target = .{ .x = 0, .y = 0 }, .rotation = 0, .zoom = zoom };
        c.rl.BeginMode2D(cam);
        r.clip_depth = 0;
        for (lists) |dl| {
            for (dl.slice()) |cmd| r.exec(cmd);
            while (r.clip_depth > 0) r.popClip();
        }
        c.rl.EndMode2D();
    }

    fn exec(r: *Renderer, original: Cmd) void {
        var cmd = original;
        if (r.clip_depth > r.scissor_depth and cmd != .clip_push and cmd != .clip_pop) {
            const clip = r.clip_stack[r.clip_depth - 1];
            // BeginScissorMode flushes the whole batch. Keep atlas draws
            // together unless an edge needs exact hardware clipping.
            const action = if (r.zoom == @floor(r.zoom)) clipCommand(&cmd, clip) else ClipAction.scissor;
            switch (action) {
                .skip => return,
                .draw => {},
                .scissor => {
                    r.scissor(clip);
                    r.scissor_depth = r.clip_depth;
                },
            }
        }
        switch (cmd) {
            .rect => |q| c.rl.DrawRectangle(q.r.x, q.r.y, q.r.w, q.r.h, rl(q.c)),
            .vgrad => |q| c.rl.DrawRectangleGradientV(q.r.x, q.r.y, q.r.w, q.r.h, rl(q.top), rl(q.bot)),
            .sprite => |q| c.rl.DrawTexturePro(r.tex, srcRect(q.src), .{ .x = q.x, .y = q.y, .width = q.w, .height = q.h }, .{ .x = 0, .y = 0 }, 0, rl(q.tint)),
            .tile => |q| r.tile(q.src, q.r, q.tint),
            .line => |q| c.rl.DrawLineEx(.{ .x = q.x0, .y = q.y0 }, .{ .x = q.x1, .y = q.y1 }, 1.0, rl(q.c)),
            .texture => |q| c.rl.DrawTexturePro(q.tex, .{ .x = 0, .y = 0, .width = @floatFromInt(q.tex.width), .height = @floatFromInt(q.tex.height) }, .{ .x = @floatFromInt(q.r.x), .y = @floatFromInt(q.r.y), .width = @floatFromInt(q.r.w), .height = @floatFromInt(q.r.h) }, .{ .x = 0, .y = 0 }, 0, rl(q.tint)),
            .clip_push => |q| r.pushClip(q),
            .clip_pop => r.popClip(),
        }
    }

    fn srcRect(s: Region) c.rl.Rectangle {
        return .{ .x = @floatFromInt(s.x), .y = @floatFromInt(s.y), .width = @floatFromInt(s.w), .height = @floatFromInt(s.h) };
    }

    fn tile(r: *Renderer, src: Region, dst: Rect, tint: Color) void {
        const tw: i32 = src.w;
        const th: i32 = src.h;
        var y = dst.y - @mod(dst.y, th);
        while (y < dst.bottom()) : (y += th) {
            var x = dst.x - @mod(dst.x, tw);
            while (x < dst.right()) : (x += tw) {
                const cell = Rect.xywh(x, y, tw, th).intersect(dst);
                if (cell.empty()) continue;
                const s = Region{ .x = src.x + @as(u16, @intCast(cell.x - x)), .y = src.y + @as(u16, @intCast(cell.y - y)), .w = @intCast(cell.w), .h = @intCast(cell.h) };
                c.rl.DrawTexturePro(r.tex, srcRect(s), .{ .x = @floatFromInt(cell.x), .y = @floatFromInt(cell.y), .width = @floatFromInt(cell.w), .height = @floatFromInt(cell.h) }, .{ .x = 0, .y = 0 }, 0, rl(tint));
            }
        }
    }

    fn pushClip(r: *Renderer, want: Rect) void {
        const eff = if (r.clip_depth > 0) want.intersect(r.clip_stack[r.clip_depth - 1]) else want;
        if (r.clip_depth < r.clip_stack.len) {
            r.clip_stack[r.clip_depth] = eff;
            r.clip_depth += 1;
        }
    }

    fn popClip(r: *Renderer) void {
        if (r.clip_depth == 0) return;
        r.clip_depth -= 1;
        if (r.clip_depth < r.scissor_depth) {
            c.rl.EndScissorMode();
            // The parent is still on the logical stack. Re-evaluate it
            // at the next draw instead of flushing to restore it here.
            r.scissor_depth = 0;
        }
    }

    fn scissor(r: *Renderer, q: Rect) void {
        // BeginScissorMode takes window points (it applies the DPI scale
        // itself); the camera zoom it doesn't know about.
        const z = r.zoom;
        c.rl.BeginScissorMode(
            @intFromFloat(@as(f32, @floatFromInt(q.x)) * z),
            @intFromFloat(@as(f32, @floatFromInt(q.y)) * z),
            @intFromFloat(@as(f32, @floatFromInt(q.w)) * z),
            @intFromFloat(@as(f32, @floatFromInt(q.h)) * z),
        );
    }
};

const ClipAction = enum { draw, skip, scissor };

/// Crop in logical pixels only where the result is exact. Keep gradients,
/// filtered textures and fractional sprites intact at a clipping edge.
fn clipCommand(cmd: *Cmd, clip: Rect) ClipAction {
    if (clip.empty()) return .skip;
    switch (cmd.*) {
        .rect => |*q| {
            q.r = q.r.intersect(clip);
            return if (q.r.empty()) .skip else .draw;
        },
        .tile => |*q| {
            // Tile coordinates are anchored at the screen origin.
            q.r = q.r.intersect(clip);
            return if (q.r.empty()) .skip else .draw;
        },
        .sprite => |*q| {
            const left: f32 = @floatFromInt(clip.x);
            const top: f32 = @floatFromInt(clip.y);
            const right: f32 = @floatFromInt(clip.right());
            const bottom: f32 = @floatFromInt(clip.bottom());
            if (q.x >= right or q.y >= bottom or q.x + q.w <= left or q.y + q.h <= top) return .skip;
            if (q.x >= left and q.y >= top and q.x + q.w <= right and q.y + q.h <= bottom) return .draw;
            if (q.x != @floor(q.x) or q.y != @floor(q.y) or
                q.w != @as(f32, @floatFromInt(q.src.w)) or q.h != @as(f32, @floatFromInt(q.src.h))) return .scissor;
            const dst = Rect.xywh(@intFromFloat(q.x), @intFromFloat(q.y), q.src.w, q.src.h);
            const part = dst.intersect(clip);
            q.src.x += @intCast(part.x - dst.x);
            q.src.y += @intCast(part.y - dst.y);
            q.src.w = @intCast(part.w);
            q.src.h = @intCast(part.h);
            q.x = @floatFromInt(part.x);
            q.y = @floatFromInt(part.y);
            q.w = @floatFromInt(part.w);
            q.h = @floatFromInt(part.h);
            return .draw;
        },
        .texture => |q| return clipBounds(q.r, clip),
        .vgrad => |q| return clipBounds(q.r, clip),
        .line => |q| {
            // Leave room for the line's half-pixel thickness.
            const left: f32 = @floatFromInt(clip.x);
            const top: f32 = @floatFromInt(clip.y);
            const right: f32 = @floatFromInt(clip.right());
            const bottom: f32 = @floatFromInt(clip.bottom());
            if (@min(q.x0, q.x1) >= left + 0.5 and @max(q.x0, q.x1) <= right - 0.5 and
                @min(q.y0, q.y1) >= top + 0.5 and @max(q.y0, q.y1) <= bottom - 0.5) return .draw;
            return .scissor;
        },
        .clip_push, .clip_pop => unreachable,
    }
}

fn clipBounds(rect: Rect, clip: Rect) ClipAction {
    const part = rect.intersect(clip);
    if (part.empty()) return .skip;
    return if (std.meta.eql(part, rect)) .draw else .scissor;
}

test "logical clipping intersects nested stacks and leaves tile phase anchored" {
    var r = Renderer{ .tex = undefined };
    r.pushClip(Rect.xywh(2, 4, 10, 12));
    r.pushClip(Rect.xywh(6, 2, 20, 6));
    var cmd = Cmd{ .tile = .{ .r = Rect.xywh(0, 0, 15, 20), .src = .{ .w = 8, .h = 8 }, .tint = style.accent } };
    try std.testing.expectEqual(ClipAction.draw, clipCommand(&cmd, r.clip_stack[1]));
    try std.testing.expectEqual(Rect.xywh(6, 4, 6, 4), cmd.tile.r);
    r.popClip();
    try std.testing.expectEqual(Rect.xywh(2, 4, 10, 12), r.clip_stack[r.clip_depth - 1]);
    var fill = Cmd{ .rect = .{ .r = Rect.xywh(12, 4, 3, 5), .c = style.accent } };
    try std.testing.expectEqual(ClipAction.skip, clipCommand(&fill, r.clip_stack[0]));
}

test "clipped glyphs advance their atlas origin by the pixels removed" {
    var cmd = Cmd{ .sprite = .{ .src = .{ .x = 100, .y = 120, .w = 8, .h = 12 }, .x = -2, .y = 3, .w = 8, .h = 12, .tint = style.accent } };
    try std.testing.expectEqual(ClipAction.draw, clipCommand(&cmd, Rect.xywh(0, 5, 5, 7)));
    try std.testing.expectEqual(Region{ .x = 102, .y = 122, .w = 5, .h = 7 }, cmd.sprite.src);
    try std.testing.expectEqual(@as(f32, 0), cmd.sprite.x);
    try std.testing.expectEqual(@as(f32, 5), cmd.sprite.y);
    try std.testing.expectEqual(@as(f32, 5), cmd.sprite.w);
    try std.testing.expectEqual(@as(f32, 7), cmd.sprite.h);
}

test "edge clipping preserves gradient and fractional sprite geometry" {
    const clip = Rect.xywh(2, 2, 4, 4);
    var grad = Cmd{ .vgrad = .{ .r = Rect.xywh(2, 0, 4, 8), .top = style.accent, .bot = style.chassis } };
    try std.testing.expectEqual(ClipAction.scissor, clipCommand(&grad, clip));
    try std.testing.expectEqual(@as(i32, 8), grad.vgrad.r.h);
    var dot = Cmd{ .sprite = .{ .src = .{ .w = 1, .h = 1 }, .x = 1.5, .y = 3, .w = 1, .h = 1, .tint = style.accent } };
    try std.testing.expectEqual(ClipAction.scissor, clipCommand(&dot, clip));
    dot.sprite.x = 2.5;
    try std.testing.expectEqual(ClipAction.draw, clipCommand(&dot, clip));
    try std.testing.expectEqual(ClipAction.skip, clipCommand(&dot, .{}));
}

test "a line's stroke can cross the edge even when its endpoints are inside" {
    const clip = Rect.xywh(0, 0, 10, 10);
    var line = Cmd{ .line = .{ .x0 = 1, .x1 = 9, .y0 = 0.25, .y1 = 0.25, .c = style.accent } };
    try std.testing.expectEqual(ClipAction.scissor, clipCommand(&line, clip));
    line.line.y0 = 1;
    line.line.y1 = 1;
    try std.testing.expectEqual(ClipAction.draw, clipCommand(&line, clip));
}
