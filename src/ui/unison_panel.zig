//! Host unison (docs/08). Top markers show nominal pitch, lower markers
//! show stereo placement. The lines trace the same voice between them.
const std = @import("std");
const c = @import("../c.zig");
const core = @import("core.zig");
const style = @import("style.zig");
const ctl = @import("controls.zig");
const menu = @import("menu.zig");
const machine = @import("../machine.zig");

const Ui = core.Ui;
const Rect = core.Rect;
const Unison = machine.Unison;

pub const State = struct {
    active: bool = false,
    /// The track whose instrument it edits.
    track: usize = 0,
    /// The chip's bottom-right corner: the panel hangs from it.
    x: i32 = 0,
    y: i32 = 0,

    pub fn open(st: *State, track: usize, at: [2]i32) void {
        st.* = .{ .active = true, .track = track, .x = at[0], .y = at[1] };
    }
};

const TITLE_H: i32 = 20;
const MAP_H: i32 = 88;
const PAD: i32 = 8;
const KNOB: ctl.Size = .m;

/// Draw the panel for `u`; true when a setting changed.
pub fn draw(ui: *Ui, screen: Rect, st: *State, u: *Unison) bool {
    if (!st.active) return false;
    if (!menu.active()) ui.unsuppressInput();
    ui.pushId("unison-panel");
    defer ui.popId();

    const poly = !u.mono();
    const cols: i32 = if (poly) 4 else 3;
    const cell = ctl.knobCell(KNOB, true);
    const cw = @max(cell[0], @divFloor(320, cols));
    const w = cols * cw + 2 * PAD;
    const h = TITLE_H + cell[1] + MAP_H + 36 + 2 * PAD;
    var x = st.x - w;
    if (x + w > screen.right() - 4) x = screen.right() - 4 - w;
    if (x < screen.x + 4) x = screen.x + 4;
    var y = st.y;
    if (y + h > screen.bottom() - 4) y = screen.bottom() - 4 - h;
    const r = Rect.xywh(x, y, w, h);

    const in = &ui.in;
    if (in.keyPressed(c.rl.KEY_ESCAPE) or ((in.pressed or in.right_pressed) and !r.contains(in.ix(), in.iy()))) {
        st.active = false;
        return false;
    }

    var body = ui.plate(r, .{ .outline = .all, .chamfer = 3 });
    const head = body.cutTop(TITLE_H - 2);
    _ = ui.engraved(&ui.fonts.body_bold, head.x + 7, head.y + @divFloor(head.h - 16, 2) + 1, "UNISON", style.text);
    ui.rect(Rect.xywh(body.x + 4, body.y, body.w - 8, 1), style.face_lo);
    ui.rect(Rect.xywh(body.x + 4, body.y + 1, body.w - 8, 1), style.face_hi);
    body = body.insetXY(PAD, 4);

    var changed = false;
    const map = body.cutTop(MAP_H);
    _ = body.cutTop(8);
    var stack = u.voices() - 1;
    if (ctl.segmented(ui, body.cutTop(20), "stack", &stack, &.{ "1", "2", "3", "4", "5", "6", "7", "8" })) {
        u.resizeStack(stack + 1);
        changed = true;
    }
    _ = body.cutTop(8);
    var row = body.cutTop(cell[1]);
    var buf: [16]u8 = undefined;

    if (poly) {
        const pool = u.pool.load(.monotonic);
        var v: f32 = @as(f32, @floatFromInt(pool - 1)) / @as(f32, Unison.MAX_POOL - 1);
        const s = std.fmt.bufPrint(&buf, "{d}", .{pool}) catch "";
        const def: f32 = @as(f32, @floatFromInt(u.native - 1)) / @as(f32, Unison.MAX_POOL - 1);
        if (ctl.knob(ui, row.cutLeft(cw), "voices", &v, .{ .size = KNOB, .variant = .stepped, .steps = Unison.MAX_POOL, .label = "POOL", .readout = s, .default = def })) {
            u.setPool(@intFromFloat(@round(v * (Unison.MAX_POOL - 1)) + 1));
            changed = true;
        }
    }
    const off = u.voices() == 1;
    {
        // Square law: fine steps at the few-cent end.
        var v: f32 = @sqrt(u.detune() / Unison.MAX_DETUNE);
        const s = std.fmt.bufPrint(&buf, "{d:.0} CT", .{u.detune()}) catch "";
        if (ctl.knob(ui, row.cutLeft(cw), "detune", &v, .{ .size = KNOB, .label = "DETUNE", .readout = s, .default = @sqrt(Unison.DEF_DETUNE / Unison.MAX_DETUNE), .disabled = off })) {
            u.setDetune(v * v * Unison.MAX_DETUNE);
            changed = true;
        }
    }
    {
        var v: f32 = u.spread();
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 100}) catch "";
        if (ctl.knob(ui, row.cutLeft(cw), "spread", &v, .{ .size = KNOB, .label = "SPREAD", .readout = s, .default = Unison.DEF_SPREAD, .disabled = off })) {
            u.setSpread(v);
            changed = true;
        }
    }
    {
        var v: f32 = u.blend();
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 100}) catch "";
        if (ctl.knob(ui, row.cutLeft(cw), "blend", &v, .{ .size = KNOB, .label = "BLEND", .readout = s, .default = Unison.DEF_BLEND, .disabled = off })) {
            u.setBlend(v);
            changed = true;
        }
    }

    const n = u.voices();
    var lbuf: [64]u8 = undefined;
    const mode = if (u.isWall()) "WALL" else if (!u.isWide() and n > 1) "CLASSIC" else "";
    const line = std.fmt.bufPrint(&lbuf, "{s}   {d} NOTE{s} x {d}   /   {d} VOICES", .{ mode, u.notes(), if (u.notes() == 1) "" else "S", n, u.poolSize() }) catch "";
    ui.textIn(&ui.fonts.legend, head.insetXY(8, 0), line, style.text, .right, false);
    drawMap(ui, map, u);
    return changed;
}

