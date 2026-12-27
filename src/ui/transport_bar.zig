//! Workbench transport bar on the new Ui (docs/06 §Packing: a toolbar of
//! flush tiles). Replaces the legacy top_bar.zig.
//!
//!   [file ▾][■][▶][●][▾][⟲][-][● 124.0][+][TAP][ 1.1.1][ 4/4][-][1/16][+][     ][SLAB]
//!
//! Menus (file, input device, meter denominator) and tooltips still go
//! through the legacy widgets until menus move onto the new core.

const std = @import("std");
const c = @import("../c.zig");
const core = @import("core.zig");
const style = @import("style.zig");
const ctl = @import("controls.zig");
const pane = @import("pane_input.zig");
const menu = @import("menu.zig");
const bridge = @import("bridge.zig");
const snap_mod = @import("snap.zig");
const Transport = @import("../transport.zig").Transport;
const audio_mod = @import("../audio.zig");
const meter_mod = @import("../meter.zig");
const musical_keys = @import("musical_keys.zig");
const midi_map = @import("../midi_map.zig");
const click_mod = @import("../click.zig");

const Ui = core.Ui;
const Rect = core.Rect;

pub const HEIGHT: i32 = 32;

pub const Result = struct {
    open_project: bool = false,
    save_project: bool = false,
    save_project_as: bool = false,
    new_project: bool = false,
    clean_up_project: bool = false,
    render_audio: bool = false,
    record_toggle: bool = false,
    /// Index into `input_names` the user picked from the input-device menu.
    input_pick: ?usize = null,
    /// A buffer size picked from the same menu, frames.
    buffer_pick: ?u32 = null,
    /// New master fader gain (linear, 0..MASTER_MAX_GAIN).
    master_volume: ?f32 = null,
    /// KILL: stop and silence everything.
    panic: bool = false,
    /// AUTO: arm/disarm automation recording.
    auto_arm_toggle: bool = false,
    /// BROWSE: show or hide the library browser (⌘⌥B).
    toggle_browser: bool = false,
    /// The logo was clicked: open About.
    about: bool = false,
    /// The logo was clicked while an update waits: open the update card.
    update: bool = false,
    /// The metronome was switched or its level moved (save the setting).
    click_changed: bool = false,
};

pub const Args = struct {
    transport: *Transport,
    meter_state: *meter_mod.MeterState,
    edit_snap: *snap_mod.Setting,
    project_path: []const u8,
    project_path_chosen: bool,
    dirty: bool,
    recording: bool,
    can_record: bool,
    input_names: []const [*:0]const u8,
    current_input_idx: ?usize,
    /// The buffer asked for, and the one the device runs (frames at 48 kHz).
    buffer_frames: u32 = 256,
    period_frames: u32 = 256,
    /// Master bus peak (linear, L/R) for the output meter.
    master_peak: [2]f32 = .{ 0, 0 },
    /// Master fader gain (linear).
    master_volume: f32 = 1,
    /// Automation recording armed (docs/22 §Manual changes).
    auto_arm: bool = false,
    /// How late the master output is, samples (docs/07 §PDC).
    pdc_latency: u32 = 0,
    /// DSP load, render time over the callback budget: smoothed, and the
    /// worst callback since the last frame.
    cpu_load: f32 = 0,
    /// Each render thread's load since the last frame (Engine.takeThreadLoad).
    thread_load: []const f32 = &.{},
    cpu_peak: f32 = 0,
    /// The library browser is showing.
    browser_visible: bool = false,
    /// Where the song ends (the END marker, else the last clip), in beats.
    song_end_beats: f64 = 0,
    /// The metronome the CLICK tile drives.
    click: *click_mod.Click,
    /// The version of an update waiting ("0.0.20"): the logo offers it.
    update: ?[]const u8 = null,
};

/// The position readout shows minutes and seconds instead of bar.beat.sub
/// (a click on it switches).
var show_time = false;

/// "m:ss", "h:mm:ss" from an hour; with `tenths`, "m:ss.t".
pub fn formatTime(buf: []u8, seconds: f64, tenths: bool) []const u8 {
    const total = if (seconds > 0) seconds else 0;
    if (tenths) {
        const t: u64 = @intFromFloat(total * 10);
        const s = t / 10;
        return std.fmt.bufPrint(buf, "{d}:{d:0>2}.{d}", .{ s / 60, s % 60, t % 10 }) catch "?";
    }
    const s: u64 = @intFromFloat(@round(total));
    if (s >= 3600) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "?";
}

const FILE_MENU_KEY: u64 = 0x5346494c45; // "SFILE"
const INPUT_MENU_KEY: u64 = 0x494e505544_4556; // "INPUDEV"
const DENOM_MENU_KEY: u64 = 0x44_45_4e_4f_4d_4d_4e_55; // "DENOMMNU"

