//! The arpeggiator's card in the machine bay (docs/45): the note slot ahead
//! of the instrument. A title bar (remove, name, power) over two rows of
//! selects and knobs and the 16-step pattern.

const std = @import("std");
const core = @import("core.zig");
const style = @import("style.zig");
const ctl = @import("controls.zig");
const menu = @import("menu.zig");
const arp_mod = @import("../arp.zig");

const Ui = core.Ui;
const Rect = core.Rect;
const Arp = arp_mod.Arp;

pub const TITLE_H: i32 = 20;
pub const W: i32 = 352;
const PAD: i32 = 4;
const LEGEND_H: i32 = 10;

pub const Out = struct {
    /// The × was clicked.
    remove: bool = false,
    /// A setting changed (the project is dirty).
    changed: bool = false,
};

/// Draw the card in `card`; its height is the bay's.
pub fn draw(ui: *Ui, card: Rect, a: *Arp) Out {
    var out = Out{};
    ui.pushId(a);
    defer ui.popId();
    var bar = Rect.xywh(card.x, card.y, card.w, TITLE_H);
    const body = Rect.xywh(card.x, card.y + TITLE_H, card.w, card.h - TITLE_H);

    const del = bar.cutLeft(18);
    if (ctl.button(ui, del, "del", null, .{ .label = "\u{D7}", .flush = true })) out.remove = true;
    menu.tip(ui, del, "Remove the arpeggiator");

    var on = a.on.load(.monotonic) != 0;
    const pwr = bar.cutRight(56);
    if (ctl.button(ui, pwr, "power", &on, .{ .kind = .latch, .label = if (on) "ON" else "BYP", .led = style.led_green, .led_off = style.led_red, .flush = true })) {
        a.on.store(@intFromBool(on), .monotonic);
        out.changed = true;
    }
    menu.tip(ui, pwr, if (on) "Active: click to bypass (notes pass through)" else "Bypassed: click to arpeggiate");

    _ = ctl.button(ui, bar, "name", null, .{ .flush = true, .disabled = true });
    ui.textIn(&ui.fonts.body_bold, Rect.xywh(bar.x + 6, bar.y, bar.w - 8, bar.h - 1), "ARPEGGIATOR", style.text_dim, .left, true);

    var rest = ui.plate(body, .{});
    rest = rest.insetXY(PAD, 4);
    ui.clip(body);
    defer ui.unclip();

    // Row 1: what and when.
    var row = rest.cutTop(LEGEND_H + ctl.displayHeight(false));
    out.changed = selectCell(ui, &row, 92, "ORDER", "mode", &a.mode, &arp_mod.MODE_LABELS, 0) or out.changed;
    out.changed = selectCell(ui, &row, 60, "RATE", "rate", &a.rate, &arp_mod.RATE_LABELS, 0) or out.changed;
    {
        const labels = [_][]const u8{ "1", "2", "3", "4" };
        const oct = a.octaves.load(.monotonic);
        var v: u8 = @intCast(std.math.clamp(oct, 1, arp_mod.OCTAVES_MAX) - 1);
        const cell = row.cutLeft(42);
        legend(ui, cell, "OCT");
        if (ctl.displaySelectEx(ui, selectRect(cell), "oct", &v, &labels, "OCTAVES", .{})) {
            a.octaves.store(@as(u32, v) + 1, .monotonic);
            out.changed = true;
        }
        _ = row.cutLeft(PAD);
    }
    out.changed = selectCell(ui, &row, 72, "VELOCITY", "vel", &a.vel_mode, &arp_mod.VEL_LABELS, 0) or out.changed;
    {
        var latch = a.latch.load(.monotonic) != 0;
        const lr = selectRect(row.cutLeft(56));
        if (ctl.button(ui, lr, "latch", &latch, .{ .kind = .latch, .label = "LATCH", .led = style.accent })) {
            a.latch.store(@intFromBool(latch), .monotonic);
            out.changed = true;
        }
        menu.tip(ui, lr, "Hold the notes after the keys are up; the next keys replace them");
    }

    // Keep length and all pads accessible down to the bay minimum.
    const short = rest.h < 140;
    const knob: ctl.Size = if (short) .s else .m;
    const gap: i32 = if (short) 4 else 8;
    _ = rest.cutTop(gap);
    const cell = ctl.knobCell(knob, !short);
    var knobs = rest.cutTop(cell[1]);
    const cw = @divFloor(knobs.w, 5);
    var buf: [16]u8 = undefined;
    {
        var v = Arp.getF(&a.gate_bits);
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 100}) catch "";
        if (ctl.knob(ui, knobs.cutLeft(cw), "gate", &v, .{ .size = knob, .show_readout = !short, .label = "GATE", .readout = s, .default = 0.6 })) {
            Arp.setF(&a.gate_bits, v);
            out.changed = true;
        }
    }
    {
        var v = Arp.getF(&a.swing_bits) / 0.75;
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 75}) catch "";
        if (ctl.knob(ui, knobs.cutLeft(cw), "swing", &v, .{ .size = knob, .show_readout = !short, .label = "SWING", .readout = s, .default = 0 })) {
            Arp.setF(&a.swing_bits, v * 0.75);
            out.changed = true;
        }
    }
    {
        var v = Arp.getF(&a.accent_bits);
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 100}) catch "";
        if (ctl.knob(ui, knobs.cutLeft(cw), "accent", &v, .{ .size = knob, .show_readout = !short, .label = "ACCENT", .readout = s, .default = 0.5 })) {
            Arp.setF(&a.accent_bits, v);
            out.changed = true;
        }
    }
    {
        var v = Arp.getF(&a.human_bits);
        const s = std.fmt.bufPrint(&buf, "{d:.0}%", .{v * 100}) catch "";
        if (ctl.knob(ui, knobs.cutLeft(cw), "human", &v, .{ .size = knob, .show_readout = !short, .label = "HUMAN", .readout = s, .default = 0 })) {
            Arp.setF(&a.human_bits, v);
            out.changed = true;
        }
    }
    {
        const fixed = a.vel_mode.load(.monotonic) == @backingInt(arp_mod.VelMode.fixed);
        var v = @as(f32, @floatFromInt(a.vel_fixed.load(.monotonic) -| 1)) / 126.0;
        const s = std.fmt.bufPrint(&buf, "{d}", .{a.vel_fixed.load(.monotonic)}) catch "";
        if (ctl.knob(ui, knobs.cutLeft(cw), "fixed", &v, .{ .size = knob, .show_readout = !short, .label = "VEL", .readout = s, .default = 99.0 / 126.0, .disabled = !fixed })) {
            a.vel_fixed.store(@intFromFloat(@round(v * 126) + 1), .monotonic);
            out.changed = true;
        }
    }

    const live = if (on) a.display.load(.monotonic) else 0;
    const cursor = live >> 56;
    const small = &ui.fonts.legend;
    if (rest.h >= 152) {
        _ = rest.cutTop(8);
        const mode: arp_mod.Mode = @fromBackingInt(@intCast(@min(a.mode.load(.monotonic), arp_mod.MODE_LABELS.len - 1)));
        var screen = ui.well(rest.cutTop(48), style.well).inset(4);

        const top = screen.cutTop(16);
        const hint = switch (mode) {
            .up => "Lowest to highest",
            .down => "Highest to lowest",
            .up_down => "Up then down, skip repeated ends",
            .down_up => "Down then up, skip repeated ends",
            .converge => "Outside notes toward the centre",
            .diverge => "Centre notes toward the outside",
            .random => "Pick a random note on each hit",
            .played => "Follow the order you play",
            .chord => "All held notes together, one octave",
        };
        ui.textIn(small, top, hint, style.text, .left, false);
        if (cursor == 0) {
            ui.textIn(small, screen, if (on) "Play notes to see the sequence" else "BYPASS   Notes pass through", style.vfd, .left, false);
        } else {
            const pitches = [_]([]const u8){ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
            ui.textIn(small, screen.cutLeft(40), "OUT >", style.text_dim, .left, false);
            const width = @divFloor(screen.w, 7);
            for (0..7) |i| {
                const v: u8 = @truncate(live >> @intCast((6 - i) * 8));
                const name = switch (v) {
                    0 => "",
                    Arp.rest_mark => "-",
                    Arp.tie_mark => "~",
                    Arp.chord_mark => "CHD",
                    else => std.fmt.bufPrint(&buf, "{s}{d}", .{ pitches[(v - 1) % 12], @as(i32, (v - 1) / 12) - 1 }) catch "",
                };
                ui.textIn(&ui.fonts.body, screen.cutLeft(width), name, if (i == 6) style.vfd_hi else style.vfd, .center, false);
            }
        }
    }
    _ = rest.cutTop(gap);
    const compact = rest.h < 72;
    var header = if (compact) rest.cutTop(24) else rest.cutTop(20);
    const len = std.math.clamp(a.steps.load(.monotonic), 1, arp_mod.MAX_STEPS);
    if (!compact) ui.textIn(small, header.cutLeft(40), "STEPS", style.text_dim, .left, false);
    var vlen: u8 = @intCast(len - 1);
    const lr = header.cutLeft(44);
    if (ctl.displaySelectEx(ui, lr, "len", &vlen, &LEN_LABELS, "STEPS", .{})) {
        a.steps.store(@as(u32, vlen) + 1, .monotonic);
        out.changed = true;
    }
    menu.tip(ui, lr, "Pattern length in steps");
    if (!compact) ui.textIn(small, header, "Click a pad to change the step", style.text_dim, .right, false);
    if (!compact) _ = rest.cutTop(4);
    var pads = if (compact) header else rest.cutTop(48);
    const step_w = @divFloor(pads.w - 12, 16);
    for (0..arp_mod.MAX_STEPS) |i| {
        if (i > 0 and i % 4 == 0) _ = pads.cutLeft(4);
        var r = pads.cutLeft(step_w);
        const inside = i < len;
        const c = a.cell(i);
        const active = cursor == i + 1 and inside;
        if (!compact) {
            const number = r.cutTop(16);
            ui.textIn(small, number, LEN_LABELS[i], if (active) style.accent else if (inside) style.text else style.text_mute, .center, false);
        }
        if (active) ui.rect(Rect.xywh(r.x + 1, r.y, r.w - 2, 3), style.accent);
        _ = r.cutTop(4);
        if (ctl.button(ui, r, i, null, .{ .disabled = !inside, .flush = true }) and inside) {
            a.setCell(i, @fromBackingInt(@intCast(@backingInt(c) +% 1)));
            out.changed = true;
        }
        if (inside) {
            stepIcon(ui, r, c);
            menu.tip(ui, r, switch (c) {
                .rest => "Rest - skip this step",
                .note => "Note - play the next pitch",
                .accent => "Accent - boost velocity with ACCENT",
                .tie => "Tie - extend a note still sounding",
            });
        }
    }
    if (compact or rest.h < 24) return out;
    _ = rest.cutTop(4);
    var key = rest.cutTop(20);
    for (arp_mod.CELL_LABELS, 0..) |label, i| {
        var entry = key.cutLeft(@divFloor(key.w, @as(i32, @intCast(4 - i))));
        stepIcon(ui, entry.cutLeft(20), @fromBackingInt(@intCast(i)));
        ui.textIn(small, entry, label, style.text, .left, false);
    }
    return out;
}

