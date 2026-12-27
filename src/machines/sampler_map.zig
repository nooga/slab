//! Sampler map overrides. The file's zones stay immutable. Published tables
//! have exactly the lifetime of their corresponding asset handoff slots.
const std = @import("std");
const keymap = @import("../keymap.zig");
const Zone = keymap.Zone;
const N = keymap.MAX_ZONES;

pub const Range = struct {
    low: i32,
    high: i32,
    soft: i32,
    hard: i32,
    root: i32,
    fn midi(v: f64) i32 {
        if (!std.math.isFinite(v)) return 0;
        return @intFromFloat(std.math.clamp(@round(v), 0, 127));
    }

    pub fn from(z: Zone) Range {
        return .{
            .low = midi(z.lo_key),
            .high = midi(z.hi_key),
            .soft = midi(z.lo_vel),
            .hard = midi(z.hi_vel),
            .root = if (z.root < 0) -1 else midi(z.root),
        };
    }

    pub fn apply(r: Range, z: *Zone) void {
        const base = from(z.*);
        z.lo_key = @floatFromInt(r.low);
        z.hi_key = @floatFromInt(r.high);
        z.lo_vel = @floatFromInt(r.soft);
        z.hi_vel = @floatFromInt(r.hard);
        // Keep the cents baked into a tuned SFZ pitch_keycenter.
        if (r.root != base.root) {
            const cents = if (r.root > 0 and z.root >= 0 and std.math.isFinite(z.root)) z.root - @round(z.root) else 0;
            z.root = @as(f64, @floatFromInt(r.root)) + cents;
        }
    }

    pub fn parse(v: std.json.Value) ?Range {
        if (v != .array or v.array.items.len != 5) return null;
        var a: [5]i32 = undefined;
        for (v.array.items, 0..) |x, i| {
            if (x != .integer or x.integer > 127 or x.integer < (if (i == 4) @as(i64, -1) else 0)) return null;
            a[i] = @intCast(x.integer);
        }
        if (a[0] > a[1] or a[2] > a[3]) return null;
        return .{ .low = a[0], .high = a[1], .soft = a[2], .hard = a[3], .root = a[4] };
    }
};

pub const Edits = [N]?Range;
pub const empty: Edits = @splat(null);
pub const Tables = struct {
    slots: [3][N]Zone,
    pub fn prepare(self: *Tables, slot: usize, km: *const keymap.Keymap, edits: *const Edits) usize {
        const dst = &self.slots[slot];
        @memcpy(dst, km.zones[0..N]);
        for (dst[0..km.count], 0..) |*z, i| if (edits[i]) |r| r.apply(z);
        return @intFromPtr(dst);
    }
};

// A name may represent several layers and round robins. Preserve the
// occurrence within that name when a derived copy is added or removed.
pub fn remap(edits: *const Edits, old: *const keymap.Keymap, new: *const keymap.Keymap) Edits {
    var out = empty;
    for (old.names, 0..) |nm, i| {
        const r = edits[i] orelse continue;
        var nth: usize = 0;
        for (old.names[0..i]) |p| if (std.mem.eql(u8, p.slice(), nm.slice())) {
            nth += 1;
        };
        for (new.names, 0..) |p, j| {
            if (!std.mem.eql(u8, p.slice(), nm.slice())) continue;
            if (nth == 0) {
                out[j] = r;
                break;
            }
            nth -= 1;
        }
    }
    return out;
}

// The map uses half-open cell edges for drawing and inclusive MIDI
// endpoints for editing. A stack of alternating takes moves together.
const timeline = @import("../ui/timeline.zig");
const core = @import("../ui/core.zig");
const style = @import("../ui/style.zig");
const ctl = @import("../ui/controls.zig");
const c = @import("../c.zig");
const Rect = core.Rect;
const Ui = core.Ui;