const DENOM_ITEMS = [_]menu.Item{
    .{ .label = "/1", .id = 1 },
    .{ .label = "/2", .id = 2 },
    .{ .label = "/3", .id = 3 },
    .{ .label = "/4", .id = 4 },
    .{ .label = "/6", .id = 6 },
    .{ .label = "/8", .id = 8 },
    .{ .label = "/12", .id = 12 },
    .{ .label = "/16", .id = 16 },
    .{ .label = "/32", .id = 32 },
};

pub fn draw(ui: *Ui, r: Rect, a: Args) Result {
    ui.pushId("transport");
    defer ui.popId();
    var res = Result{};
    var bar = r;
    const t = a.transport;
    const map = a.meter_state.liveMap();

    // Room is shared out by priority. The essentials always stay; what is
    // left goes, in turn, to the master meter's minimum, the song length,
    // the KEYS and LEARN chips (with what they open into), the stats, and
    // last the master meter's full width.
    const file_w = fileTileW(ui, a);
    const essential = file_w + ESSENTIAL_W;
    const logo_w = logoW(bar.h);
    var spare = bar.w - essential - logo_w;
    const master_min = spare >= MASTER_MIN_W;
    if (master_min) spare -= MASTER_MIN_W;
    const show_len = spare >= LEN_W;
    if (show_len) spare -= LEN_W;
    const chips_w = keysW() + midiW();
    const show_chips = spare >= chips_w;
    if (show_chips) spare -= chips_w;
    const show_stats = master_min and spare >= STATS_W;
    if (show_stats) spare -= STATS_W;
    const master_w: i32 = if (master_min) MASTER_MIN_W + @min(spare, MASTER_W - MASTER_MIN_W) else 0;

    if (logoTile(ui, bar.cutRight(logo_w), a.update)) {
        if (a.update != null) res.update = true else res.about = true;
    }
    if (master_w > 0) masterTile(ui, bar.cutRight(master_w), a, &res);
    if (show_stats) statsTile(ui, bar.cutRight(STATS_W), a);

    fileTile(ui, bar.cutLeft(file_w), a, &res);
    const browse_r = bar.cutLeft(64);
    var browse_on = a.browser_visible;
    if (ctl.button(ui, browse_r, "browse", &browse_on, .{ .kind = .latch, .label = "BROWSE", .led = style.led_amber, .flush = true })) res.toggle_browser = true;
    menu.tip(ui, browse_r, "Browser (\u{2318}\u{2325}B)");

    // Transport.
    // STOP stops; pressed again while stopped it returns to the loop's
    // start, or the song's with the loop off.
    var playing = t.isPlaying();
    const stop_r = bar.cutLeft(36);
    var stop_on = false;
    if (ctl.button(ui, stop_r, "stop", &stop_on, .{ .glyph = .square6, .glyph_on = style.text, .flush = true })) {
        if (t.isPlaying()) t.stop() else if (t.loopEnabled()) t.seekToBeats(t.loopStartBeats()) else t.rewind();
    }
    menu.tip(ui, stop_r, if (playing) "Stop  Space" else if (t.loopEnabled()) "Stop again: to the loop start" else "Stop again: to the start");
    const play_r = bar.cutLeft(36);
    if (ctl.button(ui, play_r, "play", &playing, .{ .glyph = .tri_right, .glyph_on = style.play, .flush = true })) t.play();
    menu.tip(ui, play_r, "Play  Space");
    var rec_on = a.recording;
    const rec_r = bar.cutLeft(36);
    if (ctl.button(ui, rec_r, "rec", &rec_on, .{ .glyph = .round7, .glyph_on = style.rec, .flush = true, .disabled = !a.can_record })) res.record_toggle = true;
    menu.tip(ui, rec_r, if (!a.can_record) "Record (no input device)" else if (a.recording) "Stop recording" else "Record  (arm a track first)");
    inputTile(ui, bar.cutLeft(16), a, &res);
    var loop_on = t.loopEnabled();
    const loop_r = bar.cutLeft(36);
    if (ctl.button(ui, loop_r, "loop", &loop_on, .{ .label = "LOOP", .lit = style.accent, .flush = true })) t.toggleLoop();
    menu.tip(ui, loop_r, "Loop on/off");

    // Tempo: [LED 124.0 ▴▾]  TAP
    const bpm_r = bar.cutLeft(124);
    bpmTile(ui, bpm_r, t, map);
    const bpm_step = ctl.glassSteps(ui, bpm_r, "bpm-step");
    if (bpm_step != 0) t.setBpm(@round(t.bpm()) + @as(f32, @floatFromInt(bpm_step)));
    const tap_r = bar.cutLeft(48);
    if (ctl.button(ui, tap_r, "tap", null, .{ .label = "TAP", .flush = true })) handleTap(t, ui.in.time);
    menu.tip(ui, tap_r, "Tap tempo");

    // Position and meter.
    var pbuf: [32]u8 = undefined;
    const pos = map.beatToBarPos(t.beats());
    const sub = pos.tick / (meter_mod.PPQN / 4) + 1;
    const pos_s = if (show_time)
        formatTime(&pbuf, t.map().secondsAt(t.beats()), true)
    else
        std.fmt.bufPrint(&pbuf, "{d}.{d}.{d}", .{ pos.bar + 1, pos.beat + 1, sub }) catch "?";
    const pos_r = bar.cutLeft(120);
    const pos_id = ui.id("pos");
    const pos_b = ui.behavior(pos_id, pos_r, false);
    if (pos_b.clicked) show_time = !show_time;
    ctl.display(ui, pos_r, pos_s, .{ .align_ = .right, .large = true, .flush = true, .color = if (ui.active == pos_id) style.vfd_hi else style.vfd });
    menu.tip(ui, pos_r, if (show_time) "Position  minutes:seconds. Click for bar.beat.sub" else "Position  bar.beat.sub. Click for minutes:seconds");
    // The song's length, tempo changes included.
    var lbuf: [24]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    const len_s = std.fmt.bufPrint(&lbuf, "/ {s}", .{formatTime(&tbuf, t.map().secondsAt(a.song_end_beats), false)}) catch "?";
    if (show_len) {
        const len_r = bar.cutLeft(LEN_W);
        ctl.display(ui, len_r, len_s, .{ .align_ = .right, .large = true, .flush = true, .color = style.vfd.mix(style.well, 0.15) });
        menu.tip(ui, len_r, "Song length: to the END marker, else the last clip");
    }
    meterTile(ui, bar.cutLeft(76), a.meter_state, pos.bar);
    clickTile(ui, bar.cutLeft(CLICK_W), a.click, &res);

    // Snap: a select, finer upward.
    const snap_r = bar.cutLeft(92);
    var snap: u8 = @intFromEnum(a.edit_snap.*);
    if (ctl.displaySelectEx(ui, snap_r, "snap", &snap, &SNAP_LABELS, "SNAP", .{ .large = true, .flush = true })) a.edit_snap.* = @enumFromInt(snap);
    menu.tip(ui, snap_r, std.mem.span(a.edit_snap.tooltip()));

    if (show_chips) {
        keysTile(ui, &bar);
        midiTile(ui, &bar);
    }

    // Blank plate between.
    _ = ui.plate(bar, .{});
    return res;
}