fn drawMap(ui: *Ui, bounds: Rect, u: *const Unison) void {
    var r = ui.well(bounds, style.well).insetXY(8, 4);
    const top = r.cutTop(16);
    const bottom = r.cutBottom(16);
    const font = &ui.fonts.legend;
    ui.textIn(font, top, "-200", style.text_mute, .left, false);
    ui.textIn(font, top, "PITCH  /  CT", style.text_dim, .center, false);
    ui.textIn(font, top, "+200", style.text_mute, .right, false);
    ui.textIn(font, bottom, "L", style.text_dim, .left, false);
    ui.textIn(font, bottom, "PAN", style.text_dim, .center, false);
    ui.textIn(font, bottom, "R", style.text_dim, .right, false);
    const cx = r.x + @divFloor(r.w, 2);
    const span: f64 = @floatFromInt(@divFloor(r.w, 2) - 4);
    const y = r.y + 4;
    const end = r.bottom() - 4;
    ui.rect(Rect.xywh(cx, y, 1, end - y), style.well_hi);
    const n = u.voices();
    for (0..n) |k| {
        const pos = Unison.placement(k, n, u.spread(), u.blend(), u.isWide(), u.isWall());
        const a = cx + @as(i32, @intFromFloat(@round(span * pos.pitch * u.detune() / Unison.MAX_DETUNE)));
        const b = cx + @as(i32, @intFromFloat(@round(span * pos.pan)));
        const col = if (pos.gain == 0) style.well_hi else style.vfd;
        ui.line(@floatFromInt(a), @floatFromInt(y), @floatFromInt(b), @floatFromInt(end), col);
        ui.rect(Rect.xywh(a - 1, y - 3, 3, 6), col);
        const h: i32 = 2 + @as(i32, @intFromFloat(@round(6 * @min(pos.gain, 1))));
        ui.rect(Rect.xywh(b - 2, end + 3 - h, 5, h), col);
    }
}