fn note(buf: []u8, k: i32) []const u8 {
    if (k < 0) return "AUTO";
    const names = [_]([]const u8){ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[@intCast(@mod(k, 12))], @divFloor(k, 12) - 1 }) catch "";
}

const Field = enum { low, high, soft, hard, root, move, select };
fn changed(r: Range, field: Field, dx: i32, dy: i32) Range {
    var a = r;
    switch (field) {
        .low => a.low = std.math.clamp(r.low + dx, 0, r.high),
        .high => a.high = std.math.clamp(r.high + dx, r.low, 127),
        .soft => a.soft = std.math.clamp(r.soft + dy, 0, r.hard),
        .hard => a.hard = std.math.clamp(r.hard + dy, r.soft, 127),
        .root => a.root = std.math.clamp(r.root + dx, -1, 127),
        .move => {
            const x = std.math.clamp(dx, -r.low, 127 - r.high);
            a.low += x;
            a.high += x;
            if (r.root >= 0) a.root = std.math.clamp(r.root + x, 0, 127);
        },
        .select => {},
    }
    return a;
}
fn linked(a: Zone, b: Zone) bool {
    return a.rr_len > 1 and a.rr_len == b.rr_len and a.trigger == b.trigger and std.meta.eql(Range.from(a), Range.from(b));
}
fn assign(km: *const keymap.Keymap, edits: *Edits, i: usize, r: Range) bool {
    // A shared split stays contiguous. Stop at the next layer rather
    // than collapsing it. Match against the map before changing any RR.
    const old = edits[i] orelse Range.from(km.zones[i]);
    var next = r;
    const same_keys = old.low == r.low and old.high == r.high;
    var dirty = false;
    if (same_keys and (old.soft != r.soft or old.hard != r.hard)) {
        for (km.zones[0..km.count], 0..) |z, j| {
            const a = edits[j] orelse Range.from(z);
            if (a.low != old.low or a.high != old.high or z.trigger != km.zones[i].trigger) continue;
            if (a.hard + 1 == old.soft) next.soft = @max(next.soft, a.soft + 1);
            if (a.soft == old.hard + 1) next.hard = @min(next.hard, a.hard - 1);
        }
        for (km.zones[0..km.count], 0..) |z, j| {
            const base = Range.from(z);
            const a = edits[j] orelse base;
            if (a.low != old.low or a.high != old.high or z.trigger != km.zones[i].trigger) continue;
            var neighbor = a;
            if (a.hard + 1 == old.soft) neighbor.hard = next.soft - 1;
            if (a.soft == old.hard + 1) neighbor.soft = next.hard + 1;
            if (!std.meta.eql(a, neighbor)) {
                edits[j] = if (std.meta.eql(base, neighbor)) null else neighbor;
                dirty = true;
            }
        }
    }
    for (km.zones[0..km.count], 0..) |z, j| {
        if (i != j and !linked(km.zones[i], z)) continue;
        const orig = Range.from(z);
        if (std.meta.eql(edits[j] orelse orig, next)) continue;
        edits[j] = if (std.meta.eql(orig, next)) null else next;
        dirty = true;
    }
    return dirty;
}