const SNAP_LABELS = blk: {
    const names = @typeInfo(snap_mod.Setting).@"enum".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, 0..) |name, i| out[i] = std.mem.span(@field(snap_mod.Setting, name).label());
    break :blk out;
};

// ── Tiles ────────────────────────────────────────────────────────────

/// MIDI learn (docs/44): LEARN arms the next controller or pad; the select
/// says what it binds. PG is the page of controls the knobs drive.
fn midiTile(ui: *Ui, bar: *Rect) void {
    ui.pushId("midi");
    defer ui.popId();
    const on_r = bar.cutLeft(52);
    var on = midi_map.learn_armed;
    if (ctl.button(ui, on_r, "learn", &on, .{ .kind = .latch, .label = "LEARN", .led = style.accent, .flush = true })) midi_map.learn_armed = on;
    menu.tip(ui, on_r, "MIDI learn: pick what to bind, then move a knob or hit a pad. A control: touch it with the mouse first");
    if (!midi_map.learn_armed) return;
    const pick_r = bar.cutLeft(100);
    _ = ctl.displaySelectEx(ui, pick_r, "pick", &midi_map.learn_pick, &midi_map.LEARN_LABELS, "BIND", .{ .flush = true, .dim = !midi_map.learn_armed });
    menu.tip(ui, pick_r, "What LEARN binds: the control last touched, a transport action, or a knob slot");
    var pb: [8]u8 = undefined;
    const pg_r = bar.cutLeft(48);
    ctl.display(ui, pg_r, std.fmt.bufPrint(&pb, "PG {d}", .{midi_map.page + 1}) catch "PG", .{ .align_ = .center, .flush = true });
    menu.tip(ui, pg_r, "The page of controls the eight knobs drive (pads: PAGE -, PAGE +)");
}