const LEN_LABELS = blk: {
    const names = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16" };
    break :blk names;
};

fn legend(ui: *Ui, cell: Rect, text: []const u8) void {
    ui.textIn(&ui.fonts.legend, Rect.xywh(cell.x, cell.y, cell.w, LEGEND_H), text, style.text_dim, .left, true);
}

fn selectRect(cell: Rect) Rect {
    return Rect.xywh(cell.x, cell.y + LEGEND_H, cell.w, ctl.displayHeight(false));
}

/// A legend over a select of width `w`, cut from the left of `row`.
fn selectCell(ui: *Ui, row: *Rect, w: i32, label: []const u8, key: []const u8, v: *std.atomic.Value(u32), labels: []const []const u8, base: u32) bool {
    const cell = row.cutLeft(w);
    _ = row.cutLeft(PAD);
    legend(ui, cell, label);
    var sel: u8 = @intCast(@min(v.load(.monotonic) -| base, labels.len - 1));
    if (ctl.displaySelectEx(ui, selectRect(cell), key, &sel, labels, label, .{})) {
        v.store(@as(u32, sel) + base, .monotonic);
        return true;
    }
    return false;
}

fn stepIcon(ui: *Ui, r: Rect, c: arp_mod.Cell) void {
    const x = r.x + @divFloor(r.w, 2);
    const y = r.y + @divFloor(r.h, 2);
    switch (c) {
        .rest => ui.rect(Rect.xywh(x - 3, y, 6, 1), style.text_mute),
        .note => ui.rect(Rect.xywh(x - 4, y - 4, 8, 8), style.text),
        .accent => {
            ui.rect(Rect.xywh(x - 4, y - 2, 8, 8), style.accent);
            ui.rect(Rect.xywh(x - 4, y - 6, 8, 2), style.accent);
        },
        .tie => {
            ui.rect(Rect.xywh(x - 6, y - 1, 12, 2), style.mod);
            ui.rect(Rect.xywh(x + 4, y - 4, 2, 8), style.mod);
        },
    }
}