pub const Editor = struct {
    fitted: bool = false,
    // Preserve sub-key motion between trackpad events.
    exact_keys: f32 = 128,
    exact_left: f32 = 0,
    left: i32 = 0,
    keys: i32 = 128,
    anchor: Range = undefined,
    x0: i32 = 0,
    y0: i32 = 0,
    field: Field = .select,
    stack: bool = false,
    members: std.StaticBitSet(N) = .empty,

    // Snapshot membership at press time so dragging across a neighbour
    // can't pick up more samples along the way.
    fn beginMove(e: *Editor, km: *const keymap.Keymap, edits: *const Edits) void {
        e.members = .empty;
        for (km.zones[0..km.count], 0..) |z, j| {
            const a = edits[j] orelse Range.from(z);
            if (a.low == e.anchor.low and a.high == e.anchor.high) e.members.set(j);
        }
    }

    fn moveStack(e: *Editor, km: *const keymap.Keymap, edits: *Edits, target: Range) bool {
        var dirty = false;
        var it = e.members.iterator(.{});
        while (it.next()) |j| {
            const base = Range.from(km.zones[j]);
            const a = edits[j] orelse base;
            if (a.low == target.low) continue;
            var moved = changed(a, .move, target.low - a.low, 0);
            if (base.root >= 0 and a.root == std.math.clamp(base.root + a.low - base.low, 0, 127))
                moved.root = std.math.clamp(base.root + target.low - base.low, 0, 127);
            edits[j] = if (std.meta.eql(base, moved)) null else moved;
            dirty = true;
        }
        return dirty;
    }

    fn x(e: Editor, r: Rect, k: i32) i32 {
        return r.x + @divFloor((k - e.left) * r.w, e.keys);
    }
    fn y(r: Rect, v: i32) i32 {
        return r.bottom() - @divFloor(v * r.h, 128);
    }
    fn bounds(e: Editor, r: Rect, z: Range) Rect {
        const l = e.x(r, z.low);
        const t = y(r, z.hard + 1);
        return Rect.xywh(l, t, @max(1, e.x(r, z.high + 1) - l), @max(1, y(r, z.soft) - t));
    }
    fn fit(e: *Editor, km: *const keymap.Keymap, edits: *const Edits) void {
        var lo: i32 = 127;
        var hi: i32 = 0;
        for (km.zones[0..km.count], 0..) |z, i| {
            const a = edits[i] orelse Range.from(z);
            lo = @min(lo, a.low);
            hi = @max(hi, a.high);
        }
        e.keys = std.math.clamp(hi - lo + 5, 12, 128);
        e.left = std.math.clamp(@divFloor(hi + lo + 1 - e.keys, 2), 0, 128 - e.keys);
        e.exact_left = @floatFromInt(e.left);
        e.exact_keys = @floatFromInt(e.keys);
    }

    fn navigate(e: *Editor, anchor: f32, factor: f32, pan: f32) void {
        const keys = std.math.clamp(e.exact_keys / factor, 8, 128);
        e.exact_left = std.math.clamp(e.exact_left + anchor * (e.exact_keys - keys) + pan * keys, 0, 128 - keys);
        e.exact_keys = keys;
        e.keys = @intFromFloat(@round(keys));
        e.left = std.math.clamp(@as(i32, @intFromFloat(@round(e.exact_left))), 0, 128 - e.keys);
    }

    pub fn draw(e: *Editor, ui: *Ui, area: Rect, km: *const keymap.Keymap, edits: *Edits, sel: *usize, flashes: []const f32) bool {
        var grid = ui.well(area, style.well);
        if (grid.h < 48 or grid.w < 260 or sel.* >= km.count) return false;
        if (!e.fitted) {
            e.fit(km, edits);
            e.fitted = true;
        }
        var bar = grid.cutBottom(20);
        const axis = grid.cutLeft(24);
        const piano = grid.cutBottom(15);
        const mx = ui.in.ix();
        const my = ui.in.iy();
        const over = grid.contains(mx, my) or piano.contains(mx, my);
        if (over and !ui.in.down) {
            if (e.exact_keys < 128 or timeline.pinch != 0) ui.sample_pan = true;
            const width_px: f32 = @floatFromInt(grid.w);
            const anchor = @as(f32, @floatFromInt(mx - grid.x)) / width_px;
            e.navigate(anchor, timeline.pinchFactor(), timeline.panPixels(ui.in.wheel_x, ui.in.wheel_y) / width_px);
        }
        var buf: [48]u8 = undefined;
        const font = &ui.fonts.legend;
        for ([_]i32{ 127, 64, 0 }) |v| {
            const py = std.math.clamp(y(grid, v) - 6, grid.y, grid.bottom() - 12);
            ui.textIn(font, Rect.xywh(axis.x, py, axis.w - 3, 12), std.fmt.bufPrint(&buf, "{d}", .{v}) catch "", style.text_dim, .right, false);
        }
        const orig = Range.from(km.zones[sel.*]);
        const r = edits[sel.*] orelse orig;
        var dirty = false;
        if (ctl.button(ui, bar.cutRight(38), "map-fit", null, .{ .label = "FIT", .flush = true })) e.fit(km, edits);
        if (ctl.button(ui, bar.cutRight(20), "map-plus", null, .{ .label = "+", .flush = true })) e.navigate(0.5, 1.5, 0);
        if (ctl.button(ui, bar.cutRight(20), "map-minus", null, .{ .label = "-", .flush = true })) e.navigate(0.5, 1.0 / 1.5, 0);
        if (ctl.button(ui, bar.cutRight(48), "map-reset", null, .{ .label = "RESET", .flush = true, .touch_name = "RESTORE LAYER" })) dirty = assign(km, edits, sel.*, orig);
        const width = @divFloor(bar.w, 5);
        for ([_]Field{ .low, .high, .soft, .hard, .root }, [_][]const u8{ "LO", "HI", "V.LO", "V.HI", "ROOT" }, [_]i32{ r.low, r.high, r.soft, r.hard, r.root }, 0..) |field, label, val, i| {
            const cell = bar.cutLeft(width);
            const id = ui.id(.{ "map-field", i });
            const b = ui.behavior(id, cell, false);
            const hot = ui.isHot(id) or b.held;
            if (b.pressed) {
                e.anchor = r;
                e.y0 = my;
            }
            if (b.held) {
                const delta = @divTrunc(e.y0 - my, 2);
                dirty = assign(km, edits, sel.*, changed(e.anchor, field, delta, delta)) or dirty;
            }
            if (hot) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 2);
            ui.rect(cell.insetXY(1, 1), if (hot) style.mod.alpha(54) else style.well_hi);
            var nb: [8]u8 = undefined;
            const value = if (i == 2 or i == 3) std.fmt.bufPrint(&nb, "{d}", .{val}) catch "" else note(&nb, val);
            ui.textIn(font, cell, std.fmt.bufPrint(&buf, "{s} {s}", .{ label, value }) catch "", if (hot) style.vfd else style.text, .center, false);
        }
        var k = e.left;
        while (k < e.left + e.keys) : (k += 1) {
            const x0 = e.x(grid, k);
            const w = e.x(grid, k + 1) - x0;
            const black = switch (@mod(k, 12)) {
                1, 3, 6, 8, 10 => true,
                else => false,
            };
            const key = Rect.xywh(x0, piano.y, w - 1, piano.h - 1);
            ui.rect(key, if (k == r.root) style.vfd else if (black) style.well_hi else style.text_dim);
            if (@mod(k, 12) == 0) {
                ui.rect(Rect.xywh(x0, grid.y, 1, grid.h), style.text_mute.alpha(100));
                if (w >= 14) ui.textIn(font, key, note(&buf, k), style.well, .center, false);
            }
        }
        // Octave captions are drawn last so adjacent keys cannot cover them.
        if (grid.w < 15 * e.keys) {
            k = e.left;
            while (k < e.left + e.keys) : (k += 1) {
                const x0 = e.x(grid, k);
                if (@mod(k, 12) != 0 or x0 + 15 > piano.right()) continue;
                const tag = Rect.xywh(x0, piano.y, 15, piano.h - 1);
                ui.rect(tag, if (k == r.root) style.vfd else style.text_dim);
                ui.textIn(font, tag, note(&buf, k), style.well, .center, false);
            }
        }
        ui.clip(grid);
        var hit: ?usize = null;
        for (km.zones[0..km.count], 0..) |z, i| {
            const a = edits[i] orelse Range.from(z);
            const cell = e.bounds(grid, a);
            if (cell.contains(mx, my) and (hit == null or i == sel.*)) hit = i;
            if (a.high < e.left or a.low >= e.left + e.keys) continue;
            if (z.rr_pos == 0) {
                const body = Rect.xywh(cell.x, cell.y, @max(1, cell.w - 1), @max(1, cell.h - 1));
                ui.rect(body, style.mod.alpha(if (z.trigger > 0) 35 else if (a.soft >= 64) 95 else 53));
                ui.rect(Rect.xywh(body.x, body.y, body.w, 1), style.mod.alpha(180));
                if (body.w >= 45 and body.h >= 14) ui.textIn(font, body.insetXY(3, 0), km.names[i].slice(), style.text_dim, .left, false);
            }
            if (flashes[i] > 0.05) ui.rect(cell, style.play.alpha(@intFromFloat(flashes[i] * 190)));
        }
        // The voice resolves overlapping attack regions in file order.
        // Mark that intersection so an obscured layer is visible.
        for (km.zones[0..km.count], 0..) |z, i| {
            const current = km.zones[sel.*];
            if (i == sel.* or current.trigger != z.trigger or linked(current, z)) continue;
            const a = edits[i] orelse Range.from(z);
            const l = @max(r.low, a.low);
            const h = @min(r.high, a.high);
            const soft = @max(r.soft, a.soft);
            const hard = @min(r.hard, a.hard);
            if (l > h or soft > hard) continue;
            const overlap = e.bounds(grid, .{ .low = l, .high = h, .soft = soft, .hard = hard, .root = -1 });
            ui.rect(overlap, style.vfd.alpha(90));
            ui.rect(Rect.xywh(overlap.x, overlap.y, overlap.w, 2), style.vfd_hi);
        }
        const box = e.bounds(grid, r);
        ui.rect(box, style.vfd.alpha(64));
        for ([_]i32{ box.x, box.right() - 1 }) |px| ui.rect(Rect.xywh(px, box.y, 1, box.h), style.vfd);
        for ([_]i32{ box.y, box.bottom() - 1 }) |py| ui.rect(Rect.xywh(box.x, py, box.w, 1), style.vfd);
        if (box.w >= 10 and box.h >= 8) {
            for ([_]i32{ box.y, box.bottom() - 3 }) |py| ui.rect(Rect.xywh(box.x + @divFloor(box.w - 6, 2), py, 6, 3), style.vfd_hi);
        }
        ui.unclip();
        const id = ui.id("map-grid");
        const b = ui.behavior(id, Rect.xywh(grid.x, grid.y, grid.w, grid.h + piano.h), false);
        const field: Field = if (piano.contains(mx, my)) .root else if (!box.contains(mx, my)) .select else if (my - box.y < 3) .hard else if (box.bottom() - my <= 3) .soft else if (box.w >= 7 and mx - box.x < 3) .low else if (box.w >= 7 and box.right() - mx <= 3) .high else .move;
        if (b.pressed) {
            e.field = field;
            if (field == .select) if (hit) |i| {
                sel.* = i;
            };
            e.anchor = edits[sel.*] orelse Range.from(km.zones[sel.*]);
            e.stack = ui.in.shift and field == .move;
            if (e.stack) e.beginMove(km, edits);
            e.x0 = mx;
            e.y0 = my;
        }
        if (b.held and e.field != .select) {
            const dx = @divTrunc((mx - e.x0) * e.keys, grid.w);
            const dy = @divTrunc((e.y0 - my) * 128, grid.h);
            var next = changed(e.anchor, e.field, dx, dy);
            if (e.field == .root) next.root = std.math.clamp(e.left + @divFloor((mx - grid.x) * e.keys, grid.w), 0, 127);
            if (e.stack) {
                dirty = e.moveStack(km, edits, next) or dirty;
            } else dirty = assign(km, edits, sel.*, next) or dirty;
        }
        if (ui.isHot(id) or b.held) {
            const mode = if (b.held) e.field else field;
            ui.requestCursor(switch (mode) {
                .low, .high => c.rl.MOUSE_CURSOR_RESIZE_EW,
                .soft, .hard => c.rl.MOUSE_CURSOR_RESIZE_NS,
                else => c.rl.MOUSE_CURSOR_POINTING_HAND,
            }, 2);
            ui.setTouch("SAMPLE MAP", switch (mode) {
                .root => "SET ROOT",
                .low, .high => "KEY RANGE",
                .soft, .hard => "VELOCITY",
                .move => if (ui.in.shift) "MOVE STACK" else "MOVE LAYER",
                .select => "SELECT LAYER",
            });
        }
        return dirty;
    }
};