/// Musical typing (docs/40): KEYS on/off, the layout, the base octave, the
/// velocity, and CHORD's chord type.
fn keysTile(ui: *Ui, bar: *Rect) void {
    ui.pushId("keys");
    defer ui.popId();
    const on_r = bar.cutLeft(52);
    var on = musical_keys.enabled;
    if (ctl.button(ui, on_r, "on", &on, .{ .kind = .latch, .label = "KEYS", .led = style.accent, .flush = true })) musical_keys.setEnabled(on);
    menu.tip(ui, on_r, "Musical typing: the computer keyboard plays the selected track; REC records it");
    if (!musical_keys.enabled) return;
    const dim = false;

    const lay_r = bar.cutLeft(76);
    var lay: u8 = @intFromEnum(musical_keys.layout);
    if (ctl.displaySelectEx(ui, lay_r, "layout", &lay, &musical_keys.LAYOUT_LABELS, "KEYS", .{ .flush = true, .dim = dim })) musical_keys.layout = @enumFromInt(lay);
    menu.tip(ui, lay_r, switch (musical_keys.layout) {
        .piano => "PIANO: A W S E D F T G Y H U J K = C to C; Z X octave, C V velocity",
        .grid => "GRID: four rows in fourths (in key with a scale); - = octave, [ ] velocity",
        .chord => "CHORD: Z row chords, A and Q rows melody, 1-6 chord type; - = octave, [ ] velocity",
    });

    const oct_r = bar.cutLeft(52);
    var obuf: [8]u8 = undefined;
    // A spare cell on the right for the steps.
    var sbuf: [10]u8 = undefined;
    const oct_s = std.fmt.bufPrint(&sbuf, "{s} ", .{musical_keys.octaveName(&obuf)}) catch "";
    ctl.display(ui, oct_r, oct_s, .{ .align_ = .right, .flush = true, .color = if (dim) style.text_mute else style.vfd });
    const step = ctl.glassSteps(ui, oct_r, "oct-step");
    if (step != 0) musical_keys.stepOctave(step);
    menu.tip(ui, oct_r, "Octave of the keys' lowest C");

    const vel_r = bar.cutLeft(44);
    const wid = ui.id("vel");
    const b = ui.behavior(wid, vel_r, false);
    if (b.double) {
        musical_keys.velocity = 100;
    } else if (b.held) {
        const v = @as(f32, @floatFromInt(musical_keys.velocity)) - ui.in.dy * ui.renderer.zoom * 0.5;
        musical_keys.velocity = @intFromFloat(std.math.clamp(@round(v), 1, 127));
    }
    if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    var vbuf: [8]u8 = undefined;
    const vel_s = std.fmt.bufPrint(&vbuf, "V{d}", .{musical_keys.velocity}) catch "";
    ctl.display(ui, vel_r, vel_s, .{ .align_ = .right, .flush = true, .color = if (dim) style.text_mute else if (ui.active == wid) style.vfd_hi else style.vfd });
    menu.tip(ui, vel_r, "Velocity of the keys' notes: drag, double-click 100");

    if (musical_keys.layout == .chord) {
        const ct_r = bar.cutLeft(64);
        var ct: u8 = @intFromEnum(musical_keys.chord_type);
        if (ctl.displaySelectEx(ui, ct_r, "chord", &ct, &musical_keys.CHORD_LABELS, "CHORD", .{ .flush = true, .dim = dim })) musical_keys.chord_type = @enumFromInt(ct);
        menu.tip(ui, ct_r, "Chord the Z row plays, in key (keys 1-6)");
    }
}

const MASTER_W: i32 = 400;
const MASTER_MIN_W: i32 = 220;
const VOL_W: i32 = 96;
const KILL_W: i32 = 44;
/// Master fader range (linear), as on the master track header.
pub const MASTER_MAX_GAIN: f32 = 1.25;

/// Master section: KILL, the master fader, and the output meter (a
/// horizontal stereo bargraph pair around a shared dB scale, clip LEDs
/// that reset on click).
fn masterTile(ui: *Ui, r: Rect, a: Args, res: *Result) void {
    ui.pushId("master");
    defer ui.popId();
    var row = r;
    const kill_r = row.cutLeft(KILL_W);
    if (ctl.button(ui, kill_r, "kill", null, .{ .label = "KILL", .flush = true })) res.panic = true;
    menu.tip(ui, kill_r, "Kill all sound: stop, and reset every machine (hung notes, tails)");

    var vol = ui.plate(row.cutLeft(VOL_W), .{});
    ui.textIn(&ui.fonts.legend, vol.cutLeft(24), "VOL", style.text_dim, .center, true);
    _ = vol.cutRight(4);
    const vol_r = vol.center(vol.w, 14);
    var v = std.math.clamp(a.master_volume / MASTER_MAX_GAIN, 0, 1);
    if (ctl.slider(ui, vol_r, "vol", &v, .{ .kind = .mini, .horizontal = true, .show_readout = false, .ticks = 0, .default = 1 / MASTER_MAX_GAIN })) {
        res.master_volume = v * MASTER_MAX_GAIN;
    }
    var tbuf: [40]u8 = undefined;
    const db = 20 * std.math.log10(@max(a.master_volume, 1e-4));
    menu.tip(ui, vol_r, std.fmt.bufPrint(&tbuf, "Master volume {d:.1} dB (double-click: 0 dB)", .{db}) catch "Master volume");

    var body = ui.plate(row, .{});
    ui.textIn(&ui.fonts.legend, body.cutLeft(30), "OUT", style.text_dim, .center, true);
    _ = body.cutRight(4);
    ctl.meterStereo(ui, body, "meter", a.master_peak, a.master_peak, .{ .horizontal = true });
    menu.tip(ui, row, "Master output (peak, dBFS)");
}

const STATS_W: i32 = 112;
var peak_hold: f32 = 0;
/// The thread lamps, smoothed so they glow rather than flicker.
var lamp_shown: [8]f32 = @splat(0);
var cpu_shown: f32 = 0;
var cpu_at: f64 = -1;
var peak_at: f64 = 0;

