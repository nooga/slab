//! Ampstack rig. Only the visible UI evaluates the linear response.
const std = @import("std");
const core = @import("../ui/core.zig");
const Ui = core.Ui;
const Rect = core.Rect;
const s = @import("../ui/style.zig");

fn sq(x: f64) f64 {
    return x * x;
}
fn power(c: [4]f64, w: f64) f64 {
    var re: f64 = c[0];
    var im: f64 = 0;
    for (1..4) |i| {
        const a = w * @as(f64, @floatFromInt(i));
        re += c[i] * @cos(a);
        im += c[i] * @sin(a);
    }
    return sq(re) + sq(im);
}
pub const Response = struct {
    // AmpParams.sb0..sa3 and pres-sh..cb3, captured at a block boundary.
    stack: [7]f64 = @splat(0),
    filters: [23]f64 = @splat(0),

    fn db(self: *const Response, hz: f64, sr: f64, cab: bool) f64 {
        const w = 2 * std.math.pi * hz / sr;
        const a = self.stack;
        var p = power(a[0..4].*, w / 4) / power(.{ 1, a[4], a[5], a[6] }, w / 4);
        const b = &self.filters;
        // Bilinear frequency for the presence shelf and TPT filters.
        const u = @tan(w / 2);
        const g = b[0] / (1 - b[0]);
        p *= (sq(g) + sq(u * (1 + b[1]))) / (sq(g) + sq(u));
        if (cab) {
            for ([_]usize{ 2, 5, 8 }) |i| {
                const k = b[i];
                p *= sq(if (i == 2) sq(u) else sq(k)) / (sq(sq(k) - sq(u)) + sq(2 * b[i + 1] * k * u));
            }
            for ([_]usize{ 11, 15, 19 }) |i| {
                // Simper bell: a2=g*a1, a3=g*a2, m1 adds to damping.
                const k = b[i + 1] / b[i];
                const d = (1 - b[i] - b[i + 2]) / b[i];
                const r = sq(sq(k) - sq(u));
                p *= (r + sq((d + k * b[i + 3]) * u)) / (r + sq(d * u));
            }
        }
        return 10 * @log10(@max(1e-12, p));
    }
};