test "sampler mapping links round robins and keeps a velocity split contiguous" {
    const expect = std.testing.expect;
    var zones = [_]Zone{
        .{ .lo_key = 60, .hi_key = 60, .hi_vel = 63, .rr_len = 2, .root = 59.86 },
        .{ .lo_key = 60, .hi_key = 60, .hi_vel = 63, .rr_len = 2, .rr_pos = 1, .root = 59.86 },
        .{ .lo_key = 60, .hi_key = 60, .lo_vel = 64, .rr_len = 2 },
        .{ .lo_key = 60, .hi_key = 60, .lo_vel = 64, .rr_len = 2, .rr_pos = 1 },
        .{ .lo_key = 60, .hi_key = 60, .lo_vel = 64, .trigger = 1 },
    };
    const km = keymap.Keymap{ .zones = &zones, .count = zones.len };
    var edits = empty;
    const base = Range.from(zones[0]);
    try expect(assign(&km, &edits, 1, changed(base, .hard, 0, 20)));
    try expect(edits[0].?.hard == 83 and edits[1].?.hard == 83);
    try expect(edits[2].?.soft == 84 and edits[3].?.soft == 84);
    try expect(edits[4] == null);
    var voice = zones[0];
    edits[0].?.apply(&voice);
    try expect(voice.root == 59.86);
    try expect(assign(&km, &edits, 0, changed(base, .hard, 0, 99)));
    try expect(edits[0].?.hard == 126 and edits[3].?.soft == 127);
    try expect(assign(&km, &edits, 0, base));
    try expect(std.meta.eql(edits, empty));
    var editor = Editor{ .anchor = base };
    editor.beginMove(&km, &edits);
    try expect(editor.moveStack(&km, &edits, changed(base, .move, 12, 0)));
    for (edits[0..zones.len]) |r| try expect(r.?.low == 72);
    try expect(editor.moveStack(&km, &edits, base));
    try expect(std.meta.eql(edits, empty));
}
test "sampler mapping fits a kit and clamps whole-layer moves" {
    var zones = [_]Zone{ .{ .lo_key = 36, .hi_key = 36, .root = 36 }, .{ .lo_key = 49, .hi_key = 49, .root = 49 } };
    var editor = Editor{};
    editor.fit(&.{ .zones = &zones, .count = 2 }, &empty);
    try std.testing.expect(editor.keys == 18 and editor.left == 34);
    const r = changed(Range.from(zones[0]), .move, -88, 0);
    try std.testing.expect(r.low == 0 and r.high == 0 and r.root == 0);
}

test "sampler map pinch anchors pitch, pan preserves zoom and accumulates small steps" {
    var e = Editor{};
    e.navigate(0.75, 2, 0);
    try std.testing.expectEqual(@as(i32, 64), e.keys);
    try std.testing.expectEqual(@as(i32, 48), e.left);
    for (0..10) |_| e.navigate(0, 1, 0.002);
    try std.testing.expectEqual(@as(i32, 49), e.left);
    try std.testing.expectEqual(@as(i32, 64), e.keys);
    e.navigate(0.5, 0.5, 0);
    try std.testing.expectEqual(@as(i32, 0), e.left);
}