/// Engine stats, two small rows: delay compensation and DSP load.
fn statsTile(ui: *Ui, r: Rect, a: Args) void {
    const sr = a.transport.sample_rate;
    const ms = @as(f32, @floatFromInt(a.pdc_latency)) * 1000 / @as(f32, @floatFromInt(@max(sr, 1)));
    var pbuf: [16]u8 = undefined;
    var cbuf: [16]u8 = undefined;
    // The number changes twice a second, so it can be read.
    if (ui.in.time - cpu_at >= 0.5 or ui.in.time < cpu_at) {
        cpu_shown = a.cpu_load;
        cpu_at = ui.in.time;
    }
    const cpu = @round(@min(cpu_shown, 9.99) * 100);
    const rows = [_][]const u8{
        std.fmt.bufPrint(&pbuf, "PDC {d:.1}ms", .{ms}) catch "PDC ?",
        std.fmt.bufPrint(&cbuf, "CPU {d:.0}%", .{cpu}) catch "CPU ?",
    };
    // The worst callback, held a second so a spike is seen.
    if (a.cpu_peak >= peak_hold or ui.in.time - peak_at > 1.0) {
        peak_hold = a.cpu_peak;
        peak_at = ui.in.time;
    }
    const hot = peak_hold >= 0.9;
    const n = @min(a.thread_load.len, lamp_shown.len);
    for (lamp_shown[0..n], a.thread_load[0..n]) |*s, v| s.* += (v - s.*) * 0.2;
    ctl.displayLines(ui, r, &rows, .{ .align_ = .left, .flush = true, .color = if (hot) style.rec else style.vfd, .lamps = lamp_shown[0..n] });
    var tbuf: [240]u8 = undefined;
    var w = std.Io.Writer.fixed(&tbuf);
    w.print("Delay compensation {d} smp ({d:.1} ms). DSP load {d:.0}%, peak {d:.0}% of the audio budget.", .{ a.pdc_latency, ms, cpu, @round(@min(peak_hold, 9.99) * 100) }) catch {};
    if (n > 0) {
        w.print(" Threads (a lamp each, the audio thread first):", .{}) catch {};
        for (lamp_shown[0..n]) |v| w.print(" {d:.0}%", .{@round(@min(v, 9.99) * 100)}) catch {};
    }
    menu.tip(ui, r, w.buffered());
}

fn fileLabel(buf: []u8, path: []const u8, chosen: bool, dirty: bool) []const u8 {
    if (!chosen) return if (dirty) "*Untitled" else "Untitled";
    const base = std.fs.path.basename(path);
    return std.fmt.bufPrint(buf, "{s}{s}", .{ if (dirty) "*" else "", base }) catch base;
}

fn fileTileW(ui: *const Ui, a: Args) i32 {
    var buf: [80]u8 = undefined;
    const name = fileLabel(&buf, a.project_path, a.project_path_chosen, a.dirty);
    return @max(96, ui.fonts.body.measure(name) + 36);
}

/// Project name as a dropdown tile: opens the (legacy) file menu.
fn fileTile(ui: *Ui, r: Rect, a: Args, res: *Result) void {
    var buf: [80]u8 = undefined;
    const name = fileLabel(&buf, a.project_path, a.project_path_chosen, a.dirty);
    const open = menu.isOpen(FILE_MENU_KEY);
    var shown = open;
    if (ctl.button(ui, r, "file", &shown, .{ .flush = true }) and !open) {
        menu.openBelow(FILE_MENU_KEY, r);
    }
    const inner = r.insetXY(8, 0);
    ui.textIn(&ui.fonts.body, inner, name, if (a.dirty) style.accent else style.text, .left, true);
    ctl.led(ui, inner.right() - 7, r.y + @divFloor(r.h - 4, 2), .tri_down, .off, style.text_dim);
    menu.tip(ui, r, "Project file");
    const items = [_]menu.Item{
        .{ .label = "New Project", .command = .file_new },
        .{ .label = "Open\u{2026}", .command = .file_open },
        .{ .label = "Save", .command = .file_save },
        .{ .label = "Save As\u{2026}", .command = .file_save_as },
        .{ .label = "Clean Up Project Files", .command = .file_clean_up },
        .{ .separator = true },
        .{ .label = "Render Audio\u{2026}", .command = .render_audio },
    };
    switch (menu.command(FILE_MENU_KEY, &items)) {
        .file_new => res.new_project = true,
        .file_open => res.open_project = true,
        .file_save => res.save_project = true,
        .file_save_as => res.save_project_as = true,
        .file_clean_up => res.clean_up_project = true,
        .render_audio => res.render_audio = true,
        else => {},
    }
}

const BUFFER_ID: u32 = 0x1000;
const AUTO_ID: u32 = 0x2000;
var buffer_labels: [audio_mod.BLOCK_CHOICES.len][32]u8 = undefined;