fn line(ui: *Ui, x: i32, y: i32, x1: i32, y1: i32, col: s.Color) void {
    ui.line(@floatFromInt(x), @floatFromInt(y), @floatFromInt(x1), @floatFromInt(y1), col);
}
fn px(x: f64) i32 {
    return @intFromFloat(@round(x));
}
fn float(x: i32) f64 {
    return @floatFromInt(x);
}
fn label(ui: *Ui, r: Rect, t: []const u8, col: s.Color) void {
    ui.textIn(&ui.fonts.legend, r, t, col, .center, false);
}
fn plot(ui: *Ui, box: Rect, resp: *const Response, sr: f64, cab: bool) void {
    var r = box;
    label(ui, r.cutTop(14), if (cab) "TONE + CAB" else "TONE", s.text_dim);
    const foot = r.cutBottom(14);
    ui.textIn(&ui.fonts.legend, foot, "30", s.text_mute, .left, false);

    ui.textIn(&ui.fonts.legend, foot, "16k", s.text_mute, .right, false);
    const zero = r.y + @divFloor(r.h, 4);
    ui.rect(Rect.xywh(r.x, zero, r.w, 1), s.text_mute.alpha(120));
    for ([_]f64{ 100, 1000, 10000 }) |hz| {
        const x = r.x + px(float(r.w) * @log(hz / 30) / @log(16000.0 / 30.0));
        if (hz == 1000) label(ui, Rect.xywh(x - 12, foot.y, 24, foot.h), "1k", s.text_dim);
        ui.rect(Rect.xywh(x, r.y, 1, r.h), s.text_mute.alpha(70));
    }
    if (sr < 8000 or resp.filters[0] == 0) return;
    var last: i32 = 0;
    var x: i32 = 0;
    while (x < r.w) : (x += 2) {
        const hz = 30 * std.math.pow(f64, 16000.0 / 30.0, float(x) / float(r.w - 1));
        if (hz >= sr * 0.5) break;
        const db = resp.db(hz, sr, cab);
        if (!std.math.isFinite(db)) break;
        const y = r.y + px(float(r.h - 1) * std.math.clamp((12 - db) / 48, 0, 1));
        ui.rect(Rect.xywh(r.x + x, y, 2, r.y + r.h - y), s.vfd.alpha(30));
        if (x > 0) line(ui, r.x + x - 2, last, r.x + x, y, s.vfd);
        last = y;
    }
}
fn ring(ui: *Ui, x: i32, y: i32, r: i32, col: s.Color) void {
    var dx: i32 = 0;
    var dy = r;
    var err = 1 - r;
    while (dx <= dy) : (dx += 1) {
        for ([_]i32{ -1, 1 }) |a| for ([_]i32{ -1, 1 }) |b| {
            ui.rect(Rect.xywh(x + a * dx, y + b * dy, 1, 1), col);
            ui.rect(Rect.xywh(x + a * dy, y + b * dx, 1, 1), col);
        };
        if (err >= 0) {
            dy -= 1;
            err -= 2 * dy;
        }
        err += 2 * dx + 3;
    }
}
fn cabinet(ui: *Ui, box: Rect, cab: usize, level: f64) void {
    var r = box;
    const names = [_][]const u8{ "DIRECT", "1x12", "4x12", "1x15", "8x10", "4x10" };
    label(ui, r.cutBottom(14), names[cab], s.vfd_hi);
    if (cab == 0) {
        label(ui, r, "OFF", s.text_mute);
        return;
    }
    const rows: i32 = if (cab == 4) 4 else if (cab == 2 or cab == 5) 2 else 1;
    const cols: i32 = @min(rows, 2);
    const size = @min(@divFloor(r.w - 4, cols), @divFloor(r.h - 4, rows));
    const x = r.x + @divFloor(r.w - size * cols, 2);
    const y = r.y + @divFloor(r.h - size * rows, 2);
    const frame = Rect.xywh(x - 2, y - 2, size * cols + 4, size * rows + 4);
    ui.rect(frame, s.text_mute);
    ui.rect(frame.inset(1), s.well);
    const h = @divFloor(size, 2);
    var i: i32 = 0;
    while (i < rows * cols) : (i += 1) {
        const cx = x + @mod(i, cols) * size + h;
        const cy = y + @divFloor(i, cols) * size + h;
        ring(ui, cx, cy, h - 1, s.text_dim);
        if (h > 7) ring(ui, cx, cy, h - 4, s.text_mute.alpha(145));
        ring(ui, cx, cy, @max(1, @divFloor(h, 3) + px(level * 2)), s.vfd.alpha(@intCast(115 + px(level * 140))));
    }
}
fn coords(r: Rect, x: i32, y: i32) [2]f32 {
    return .{ @floatCast(std.math.clamp(float(x - r.x) / float(r.w - 1), 0, 1)), @floatCast(std.math.clamp(1 - float(y - r.y) / float(r.h - 1), 0, 1)) };
}
pub fn draw(ui: *Ui, box: Rect, resp: *const Response, sr: f64, env: f64, voice: usize, cab: usize, mic: f32, dist: f32) ?[2]f32 {
    var r = ui.well(box, s.well).insetXY(6, 4);
    if (r.w < 360 or r.h < 52) return null;
    ui.clip(r);
    defer ui.unclip();
    const level = if (std.math.isFinite(env)) std.math.clamp(@sqrt(@max(0, env) * 3), 0, 1) else 0;
    var head = r.cutLeft(76);
    const names = [_][]const u8{ "BASS", "CLEAN", "BRIT", "HIGAIN", "STACK", "PORT" };
    var title = head.cutTop(16);
    const lamp = title.cutLeft(10);
    ui.rect(Rect.xywh(lamp.x + 2, lamp.y + 5, 6, 6), if (resp.filters[0] > 0) s.led_green else s.text_mute);
    label(ui, title, names[voice], s.vfd_hi);
    label(ui, head.cutBottom(14), "DRIVE", s.text_dim);
    for (0..12) |i| {
        const col = if (i >= 10) s.led_red else s.vfd;
        ui.rect(Rect.xywh(head.x + 3 + 6 * @as(i32, @intCast(i)), head.y + 3, 4, head.h - 6), if (px(level * 12) > i) col else col.alpha(38));
    }
    cabinet(ui, r.cutLeft(66), cab, level);
    const pad = r.cutLeft(@divFloor(r.w, 2));
    plot(ui, r.insetXY(6, 0), resp, sr, cab != 0);
    const drag = ui.behavior(ui.id("amp-mic-pad"), pad, false);
    if (cab == 0) {
        label(ui, pad, "CAB BYPASS", s.text_mute);
        return null;
    }
    var area = pad.insetXY(8, 0);
    var buf: [48]u8 = undefined;
    label(ui, area.cutTop(14), std.fmt.bufPrint(&buf, "MIC {d}%   DIST {d}%", .{ px(mic * 100), px(dist * 100) }) catch "", s.vfd_hi);
    const foot = area.cutBottom(14);
    ui.textIn(&ui.fonts.legend, foot, "CENTER", s.text_dim, .left, false);
    ui.textIn(&ui.fonts.legend, foot, "EDGE", s.text_dim, .right, false);
    const field = area.insetXY(6, 5);
    const values = if (drag.held) coords(field, ui.in.ix(), ui.in.iy()) else [2]f32{ mic, dist };
    const x = field.x + px(values[0] * float(field.w - 1));
    const y = field.y + px((1 - values[1]) * float(field.h - 1));
    ui.rect(area, s.vfd.alpha(if (drag.hover or drag.held) 22 else 9));
    for (0..9) |i| for (0..5) |j| {
        ui.rect(Rect.xywh(field.x + @divFloor((field.w - 1) * @as(i32, @intCast(i)), 8), field.y + @divFloor((field.h - 1) * @as(i32, @intCast(j)), 4), 1, 1), s.text_mute);
    };
    const bottom = area.y + area.h - 1;
    line(ui, field.x, bottom, field.x + field.w, bottom, s.text_dim);
    line(ui, x, y, x, bottom, s.vfd.alpha(145));
    ui.rect(Rect.xywh(x - 2, area.y, 4, y - area.y), s.text_mute);
    ui.rect(Rect.xywh(x - 4, y - 4, 9, 7), s.vfd);
    ui.rect(Rect.xywh(x - 4, y, 9, 1), s.well);
    ui.rect(Rect.xywh(x - 3, y + 3, 7, 1), s.vfd_hi);
    return if (drag.held) values else null;
}

test "Ampstack mic pad corners and clamping" {
    const r = Rect.xywh(10, 20, 101, 41);
    try std.testing.expectEqual([2]f32{ 0, 0 }, coords(r, 0, 70));
    try std.testing.expectEqual([2]f32{ 1, 1 }, coords(r, 110, 20));
    try std.testing.expectEqual([2]f32{ 0.5, 0.5 }, coords(r, 60, 40));
}