/// Audio caret next to record: the input device, and the buffer size.
fn inputTile(ui: *Ui, r: Rect, a: Args, res: *Result) void {
    const have = a.input_names.len > 0;
    const open = menu.isOpen(INPUT_MENU_KEY);
    // Lit red while automation recording is armed (its switch is in the menu).
    var lit = open or a.auto_arm;
    if (ctl.button(ui, r, "input", &lit, .{ .glyph = .tri_down, .glyph_on = if (a.auto_arm) style.rec else style.text, .flush = true }) and !menu.isOpen(INPUT_MENU_KEY)) {
        menu.openBelow(INPUT_MENU_KEY, r);
    }
    var tb: [96]u8 = undefined;
    const dev: []const u8 = if (!have)
        "no input device"
    else if (a.current_input_idx) |ci| std.mem.span(a.input_names[@min(ci, a.input_names.len - 1)]) else "default input";
    const ms = @as(f32, @floatFromInt(a.period_frames)) / 48.0;
    menu.tip(ui, r, std.fmt.bufPrint(&tb, "Audio: {s}, buffer {d} ({d:.1} ms). Automation recording {s}", .{ dev, a.period_frames, ms, if (a.auto_arm) "armed" else "off" }) catch "Audio");
    if (menu.isOpen(INPUT_MENU_KEY)) {
        var items: [2 + 34 + audio_mod.BLOCK_CHOICES.len + 1]menu.Item = undefined;
        items[0] = .{ .label = if (a.auto_arm) "\u{2022} Record automation (drags while playing write lanes)" else "  Record automation (drags while playing write lanes)", .id = AUTO_ID };
        items[1] = .{ .separator = true };
        const n = @min(a.input_names.len, 34);
        for (0..n) |i| items[2 + i] = .{ .label = std.mem.span(a.input_names[i]), .id = @intCast(i) };
        var k = 2 + n;
        if (n > 0) {
            items[k] = .{ .separator = true };
            k += 1;
        }
        for (audio_mod.BLOCK_CHOICES, 0..) |b, i| {
            const mark = if (b == a.buffer_frames) "\u{2022} " else "  ";
            const bms = @as(f32, @floatFromInt(b)) / 48.0;
            // The device may run another size than asked (a Bluetooth
            // output's own): say so on the one in use.
            const note = if (b == a.buffer_frames and a.period_frames != b) " (device runs another)" else "";
            items[k] = .{ .label = std.fmt.bufPrint(&buffer_labels[i], "{s}Buffer {d}  {d:.1} ms{s}", .{ mark, b, bms, note }) catch "?", .id = BUFFER_ID | b };
            k += 1;
        }
        if (menu.pick(INPUT_MENU_KEY, items[0..k])) |id| {
            if (id == AUTO_ID) res.auto_arm_toggle = true else if (id & BUFFER_ID != 0) res.buffer_pick = id & ~BUFFER_ID else res.input_pick = @intCast(id);
        }
    }
}

/// BPM readout that edits like a knob: vertical drag (Shift fine), ⌘-wheel
/// steps, double-click resets to 120. The LED pulses on each meter-beat:
/// red downbeat, amber group accent, green weak beat.
fn bpmTile(ui: *Ui, r: Rect, t: *Transport, map: meter_mod.MeterMap) void {
    const wid = ui.id("bpm");
    const b = ui.behavior(wid, r, false);
    var bpm = t.bpm();
    if (b.double) {
        bpm = 120;
    } else if (b.held) {
        bpm -= ui.in.dy * ui.renderer.zoom * (if (ui.in.shift) @as(f32, 0.05) else 0.5);
    }
    if (ui.in.cmd and ui.in.wheel_y != 0 and r.contains(ui.in.ix(), ui.in.iy())) bpm += ui.in.wheel_y;
    bpm = std.math.clamp(bpm, 20, 400);
    if (bpm != t.bpm()) t.setBpm(bpm);
    if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);

    var buf: [16]u8 = undefined;
    // A spare cell on the right for the ▴▾ steps.
    const s = std.fmt.bufPrint(&buf, "{d:.1} ", .{t.bpm()}) catch "?";
    ctl.display(ui, r, s, .{ .align_ = .right, .large = true, .flush = true, .color = if (ui.active == wid) style.vfd_hi else style.vfd });
    const mb = map.meterBeat(t.beats());
    const on = t.isPlaying() and mb.phase < 0.12;
    const col = switch (mb.accent) {
        .downbeat => style.led_red,
        .group => style.led_amber,
        .weak => style.led_green,
    };
    ctl.led(ui, r.x + 5, r.y + @divFloor(r.h - 1 - 5, 2), .round5, if (on) .on else .off, col);
    if (t.isPlaying()) ui.animate();
    menu.tip(ui, r, "Tempo: drag, \u{2318}-scroll, \u{25B4}\u{25BE} step, double-click 120");
}

const CLICK_W: i32 = 100;
const LEN_W: i32 = 84;
/// The tiles that always stay, less the file tile: BROWSE, STOP/PLAY/REC,
/// the input caret, LOOP, tempo and TAP, position, meter, CLICK, SNAP.
const ESSENTIAL_W: i32 = 64 + 3 * 36 + 16 + 36 + 124 + 48 + 120 + 76 + CLICK_W + 92;

/// What the KEYS tile takes now: the chip, and while on its controls.
fn keysW() i32 {
    if (!musical_keys.enabled) return 52;
    return 52 + 76 + 52 + 44 + (if (musical_keys.layout == .chord) @as(i32, 64) else 0);
}

/// What the LEARN tile takes now: the chip, and while armed its select.
fn midiW() i32 {
    return if (midi_map.learn_armed) 52 + 100 else 52;
}

/// Metronome: CLICK on/off and its level. It follows the meter map (an
/// accent on the downbeat and the group starts) and plays while the
/// transport does.
fn clickTile(ui: *Ui, r: Rect, click: *click_mod.Click, res: *Result) void {
    ui.pushId("click");
    defer ui.popId();
    var row = r;
    const btn_r = row.cutLeft(52);
    var on = click.isOn();
    if (ctl.button(ui, btn_r, "on", &on, .{ .kind = .latch, .label = "CLICK", .led = style.accent, .flush = true })) {
        click.setOn(on);
        res.click_changed = true;
    }
    menu.tip(ui, btn_r, "Metronome: a click on every beat of the meter, accented on the downbeat and group starts");
    var vol = ui.plate(row, .{});
    _ = vol.cutLeft(4);
    _ = vol.cutRight(6);
    const vol_r = vol.center(vol.w, 14);
    var v = click.gain();
    if (ctl.slider(ui, vol_r, "vol", &v, .{ .kind = .mini, .horizontal = true, .show_readout = false, .ticks = 0, .default = click_mod.Click.DEFAULT_GAIN })) {
        click.setGain(v);
        res.click_changed = true;
    }
    var tbuf: [40]u8 = undefined;
    menu.tip(ui, vol_r, std.fmt.bufPrint(&tbuf, "Metronome level {d:.0}% (double-click: reset)", .{v * 100}) catch "Metronome level");
}

/// Time signature of bar 0: drag the numerator, right-click for the
/// denominator menu. Edits stage through MeterState (adopted at the next
/// bar boundary).
fn meterTile(ui: *Ui, r: Rect, state: *meter_mod.MeterState, bar: u32) void {
    const wid = ui.id("meter");
    const base = state.liveMap().points[0];
    const current = state.liveMap().segmentForBar(bar);
    const b = ui.behavior(wid, r, false);
    if (b.pressed) ui.drag_acc = @floatFromInt(base.numerator);
    if (b.held) {
        ui.drag_acc = std.math.clamp(ui.drag_acc - ui.in.dy * ui.renderer.zoom * 0.1, 1, 32);
        const num: u8 = @intFromFloat(@round(ui.drag_acc));
        if (num != base.numerator) state.editMeterAt(0, num, base.denominator);
    }
    if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    if (ui.in.right_pressed and r.contains(ui.in.ix(), ui.in.iy())) menu.openAt(DENOM_MENU_KEY, ui.in.ix(), ui.in.iy());
    if (menu.isOpen(DENOM_MENU_KEY)) {
        if (menu.pick(DENOM_MENU_KEY, &DENOM_ITEMS)) |id| state.editMeterAt(0, base.numerator, @intCast(id));
    }
    var buf: [16]u8 = undefined;
    const shown = if (ui.active == wid or menu.isOpen(DENOM_MENU_KEY)) base else current;
    const s = std.fmt.bufPrint(&buf, "{d}/{d}", .{ shown.numerator, shown.denominator }) catch "?";
    ctl.display(ui, r, s, .{ .align_ = .center, .large = true, .flush = true, .color = if (ui.active == wid) style.vfd_hi else style.vfd });
    menu.tip(ui, r, "Current meter. Edit the base meter by dragging the numerator or right-clicking for the denominator");
}

// ── Logo ─────────────────────────────────────────────────────────────

var logo_tex: c.rl.Texture2D = undefined;
var logo_state: enum { unloaded, ok, missing } = .unloaded;

/// The slab.png wordmark, loaded once (lazily, so the GL context exists).
/// Mipmapped: it's a photographic image downscaled into a small plate,
/// the one place a filtered texture is right.
fn logoTexture() ?c.rl.Texture2D {
    if (logo_state == .unloaded) {
        var tex = c.rl.LoadTexture("slab.png");
        if (tex.id != 0) {
            c.rl.GenTextureMipmaps(&tex);
            c.rl.SetTextureFilter(tex, c.rl.TEXTURE_FILTER_TRILINEAR);
            logo_tex = tex;
            logo_state = .ok;
        } else logo_state = .missing;
    }
    return if (logo_state == .ok) logo_tex else null;
}

pub fn unloadLogo() void {
    if (logo_state == .ok) c.rl.UnloadTexture(logo_tex);
    logo_state = .unloaded;
}

const LOGO_PAD: i32 = 5;

fn logoW(h: i32) i32 {
    const tex = logoTexture() orelse return 72;
    const ih = h - 1 - 2 * LOGO_PAD;
    return @divFloor(ih * tex.width, tex.height) + 2 * LOGO_PAD + 2;
}

/// While an update waits the plate breathes green and the logo trades
/// places with the offer: logo, a fade, UPDATE over the version, a fade.
const OFFER_CYCLE: f64 = 6.0;
const OFFER_SHOWN_FROM: f64 = 3.4;
const OFFER_SHOWN_TO: f64 = 5.6;
const OFFER_FADE: f64 = 0.4;

/// How much of the offer shows `t` seconds into a cycle, 0..1.
fn offerAmount(t: f64) f32 {
    const up = std.math.clamp((t - OFFER_SHOWN_FROM) / OFFER_FADE, 0, 1);
    const down = std.math.clamp((OFFER_SHOWN_TO + OFFER_FADE - t) / OFFER_FADE, 0, 1);
    return @floatCast(@min(up, down));
}

/// The logo plate; returns true when clicked (About, or the update card
/// when `update` names a version waiting).
fn logoTile(ui: *Ui, r: Rect, update: ?[]const u8) bool {
    const b = ui.behaviorEx(ui.id("logo"), r, .{ .focusable = false });
    const body = ui.plate(r, .{});
    var offer: f32 = 0;
    if (update) |v| {
        const now = c.rl.GetTime();
        offer = if (ui.isHot(ui.id("logo"))) 1 else offerAmount(@mod(now, OFFER_CYCLE));
        var tb: [48]u8 = undefined;
        menu.tip(ui, r, std.fmt.bufPrint(&tb, "Slab {s} is out: click to update", .{v}) catch "Update available");
        // The breathing edge.
        const pulse: f32 = 0.5 + 0.5 * @as(f32, @floatCast(@sin(now * 3.0)));
        ui.bevel(r, style.play.alpha(@intFromFloat(70 + 150 * pulse)), style.play.alpha(@intFromFloat(70 + 150 * pulse)));
    } else menu.tip(ui, r, "About Slab");
    const logo_a: u8 = @intFromFloat(255 * (1 - offer));
    if (logoTexture()) |tex| {
        const ih = r.h - 1 - 2 * LOGO_PAD;
        const iw = @divFloor(ih * tex.width, tex.height);
        ui.texture(tex, Rect.xywh(body.x + @divFloor(body.w - iw, 2), r.y + LOGO_PAD, iw, ih), .{ .r = 255, .g = 255, .b = 255, .a = logo_a });
    } else if (logo_a > 0) {
        ui.textIn(&ui.fonts.body_bold, body, "SLAB", style.accent.alpha(logo_a), .center, true);
    }
    if (update) |v| if (offer > 0) {
        const a: u8 = @intFromFloat(255 * offer);
        var top = body;
        const head = top.cutTop(@divFloor(body.h, 2) + 2);
        ui.textIn(&ui.fonts.body_bold, head.insetXY(0, 2), "UPDATE", style.play.alpha(a), .center, true);
        ui.textIn(&ui.fonts.legend, top, std.mem.trimStart(u8, v, "v"), style.text.alpha(a), .center, true);
    };
    return b.clicked;
}

test "the offer fades in, holds and fades out within a cycle" {
    try std.testing.expectEqual(@as(f32, 0), offerAmount(0));
    try std.testing.expectEqual(@as(f32, 0), offerAmount(OFFER_SHOWN_FROM));
    try std.testing.expectEqual(@as(f32, 1), offerAmount(OFFER_SHOWN_FROM + OFFER_FADE));
    try std.testing.expectEqual(@as(f32, 1), offerAmount(OFFER_SHOWN_TO));
    try std.testing.expect(offerAmount(OFFER_SHOWN_TO + OFFER_FADE / 2) > 0);
    try std.testing.expectEqual(@as(f32, 0), offerAmount(OFFER_CYCLE));
}

// ── Helpers ──────────────────────────────────────────────────────────


// Tap tempo: average of the last few intervals; a 2 s gap restarts.
const TAP_MAX = 4;
var tap_times: [TAP_MAX]f64 = .{ 0, 0, 0, 0 };
var tap_count: usize = 0;

fn handleTap(t: *Transport, now: f64) void {
    if (tap_count > 0 and now - tap_times[tap_count - 1] > 2.0) tap_count = 0;
    if (tap_count == TAP_MAX) {
        std.mem.copyForwards(f64, tap_times[0 .. TAP_MAX - 1], tap_times[1..TAP_MAX]);
        tap_count -= 1;
    }
    tap_times[tap_count] = now;
    tap_count += 1;
    if (tap_count < 2) return;
    const interval = (tap_times[tap_count - 1] - tap_times[0]) / @as(f64, @floatFromInt(tap_count - 1));
    if (interval > 0.1) t.setBpm(@floatCast(60.0 / interval));
}

test "time reads m:ss, with tenths for the position and h:mm:ss from an hour" {
    var b: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0:00", formatTime(&b, 0, false));
    try std.testing.expectEqualStrings("3:42", formatTime(&b, 221.6, false));
    try std.testing.expectEqualStrings("1:01:01", formatTime(&b, 3661, false));
    try std.testing.expectEqualStrings("1:23.4", formatTime(&b, 83.46, true));
    try std.testing.expectEqualStrings("0:00.0", formatTime(&b, -3, true));
}
