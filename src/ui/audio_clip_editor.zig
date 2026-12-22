//! Audio clip editor — the clip-editor pane's view for an *audio* clip (the
//! piano roll handles note clips). It mirrors the piano roll's navigation:
//! a beat ruler + grid, pinch zoom and scroll to pan, and a minimap
//! overview. The whole source waveform is drawn in the track color along a
//! beat axis (source seconds → beats at the project tempo, since playback is
//! unwarped). The played window's start/end and the fade-in/out are editable
//! with on-waveform handles, and the trimmed + faded regions are shaded.
//! A warped clip (docs/29) is drawn on its own content beats instead,
//! through its markers, and its edges trim in beats.

const std = @import("std");
const tempo_mod = @import("../tempo.zig");
const meter_mod = @import("../meter.zig");
const c = @import("../c.zig");
const pane = @import("pane_input.zig");
const menu = @import("menu.zig");
const bridge = @import("bridge.zig");
const ui_core = @import("core.zig");
const ui_style = @import("style.zig");
const ctl = @import("controls.zig");
const surf = @import("surfaces.zig");
const Ui = ui_core.Ui;
const Rect = ui_core.Rect;
const snap_mod = @import("snap.zig");
const track_mod = @import("../track.zig");
const clip_mod = @import("../clip.zig");
const ClipRef = clip_mod.ClipRef;
const audio_pool_mod = @import("../audio_pool.zig");
const clip_editor = @import("clip_editor.zig");
const arrangement = @import("arrangement.zig");
const timeline = @import("timeline.zig");
const gesture = @import("gesture.zig");
const warp_mod = @import("../warp.zig");
const tune_mod = @import("../tune.zig");
const pitch_mod = @import("../pitch.zig");

const Result = clip_editor.Result;

const EDGE_SALT: u64 = 0xA0D0_C11E_ED17_0001;
const OV_KEY: u64 = 0xA0D0_0FE0_7A6C_0003;
const MIN_SEC: f64 = 0.01;
const MIN_WARP_BEATS: f64 = 1.0 / 16.0;
const MARK_H: f32 = 12;
const MARK_KEY: u64 = 0xA0D0_3A2C_0000_0005;
const MARK_MENU_KEY: u64 = 0xA0D0_3A2C_0000_0006;
const WARP_MENU_KEY: u64 = 0xA0D0_3A2C_0000_0007;
const PLAIN_MENU_KEY: u64 = 0xA0D0_3A2C_0000_0008;
const EXTRACT_SUB: u32 = 0xE7;
const TEMPO_SUB: u32 = 0xE8;
const MAX_GAIN: f64 = 2.0;
const PX_PER_BEAT_MAX: f32 = 400;

fn overviewH() f32 {
    return 16;
}
fn rulerH() f32 {
    return 16;
}
fn ctrlH() f32 {
    return 20;
}

// Beat-axis view state (persisted across frames, refit when the clip changes).
var view = timeline.View{ .px_per_beat = 48 };
var minimap: timeline.Overview = .{};
var cur_meter: meter_mod.MeterMap = undefined;
/// Zoom out to the whole source on the next frame (Z).
var zoom_req = false;
var scrub: timeline.Scrub = .{};
const SCRUB_KEY: u64 = 0x5C2B_A0D0_0000_0001;

pub fn zoomToSelection() void {
    zoom_req = true;
}
var view_key: u64 = 0;
/// The axis beat the song's beat 0 falls on, so a warped clip's grid is the
/// song's bars (0 for an unwarped clip: its source's start).
var grid0: f64 = 0;

pub fn draw(
    ui: *Ui,
    r: c.rl.Rectangle,
    tracks: []track_mod.Track,
    pool: *audio_pool_mod.AudioPool,
    alloc: std.mem.Allocator,
    selected: ?ClipRef,
    tmap: *const tempo_mod.TempoMap,
    meter_map: meter_mod.MeterMap,
    edit_snap: snap_mod.Setting,
    play_beat: ?f64,
    m: pane.Mouse,
) Result {
    cur_meter = meter_map;
    ui.pushId("audio-editor");
    defer ui.popId();
    const resolved_opt = resolveAudioClip(tracks, selected);
    const name = if (resolved_opt) |res| res.clip.name() else "";
    const color: ?ui_style.Color = if (resolved_opt) |res| ui_style.nearestTrack(.{ .r = res.color.r, .g = res.color.g, .b = res.color.b }) else null;
    const head = clip_editor.paneHead(ui, bridge.fromRl(r), "AUDIO", name, color, false, 0);
    var res = Result{ .minimize = head.minimize, .close = head.close, .rename_rect = bridge.toRl(head.title) };
    const body = bridge.toRl(head.body);

    const resolved = resolved_opt orelse {
        clip_editor.emptyBody(ui, head.body, "NO AUDIO CLIP SELECTED");
        return res;
    };
    const clip = resolved.clip;
    ui.pushId(clip);
    defer ui.popId();
    const track_color = ui_style.nearestTrack(.{ .r = resolved.color.r, .g = resolved.color.g, .b = resolved.color.b });
    const src = pool.get(clip.audio.source) orelse {
        clip_editor.emptyBody(ui, head.body, "MISSING AUDIO SOURCE");
        return res;
    };
    const source_sec = src.seconds();
    if (source_sec <= 0 or src.cache.sample_count == 0) {
        clip_editor.emptyBody(ui, head.body, "EMPTY AUDIO SOURCE");
        return res;
    }

    const rate = src.sample.sample_rate;
    // The editor's grid runs at the tempo where the clip starts.
    const sec_per_beat = 60.0 / tmap.bpmAt(clip.start_beat);
    // Warped: the axis is content beats from `axis0` (the source's start
    // or the clip's, whichever is first).
    hint_len = 0;
    const voice_key = pane.keyFromIds(0xB0CA1, @intFromPtr(clip), clip.uid);
    moveVoice(voice_key, m, clip, alloc, tmap, source_sec, edit_snap);
    const wmap: ?warp_mod.Map = if (clip.audio.warp and warp_mod.valid(clip.warp_markers.items)) .{ .m = clip.warp_markers.items } else null;
    const axis0: f64 = if (wmap) |wm| @min(wm.beatAt(0), clip.audio.offset_beats) else 0;
    const source_beats: f64 = if (wmap) |wm|
        @max(0.001, @max(wm.beatAt(source_sec), clip.audio.offset_beats + clip.length_beats) - axis0)
    else
        @max(0.001, source_sec / sec_per_beat);

    // ── Layout: overview · ruler · grid · control row ────────────────
    const ov_rect = pane.rect(body.x, body.y, body.width, overviewH());
    const ruler_rect = pane.rect(body.x, ov_rect.y + ov_rect.height, body.width, rulerH());
    // Tuned (docs/30 §Tune): a row of its own above the controls.
    const tuned = clip.audio.tune.on and !clip.audio.reversed;
    const level = &clip.audio.level;
    const ctrl_h = ctrlH() * (@as(f32, if (tuned) 2 else 1) + @as(f32, if (level.on) 1 else 0));
    const ctrl_rect = pane.rect(body.x, body.y + body.height - ctrl_h, body.width, ctrl_h);
    // Warped: a strip for the markers under the ruler.
    const strip_h: f32 = if (wmap != null) MARK_H else 0;
    const strip = pane.rect(body.x, ruler_rect.y + ruler_rect.height, body.width, strip_h);
    const grid_y = strip.y + strip_h;
    const rolling = tuned and show_roll and src.tuning() != null and body.width > 160;
    const gutter: f32 = if (rolling) 36 else 0;
    const grid = pane.rect(body.x + gutter, grid_y, body.width - gutter, @max(8, ctrl_rect.y - grid_y));
    grid0 = if (wmap != null) clip.audio.offset_beats - clip.start_beat - axis0 else 0;

    // Refit zoom/scroll when the edited clip (or its source) changes.
    const key = @intFromPtr(clip) ^ (@as(u64, clip.audio.source) << 1) ^ @as(u64, @intFromBool(rolling));
    if (key != view_key) {
        view_key = key;
        view.px_per_beat = fitPx(grid, source_beats);
        view.scroll_x = 0;
        if (rolling) {
            const start = if (wmap != null) clip.audio.offset_beats - axis0 else clip.audio.start_sec / sec_per_beat;
            const size = if (wmap != null) clip.length_beats else clip.audio.dur_sec / sec_per_beat;
            view.zoomTo(start, start + size, grid.width, limits(grid, source_beats));
        }
        view.follow.reset();
    }
    if (zoom_req) {
        zoom_req = false;
        view.zoomTo(0, source_beats, grid.width, limits(grid, source_beats));
    }
    if (pane.contains(grid, m.x, m.y)) {
        view.wheel(m, gesture.mods(), limits(grid, source_beats), c.rl.GetTime());
        view.pinchZoom(grid.x, grid.y, m, gesture.mods(), limits(grid, source_beats), c.rl.GetTime());
    }
    clampView(grid, source_beats);

    // Conversions. A reversed clip shows its source mirrored, so the grid
    // reads left to right the way it plays: display seconds d = source_sec - s.
    const rev = clip.audio.reversed;
    const win_d0 = if (rev) source_sec - (clip.audio.start_sec + clip.audio.dur_sec) else clip.audio.start_sec;
    const win_d1 = win_d0 + clip.audio.dur_sec;
    const ws_b = if (wmap != null) clip.audio.offset_beats - axis0 else win_d0 / sec_per_beat;
    const we_b = if (wmap != null) ws_b + clip.length_beats else win_d1 / sec_per_beat;

    // Where the transport is in the source, while it plays inside the clip.
    const play_src_b: ?f64 = if (play_beat) |b| blk: {
        const local = b - clip.start_beat;
        if (local < 0 or local >= clip.length_beats) break :blk null;
        break :blk ws_b + (we_b - ws_b) * local / @max(0.001, clip.length_beats);
    } else null;
    view.follow.step(
        &view.scroll_x,
        if (play_src_b) |pb| @as(f32, @floatCast(pb)) * view.px_per_beat else null,
        grid.width,
        @max(0, @as(f32, @floatCast(source_beats)) * view.px_per_beat - grid.width),
        c.rl.GetFrameTime(),
        pane.hasActiveDrag() and pane.contains(r, m.x, m.y),
    );

    // ── Ruler ────────────────────────────────────────────────────────
    ui.clip(bridge.fromRl(ruler_rect));
    timeline.rulerTicks(ui, ui.plate(bridge.fromRl(ruler_rect), .{}), grid.x, grid.x + grid.width - 2, axis(grid), edit_snap);
    // A click on the ruler seeks the song to that moment of the clip.
    {
        const k = clip.length_beats / @max(1e-9, we_b - ws_b);
        if (scrub.run(ruler_rect, &view, grid.x, m, SCRUB_KEY, edit_snap)) |out| switch (out) {
            .seek => |b| res.seek = clip.start_beat + (b - ws_b) * k,
            .loop => |l| res.loop = .{ clip.start_beat + (l[0] - ws_b) * k, clip.start_beat + (l[1] - ws_b) * k },
        };
    }
    ui.unclip();

    // ── Grid + waveform ──────────────────────────────────────────────
    ui.rect(bridge.fromRl(grid), ui_style.pane);
    ui.clip(bridge.fromRl(pane.rect(body.x, grid.y, body.width, grid.height)));
    timeline.gridLines(ui, grid, axis(grid), edit_snap);

    // Waveform across the source's beat extent, clipped to the visible grid
    // so a long/zoomed clip doesn't walk thousands of off-screen columns.
    if (!rolling) {
        const src_x0 = beatToX(grid, 0);
        const src_x1 = beatToX(grid, source_beats);
        const vx0 = @max(src_x0, grid.x);
        const vx1 = @min(src_x1, grid.x + grid.width);
        if (wmap) |wm| {
            var buf: [64]warp_mod.Map.Span = undefined;
            const bl = xToBeat(grid, vx0) + axis0;
            const br = xToBeat(grid, vx1) + axis0;
            for (wm.spans(bl, br, source_sec, &buf)) |sp| {
                const x0 = beatToX(grid, sp.b0 - axis0);
                const x1 = beatToX(grid, sp.b1 - axis0);
                if (x1 <= x0 + 1) continue;
                const wr = frect(x0, grid.y + 2, x1 - x0, grid.height - 4);
                if (rev)
                    surf.waveformLanes(ui, wr, src.waves(), (source_sec - sp.s1) * rate, (source_sec - sp.s0) * rate, track_color, true)
                else
                    surf.waveformLanes(ui, wr, src.waves(), sp.s0 * rate, sp.s1 * rate, track_color, false);
            }
        } else if (vx1 > vx0 + 1) {
            const bl = xToBeat(grid, vx0);
            const br = xToBeat(grid, vx1);
            const total: f64 = @floatFromInt(src.cache.sample_count);
            const d_l = std.math.clamp(bl * sec_per_beat * rate, 0, total);
            const d_r = std.math.clamp(br * sec_per_beat * rate, 0, total);
            const s_l = if (rev) total - d_r else d_l;
            const s_r = if (rev) total - d_l else d_r;
            surf.waveformLanes(ui, frect(vx0, grid.y + 2, vx1 - vx0, grid.height - 4), src.waves(), s_l, s_r, track_color, rev);
        }
    }

    // The source's transients (docs/29 §Transients), as ticks hanging
    // from the top: taller for stronger hits.
    if (src.analysis) |an| if (src.onsets()) |on| {
        for (on, an.onsets.strength) |s_fwd, strength| {
            const s = if (rev) source_sec - s_fwd else s_fwd;
            const b = if (wmap) |wm| wm.beatAt(s) - axis0 else s / sec_per_beat;
            const x = beatToX(grid, b);
            if (x < grid.x or x >= grid.x + grid.width) continue;
            const h: f32 = 4 + 8 * strength;
            ui.rect(frect(@floor(x), grid.y, 1, h), ui_style.text_dim);
        }
    };

    // Tuned: the sung pitch, and where Tune puts it.
    if (rolling) {
        drawRoll(ui, grid, src, clip, .{ .grid = grid, .wm = wmap, .zero = axis0, .spb = sec_per_beat }, m, alloc, voice_key, track_color);
    } else if (tuned) if (src.tuning()) |tn| drawPitch(ui, grid, tn, clip, wmap, axis0, sec_per_beat);

    // Dim the trimmed-off regions (outside the played window).
    const dimcol = ui_style.chassis.alpha(160);
    const xs = beatToX(grid, ws_b);
    const xe = beatToX(grid, we_b);
    if (xs > grid.x) ui.rect(frect(grid.x, grid.y, @min(xs, grid.x + grid.width) - grid.x, grid.height), dimcol);
    if (xe < grid.x + grid.width) ui.rect(frect(@max(xe, grid.x), grid.y, grid.x + grid.width - @max(xe, grid.x), grid.height), dimcol);

    // Fade ramps + shaded (attenuated) wedges.
    const fi_b = @min(clip.audio.fade_in_sec / sec_per_beat, we_b - ws_b);
    const fo_b = @min(clip.audio.fade_out_sec / sec_per_beat, we_b - ws_b);
    const in_x = beatToX(grid, ws_b + fi_b);
    const out_x = beatToX(grid, we_b - fo_b);
    if (fi_b > 0) shadeFade(ui, grid, xs, in_x, true);
    if (fo_b > 0) shadeFade(ui, grid, out_x, xe, false);
    if (fi_b > 0) ui.line(xs, grid.y + grid.height, in_x, grid.y, ui_style.text_dim);
    if (fo_b > 0) ui.line(out_x, grid.y, xe, grid.y + grid.height, ui_style.text_dim);

    // ── Window edge handles (full height, below the fade strip) ──────
    if (wmap != null) {
        // Warped: the edges trim in content beats; the clip stays put.
        var b0 = ws_b;
        var b1 = we_b;
        if (edgeHandle(ui, clip, grid, xs, EDGE_SALT, 0, m)) |nx|
            b0 = std.math.clamp(beatAtX(grid, nx), 0, b1 - MIN_WARP_BEATS);
        if (edgeHandle(ui, clip, grid, xe, EDGE_SALT, 1, m)) |nx|
            b1 = @max(beatAtX(grid, nx), b0 + MIN_WARP_BEATS);
        if (b0 != ws_b or b1 != we_b) {
            clip.audio.offset_beats = axis0 + b0;
            clip.length_beats = b1 - b0;
        }
    }
    var s0 = win_d0;
    var s1 = win_d1;
    if (wmap == null) if (edgeHandle(ui, clip, grid, xs, EDGE_SALT, 0, m)) |nx| {
        s0 = std.math.clamp(beatAtX(grid, nx) * sec_per_beat, 0, s1 - MIN_SEC);
    };
    if (wmap == null) if (edgeHandle(ui, clip, grid, xe, EDGE_SALT, 1, m)) |nx| {
        s1 = std.math.clamp(beatAtX(grid, nx) * sec_per_beat, s0 + MIN_SEC, source_sec);
    };
    if (s0 != win_d0 or s1 != win_d1) {
        clip.audio.start_sec = if (rev) source_sec - s1 else s0;
        clip.audio.dur_sec = s1 - s0;
        clip.length_beats = @max(0.01, (s1 - s0) / sec_per_beat);
    }

    // ── Fade handles (top strip) ─────────────────────────────────────
    const dur = (we_b - ws_b) * sec_per_beat;
    if (fadeHandle(ui, clip, grid, in_x, EDGE_SALT, 2, m)) |nx| {
        const v = (beatAtX(grid, nx) - ws_b) * sec_per_beat;
        clip.audio.fade_in_sec = std.math.clamp(v, 0, dur);
    }
    if (fadeHandle(ui, clip, grid, out_x, EDGE_SALT, 3, m)) |nx| {
        const v = (we_b - beatAtX(grid, nx)) * sec_per_beat;
        clip.audio.fade_out_sec = std.math.clamp(v, 0, dur);
    }
    ui.unclip();

    // ── Warp markers (docs/29 §Editing) ──────────────────────────────
    if (wmap != null) warpEdit(ui, alloc, clip, src, grid, strip, axis0, .{ .xs = xs, .xe = xe, .in_x = in_x, .out_x = out_x }, edit_snap, m, &res) else plainMenu(ui, grid, clip, src, m, &res);

    // The transport's position while it plays inside the clip, mapped
    // into the played window (ruler through grid).
    if (play_src_b) |pb| timeline.playhead(ui, beatToX(grid, pb), grid.x, grid.x + grid.width, ruler_rect.y, grid.y + grid.height);

    // ── Minimap overview ─────────────────────────────────────────────
    drawOverview(ui, ov_rect, grid, src, track_color, source_beats, rev, play_src_b, m);

    // ── Control row: gain slider + dot-matrix readout ────────────────
    var ctrl_all = bridge.fromRl(ctrl_rect);
    if (tuned) {
        var trow = ui.plate(ctrl_all.cutTop(@intFromFloat(ctrlH())), .{});
        tuneTools(ui, &trow, clip, src);
        if (trow.w >= 190 and src.tuning() != null) rollTools(ui, &trow);
    }
    if (level.on) {
        var lr = ui.plate(ctrl_all.cutTop(@intFromFloat(ctrlH())), .{});
        ui.textIn(&ui.fonts.legend, lr.cutLeft(88), "VOCAL LEVEL", ui_style.text_dim, .center, true);
        dragNum(ui, &lr, "amount", &level.amount, 0, 100, 0.5, "%", "Amount of note leveling. Double-click for dry");
        ui.textIn(&ui.fonts.legend, lr.cutLeft(44), "LIMIT", ui_style.text_dim, .center, true);
        dragNum(ui, &lr, "limit", &level.limit, 0, 12, 0.15, "DB", "Maximum boost or cut per note");
        const status = if (src.tuning()) |tn| if (tn.levels.len == 0) "NO VOICED NOTES" else "" else "LISTENING...";
        ui.textIn(&ui.fonts.legend, lr.cutLeft(@min(128, lr.w)), status, ui_style.text_dim, .center, true);
    }
    var row = ui.plate(ctrl_all, .{});
    const lbl = row.cutLeft(34);
    ui.textIn(&ui.fonts.legend, lbl, "GAIN", ui_style.text_dim, .center, true);
    const gain_r = row.cutLeft(@min(140, @divFloor(row.w * 2, 5))).insetXY(0, @divFloor(row.h - 14, 2));
    var g: f32 = @floatCast(std.math.clamp(clip.audio.gain / MAX_GAIN, 0, 1));
    if (ctl.slider(ui, gain_r, "gain", &g, .{ .kind = .mini, .horizontal = true, .show_readout = false, .ticks = 0, .default = @floatCast(1.0 / MAX_GAIN) })) {
        clip.audio.gain = @floatCast(g * MAX_GAIN);
    }
    menu.tip(ui, gain_r, "Clip gain (double-click for unity)");
    _ = row.cutLeft(6);
    const rev_r = row.cutLeft(40);
    var rev_on = rev;
    if (ctl.button(ui, rev_r, "rev", &rev_on, .{ .kind = .latch, .label = "REV", .led = ui_style.accent, .flush = true })) res.command = .reverse;
    menu.tip(ui, rev_r, "Play the clip backwards");
    _ = row.cutLeft(6);
    const warp_r = row.cutLeft(44);
    var warp_on = wmap != null;
    if (ctl.button(ui, warp_r, "warp", &warp_on, .{ .kind = .latch, .label = "WARP", .led = ui_style.accent, .flush = true })) res.command = .warp;
    menu.tip(ui, warp_r, "Lock the audio to the beat: it follows the tempo (\u{2318}-drag an edge in the arrangement to stretch)");
    _ = row.cutLeft(6);
    const tune_r = row.cutLeft(44);
    var tune_on = clip.audio.tune.on;
    if (ctl.button(ui, tune_r, "tune", &tune_on, .{ .kind = .latch, .label = "TUNE", .led = ui_style.accent, .flush = true, .disabled = rev })) res.command = .tune;
    menu.tip(ui, tune_r, "Put the voice in key: each note pulled to the scale, its formants kept");
    _ = row.cutLeft(6);
    const level_r = row.cutLeft(52);
    if (ctl.button(ui, level_r, "level", &level.on, .{ .kind = .latch, .label = "LEVEL", .led = ui_style.accent, .flush = true })) {
        if (level.on) pool.requestPitch(clip.audio.source);
    }
    menu.tip(ui, level_r, "Balance sung notes independently of pitch correction");
    _ = row.cutLeft(6);
    if (wmap != null and clip.audio.warp) warpTools(ui, &row, clip, alloc, src);
    var buf: [96]u8 = undefined;
    const info = if (wmap != null and clip.audio.warp) std.fmt.bufPrint(&buf, "{d} MARKERS  START {d:.2}  LEN {d:.2} BEATS  GAIN {d:.2}X", .{
        clip.warp_markers.items.len, clip.audio.offset_beats, clip.length_beats, clip.audio.gain,
    }) catch "" else std.fmt.bufPrint(&buf, "START {d:.2}S  LEN {d:.2}S  FADE {d:.2}/{d:.2}S  GAIN {d:.2}X", .{
        clip.audio.start_sec, clip.audio.dur_sec, clip.audio.fade_in_sec, clip.audio.fade_out_sec, clip.audio.gain,
    }) catch "";
    const disp_w = @min(row.w, @as(i32, @intCast(info.len)) * ctl.CELL_W + 4);
    if (disp_w > 8) ctl.display(ui, Rect.xywh(row.x, row.y + @divFloor(row.h - ctl.displayHeight(false), 2), disp_w, ctl.displayHeight(false)), info, .{});

    return res;
}

/// The warp mode, and BEATS' own settings (docs/29 §BEATS).
const MODES = [_][]const u8{ "TAPE", "BEATS", "MIX", "VOICE", "SMEAR" };
const MODE_OF = [_]warp_mod.Mode{ .tape, .beats, .mix, .voice, .smear };
const SIZES = [_][]const u8{ "0.3S", "0.7S", "1.4S", "2.7S" };
const PRESERVES = [_][]const u8{ "HITS", "1/16", "1/8", "1/4" };
const GAPS = [_][]const u8{ "CUT", "LOOP" };

fn warpTools(ui: *Ui, row: *Rect, clip: *clip_mod.Clip, alloc: std.mem.Allocator, src: *const audio_pool_mod.Source) void {
    const a = &clip.audio;
    // SEG BPM: the source's tempo under the clip's start. Drag to set it
    // (the audio fills more or fewer beats), double-click to detect it.
    if (warp_mod.valid(clip.warp_markers.items)) {
        const br = row.cutLeft(64);
        const wid = ui.id("bpm");
        const bh = ui.behavior(wid, br, false);
        const now = warp_mod.Map.init(clip.warp_markers.items).bpmAt(a.offset_beats);
        if (bh.double) {
            if (src.hits()) |h| _ = warp_mod.detectAndFit(alloc, clip, h, src.seconds()) catch false;
        } else if (bh.held and ui.in.dy != 0) {
            const fine = ui.in.shift;
            const v = now - ui.in.dy * ui.renderer.zoom * @as(f32, if (fine) 0.01 else 0.1);
            warp_mod.setTempo(clip, std.math.clamp(@round(v * 100) / 100, 20, 999));
        }
        var buf: [16]u8 = undefined;
        const shown = warp_mod.Map.init(clip.warp_markers.items).bpmAt(a.offset_beats);
        const txt = std.fmt.bufPrint(&buf, "{d:.2}", .{shown}) catch "";
        ctl.display(ui, br.insetXY(0, @divFloor(br.h - ctl.displayHeight(false), 2)), txt, .{ .align_ = .right, .flush = true, .color = if (ui.active == wid) ui_style.vfd_hi else ui_style.vfd });
        if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
        menu.tip(ui, br, "SEG BPM: the tempo the audio was played in; drag (shift: finer), double-click to detect");
        _ = row.cutLeft(4);
    }
    const sel = struct {
        fn one(u: *Ui, rw: *Rect, w: i32, key: []const u8, v: *u8, opts: []const []const u8, tip: []const u8) void {
            const r = rw.cutLeft(w);
            _ = ctl.displaySelectEx(u, r.insetXY(0, @divFloor(r.h - ctl.displayHeight(false), 2)), key, v, opts, "", .{ .align_ = .left });
            menu.tip(u, r, tip);
            _ = rw.cutLeft(4);
        }
    };
    var mode: u8 = @intCast(std.mem.indexOfScalar(warp_mod.Mode, &MODE_OF, a.mode) orelse 0);
    sel.one(ui, row, 56, "mode", &mode, &MODES, "TAPE: speed and pitch together. BEATS: cut at the hits, for drums. MIX: keeps pitch, for anything. VOICE: one note at a time, no phasing. SMEAR: extreme stretch into texture");
    a.mode = MODE_OF[mode];
    if (a.mode == .tape) return;
    // TRANSPOSE and FINE drag: up for higher, double-click for 0.
    dragNum(ui, row, "transpose", &a.transpose, -48, 48, 0.1, "ST", "Transpose in semitones, apart from time; double-click 0");
    dragNum(ui, row, "fine", &a.fine, -50, 50, 0.25, "CT", "Fine tune in cents; double-click 0");
    _ = row.cutLeft(4);
    if (a.mode == .voice) {
        dragNum(ui, row, "grain", &a.grain_ms, 10, 80, 0.25, "MS", "Grain: shorter for high voices, longer for low ones; double-click 40");
        if (a.grain_ms == 0) a.grain_ms = 40;
        return;
    }
    if (a.mode == .smear) {
        sel.one(ui, row, 48, "size", &a.smear_size, &SIZES, "Window: longer smears more");
        return;
    }
    if (a.mode != .beats) return;
    var p: u8 = @intFromEnum(a.preserve);
    sel.one(ui, row, 48, "preserve", &p, &PRESERVES, "Where BEATS cuts: at the hits, or every 1/16, 1/8, 1/4");
    a.preserve = @enumFromInt(p);
    var g: u8 = @intFromEnum(a.gap);
    sel.one(ui, row, 48, "gap", &g, &GAPS, "When a slice runs out before the next: CUT to silence, or LOOP its tail");
    a.gap = @enumFromInt(g);
    // DECAY drags like the groove's AMOUNT: up for more.
    const dr = row.cutLeft(48);
    const wid = ui.id("decay");
    const b = ui.behavior(wid, dr, false);
    if (b.double) a.decay = 100 else if (b.held) {
        const v = @as(f32, @floatFromInt(a.decay)) - ui.in.dy * ui.renderer.zoom * 0.5;
        a.decay = @intFromFloat(std.math.clamp(@round(v), 1, 100));
    }
    var buf: [8]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}%", .{a.decay}) catch "";
    ctl.display(ui, dr.insetXY(0, @divFloor(dr.h - ctl.displayHeight(false), 2)), s, .{ .align_ = .right, .flush = true, .color = if (ui.active == wid) ui_style.vfd_hi else ui_style.vfd });
    if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    menu.tip(ui, dr, "Decay: how much of each slice sounds before it fades; drag, double-click 100%");
    _ = row.cutLeft(6);
}

/// The tune row (docs/30 §Tune): KEY, SCALE, SPEED, HUMAN, FORM.
fn tuneTools(ui: *Ui, row: *Rect, clip: *clip_mod.Clip, src: *const audio_pool_mod.Source) void {
    const t = &clip.audio.tune;
    const lbl = row.cutLeft(34);
    ui.textIn(&ui.fonts.legend, lbl, "TUNE", ui_style.text_dim, .center, true);
    if (src.tuning() == null) {
        const r = row.cutLeft(@min(row.w, 13 * ctl.CELL_W + 4));
        ctl.display(ui, r.insetXY(0, @divFloor(r.h - ctl.displayHeight(false), 2)), "LISTENING\u{2026}", .{});
        return;
    }
    const kr = row.cutLeft(36);
    var key: u8 = t.key;
    _ = ctl.displaySelectEx(ui, kr.insetXY(0, @divFloor(kr.h - ctl.displayHeight(false), 2)), "key", &key, &tune_mod.KEYS, "", .{ .align_ = .left });
    t.key = key;
    menu.tip(ui, kr, "Key: the scale's root (found from the take when Tune turns on)");
    _ = row.cutLeft(4);
    const sr = row.cutLeft(56);
    var scale: u8 = @intFromEnum(t.scale);
    _ = ctl.displaySelectEx(ui, sr.insetXY(0, @divFloor(sr.h - ctl.displayHeight(false), 2)), "scale", &scale, &SCALES, "", .{ .align_ = .left });
    t.scale = @enumFromInt(scale);
    menu.tip(ui, sr, "Scale: the notes a sung pitch is pulled to (CHROM: any semitone)");
    _ = row.cutLeft(6);
    dragNum(ui, row, "speed", &t.speed_ms, 0, tune_mod.MAX_SPEED_MS, 2, "MS", "Speed: how long a correction takes; 0 snaps at once (the effect), 100+ is gentle; double-click 0");
    dragNum(ui, row, "human", &t.humanize, 0, 100, 0.5, "%", "Humanize: how much vibrato and slides are kept, only where each note sits is fixed; double-click 0");
    dragNum(ui, row, "formant", &t.formant, -tune_mod.MAX_FORMANT, tune_mod.MAX_FORMANT, 0.25, "ST", "Formant: moves the voice's resonances without its pitch; up is thinner and sharper, down is darker; double-click 0");
}

const SCALES = blk: {
    var out: [@typeInfo(tune_mod.Scale).@"enum".field_names.len][]const u8 = undefined;
    for (&out, 0..) |*o, i| o.* = @as(tune_mod.Scale, @enumFromInt(i)).label();
    break :blk out;
};

/// The sung pitch (dim) and the tuned one (bright) across the grid, on a
/// semitone scale fitted to what's in view, with the scale's notes ruled.
fn drawPitch(ui: *Ui, grid: c.rl.Rectangle, tn: *const tune_mod.Tuning, clip: *const clip_mod.Clip, wmap: ?warp_mod.Map, axis0: f64, sec_per_beat: f64) void {
    const n = tn.midi.len;
    if (n == 0) return;
    const secAt = struct {
        fn f(wm: ?warp_mod.Map, a0: f64, spb: f64, b: f64) f64 {
            return if (wm) |w| w.secAt(b + a0) else b * spb;
        }
    }.f;
    const s0 = secAt(wmap, axis0, sec_per_beat, xToBeat(grid, grid.x));
    const s1 = secAt(wmap, axis0, sec_per_beat, xToBeat(grid, grid.x + grid.width));
    const k0: usize = @intFromFloat(std.math.clamp(@floor(s0 / pitch_mod.HOP_SEC), 0, @as(f64, @floatFromInt(n - 1))));
    const k1: usize = @intFromFloat(std.math.clamp(@ceil(s1 / pitch_mod.HOP_SEC) + 1, 0, @as(f64, @floatFromInt(n))));
    if (k1 <= k0) return;
    var lo: f32 = 200;
    var hi: f32 = -1;
    for (tn.held[k0..k1]) |h| if (h != 0) {
        lo = @min(lo, h);
        hi = @max(hi, h);
    };
    if (hi < lo) return;
    lo = @floor(lo) - 2;
    hi = @ceil(hi) + 2;
    if (hi - lo < 12) {
        const mid = (hi + lo) / 2;
        lo = mid - 6;
        hi = mid + 6;
    }
    const yOf = struct {
        fn f(g: c.rl.Rectangle, l: f32, h: f32, m: f32) f32 {
            return g.y + g.height - 2 - (m - l) / (h - l) * (g.height - 4);
        }
    }.f;
    const set = clip.audio.tune;
    const mask = set.scale.mask();
    var p: f32 = @ceil(lo);
    while (p <= hi) : (p += 1) {
        const pc: u4 = @intCast(@mod(@as(i32, @intFromFloat(p)) - @as(i32, set.key), 12));
        if (mask & (@as(u12, 1) << pc) == 0) continue;
        ui.rect(.{ .x = @intFromFloat(grid.x), .y = @intFromFloat(@floor(yOf(grid, lo, hi, p))), .w = @intFromFloat(grid.width), .h = 1 }, if (pc == 0) ui_style.text_dim.alpha(90) else ui_style.text_dim.alpha(40));
    }
    // A frame a pixel at most.
    const px_per_frame = @as(f64, @floatCast(grid.width)) / @as(f64, @floatFromInt(k1 - k0));
    const stride: usize = @max(1, @as(usize, @intFromFloat(@ceil(1 / @max(1e-6, px_per_frame)))));
    const xOf = struct {
        fn f(g: c.rl.Rectangle, wm: ?warp_mod.Map, a0: f64, spb: f64, k: usize) f32 {
            const s = @as(f64, @floatFromInt(k)) * pitch_mod.HOP_SEC;
            return beatToX(g, if (wm) |w| w.beatAt(s) - a0 else s / spb);
        }
    }.f;
    var k = k0;
    while (k + stride < k1) : (k += stride) {
        const j = k + stride;
        if (tn.midi[k] == 0 or tn.midi[j] == 0) continue;
        const x0 = xOf(grid, wmap, axis0, sec_per_beat, k);
        const x1 = xOf(grid, wmap, axis0, sec_per_beat, j);
        ui.line(x0, yOf(grid, lo, hi, tn.midi[k]), x1, yOf(grid, lo, hi, tn.midi[j]), ui_style.text_dim);
        const ck = tn.midi[k] + tune_mod.editedCorrection(tn, k, set, clip.tune_edits.items);
        const cj = tn.midi[j] + tune_mod.editedCorrection(tn, j, set, clip.tune_edits.items);
        ui.line(x0, yOf(grid, lo, hi, ck), x1, yOf(grid, lo, hi, cj), ui_style.vfd_hi);
    }
}

/// A number dragged up and down; double-click resets it (to 0, which
/// the caller may map to its own default).
fn dragNum(ui: *Ui, row: *Rect, key: []const u8, v: anytype, lo: @TypeOf(v.*), hi: @TypeOf(v.*), per_px: f32, unit: []const u8, tip: []const u8) void {
    const r = row.cutLeft(48);
    const wid = ui.id(key);
    const b = ui.behavior(wid, r, false);
    if (b.double) v.* = 0 else if (b.held) {
        drag_acc += -ui.in.dy * ui.renderer.zoom * per_px;
        const whole = @trunc(drag_acc);
        if (whole != 0) {
            drag_acc -= whole;
            v.* = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(v.*)) + whole, @as(f32, @floatFromInt(lo)), @as(f32, @floatFromInt(hi))));
        }
    }
    var buf: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{s}{d}{s}", .{ if (lo < 0 and v.* > 0) "+" else "", v.*, unit }) catch "";
    ctl.display(ui, r.insetXY(0, @divFloor(r.h - ctl.displayHeight(false), 2)), s, .{ .align_ = .right, .flush = true, .color = if (ui.active == wid) ui_style.vfd_hi else ui_style.vfd });
    if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    menu.tip(ui, r, tip);
    _ = row.cutLeft(2);
}

/// Sub-step drag motion carried between frames.
var drag_acc: f32 = 0;

// ── Warp markers ─────────────────────────────────────────────────────

/// Where the window's handles are, so markers and hits leave them be.
const Handles = struct { xs: f32, xe: f32, in_x: f32, out_x: f32 };

const MarkDrag = struct {
    /// Which marker: its source second (stable while it moves on the beat
    /// axis; updated when it slides).
    sec: f64,
    slide: bool,
    mx: f32,
    beat: f64,
};
var mark_drag: ?MarkDrag = null;
/// The marker a right-click picked, by its source second.
var menu_sec: f64 = 0;
var menu_beat: f64 = 0;

fn markerIndex(clip: *const clip_mod.Clip, sec: f64) ?usize {
    for (clip.warp_markers.items, 0..) |mk, i| if (mk.sec == sec) return i;
    return null;
}

/// Content beat `cb` on the song's grid, unless ⌥ or the grid is off.
fn snapContent(clip: *const clip_mod.Clip, cb: f64, edit_snap: snap_mod.Setting) f64 {
    const div = edit_snap.beats() orelse return cb;
    if (c.rl.IsKeyDown(c.rl.KEY_LEFT_ALT) or c.rl.IsKeyDown(c.rl.KEY_RIGHT_ALT)) return cb;
    const song0 = clip.start_beat - clip.audio.offset_beats;
    return @round((song0 + cb) / div) * div - song0;
}

/// The strip above the waveform holds the markers: drag one along the
/// beats (the audio around it stretches), ⌘-drag to slide the audio under
/// it, double-click the strip to add one, right-click for more. A hit in
/// the waveform can be dragged too: it becomes a marker.
fn warpEdit(ui: *Ui, alloc: std.mem.Allocator, clip: *clip_mod.Clip, src: *const audio_pool_mod.Source, grid: c.rl.Rectangle, strip: c.rl.Rectangle, axis0: f64, hd: Handles, edit_snap: snap_mod.Setting, m: pane.Mouse, res: *Result) void {
    const source_sec = src.seconds();
    const rev = clip.audio.reversed;
    const cmd = c.rl.IsKeyDown(c.rl.KEY_LEFT_SUPER) or c.rl.IsKeyDown(c.rl.KEY_RIGHT_SUPER);
    const key = pane.keyFromIds(MARK_KEY, @intFromPtr(clip), 0);

    // ── Dragging ──
    if (mark_drag) |*d| {
        if (!pane.isDraggingKey(key) or !m.left_down) {
            if (pane.isDraggingKey(key)) pane.cancelDrag();
            mark_drag = null;
        } else if (markerIndex(clip, d.sec)) |i| {
            pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 3);
            const db = @as(f64, (m.x - d.mx) / view.px_per_beat);
            if (d.slide) {
                // The audio moves with the pointer; the marker keeps its beat.
                const map = warp_mod.Map.init(clip.warp_markers.items);
                const slope = map.slope(@min(i, clip.warp_markers.items.len - 2));
                const target = d.sec - db * slope;
                d.mx = m.x;
                warp_mod.slideMarker(clip, i, target);
                d.sec = clip.warp_markers.items[i].sec;
            } else {
                warp_mod.moveMarker(clip, i, snapContent(clip, d.beat + db, edit_snap));
            }
        } else mark_drag = null;
    }

    // ── The strip ──
    ui.rect(bridge.fromRl(strip), ui_style.well);
    const in_strip = pane.contains(strip, m.x, m.y);
    var hot: ?usize = null;
    var hot_d: f32 = 5;
    for (clip.warp_markers.items, 0..) |mk, i| {
        const x = beatToX(grid, mk.beat - axis0);
        if (in_strip and @abs(m.x - x) < hot_d) {
            hot_d = @abs(m.x - x);
            hot = i;
        }
    }
    for (clip.warp_markers.items, 0..) |mk, i| {
        const x = beatToX(grid, mk.beat - axis0);
        if (x < grid.x - 4 or x > grid.x + grid.width + 4) continue;
        const lit = (hot != null and hot.? == i) or (mark_drag != null and mark_drag.?.sec == mk.sec);
        const col = if (lit) ui_style.text else ui_style.text_dim;
        ui.rect(frect(@floor(x) - 2, strip.y + 2, 5, strip.height - 4), col);
        ui.rect(frect(@floor(x), grid.y, 1, grid.height), col.alpha(if (lit) 200 else 90));
    }
    if (hot != null) pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 2);

    // A hit under the pointer in the waveform, away from the handles.
    var hit_sec: ?f64 = null;
    const near_handle = @abs(m.x - hd.xs) <= 6 or @abs(m.x - hd.xe) <= 6 or (m.y < grid.y + 10 and (@abs(m.x - hd.in_x) <= 6 or @abs(m.x - hd.out_x) <= 6));
    if (mark_drag == null and !near_handle and pane.contains(grid, m.x, m.y) and !pane.hasActiveDrag()) {
        if (src.onsets()) |on| {
            const map = warp_mod.Map.init(clip.warp_markers.items);
            var best: f32 = 4;
            for (on) |s_fwd| {
                const s = if (rev) source_sec - s_fwd else s_fwd;
                const x = beatToX(grid, map.beatAt(s) - axis0);
                if (@abs(m.x - x) < best) {
                    best = @abs(m.x - x);
                    hit_sec = s;
                }
            }
        }
        if (hit_sec) |hs| {
            const x = beatToX(grid, warp_mod.Map.init(clip.warp_markers.items).beatAt(hs) - axis0);
            ui.rect(frect(@floor(x), grid.y, 1, grid.height), ui_style.text.alpha(120));
            pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 2);
        }
    }

    // ── Presses ──
    if (m.left_pressed and mark_drag == null and !pane.hasActiveDrag()) {
        if (hot) |i| {
            if (pane.tryStartDrag(key)) mark_drag = .{ .sec = clip.warp_markers.items[i].sec, .slide = cmd, .mx = m.x, .beat = clip.warp_markers.items[i].beat };
        } else if (hit_sec) |hs| {
            if (warp_mod.addMarkerAt(alloc, clip, hs) catch null) |i| if (pane.tryStartDrag(key)) {
                mark_drag = .{ .sec = clip.warp_markers.items[i].sec, .slide = cmd, .mx = m.x, .beat = clip.warp_markers.items[i].beat };
            };
        }
    }
    if (m.double_clicked and in_strip and hot == null) {
        const cb = snapContent(clip, xToBeat(grid, m.x) + axis0, edit_snap);
        _ = warp_mod.addMarker(alloc, clip, cb) catch null;
    }

    // ── Menus ──
    if (m.right_pressed and in_strip and hot != null) {
        menu_sec = clip.warp_markers.items[hot.?].sec;
        menu.openAt(MARK_MENU_KEY, ui.in.ix(), ui.in.iy());
    } else if (pane.contains(grid, m.x, m.y)) {
        if (menu.openContext(ui, WARP_MENU_KEY, bridge.fromRl(grid))) menu_beat = xToBeat(grid, m.x) + axis0;
    }
    const n = clip.warp_markers.items.len;
    const mk_items = [_]menu.Item{
        .{ .label = "Remove marker", .id = 1, .enabled = n > 2 },
        .{ .label = "Warp straight from here", .id = 2 },
        .{ .label = "Start the clip here", .id = 3 },
    };
    if (menu.pick(MARK_MENU_KEY, &mk_items)) |id| if (markerIndex(clip, menu_sec)) |i| switch (id) {
        1 => warp_mod.removeMarker(clip, i),
        2 => warp_mod.straightFrom(clip, i),
        3 => {
            const b = clip.warp_markers.items[i].beat;
            const end = clip.audio.offset_beats + clip.length_beats;
            if (b < end - MIN_WARP_BEATS) {
                clip.audio.offset_beats = b;
                clip.length_beats = end - b;
            }
        },
        else => {},
    };
    const has_hits = src.hits() != null;
    const w_items = [_]menu.Item{
        .{ .label = "Detect tempo", .id = 1, .enabled = has_hits and !rev },
        .{ .label = "Follow its beats (a take that drifts)", .id = 7, .enabled = has_hits and !rev },
        .{ .label = "Tempo \u{00D7}2", .id = 2 },
        .{ .label = "Tempo \u{00F7}2", .id = 3 },
        .{ .separator = true },
        .{ .label = "Add marker here", .id = 4 },
        .{ .label = "Quantize hits to grid", .id = 5, .enabled = has_hits and edit_snap.beats() != null },
        .{ .label = "Clear warp markers", .id = 6, .enabled = n > 2 },
        .{ .separator = true },
    } ++ clipItems(clip, has_hits);
    // The submenus, as the arrangement's (its commands go to main).
    if (menu.subOpen(WARP_MENU_KEY, 0)) |sub| {
        const ex = arrangement.extractItems(true);
        const te = arrangement.tempoItems(true);
        const items: []const menu.Item = if (sub == EXTRACT_SUB) &ex else &te;
        if (menu.subPick(WARP_MENU_KEY, 1, items)) |i| res.command = items[i].command;
    }
    if (menu.pick(WARP_MENU_KEY, &w_items)) |id| {
        const map = warp_mod.Map.init(clip.warp_markers.items);
        const bpm = map.bpmAt(clip.audio.offset_beats);
        switch (id) {
            1 => if (src.hits()) |h| {
                _ = warp_mod.detectAndFit(alloc, clip, h, source_sec) catch false;
            },
            2 => warp_mod.setTempo(clip, bpm * 2),
            3 => warp_mod.setTempo(clip, bpm / 2),
            4 => _ = warp_mod.addMarker(alloc, clip, snapContent(clip, menu_beat, edit_snap)) catch null,
            5 => if (src.hits()) |h| {
                // Reversed, the hits are mirrored in the clip's source.
                if (!rev) warp_mod.quantize(alloc, clip, h.sec, h.strength, 0.1, edit_snap.beats().?, clip.start_beat - clip.audio.offset_beats, 1) catch {};
            },
            6 => warp_mod.clearMarkers(alloc, clip) catch {},
            7 => if (src.hits()) |h| {
                _ = warp_mod.detectAndFollow(alloc, clip, h, source_sec) catch false;
            },
            else => res.command = clipCommand(id),
        }
    }
}

// The clip's own commands, the same in both menus (docs/31 §Menus); ids
// from CLIP_ID index CLIP_COMMANDS.
const CLIP_ID: u32 = 20;
const CLIP_COMMANDS = [_]menu.EditCommand{ .extract_groove, .reverse, .warp, .tune, .zoom_to_selection, .rename };

fn clipItems(clip: *const clip_mod.Clip, has_hits: bool) [12]menu.Item {
    const rev = clip.audio.reversed;
    return .{
        .{ .separator = true },
        .{ .label = "Extract groove", .id = CLIP_ID, .command = .extract_groove, .enabled = has_hits and !rev },
        .{ .label = "Extract", .id = EXTRACT_SUB, .submenu = true, .enabled = !rev },
        .{ .label = "Tempo from clip", .id = TEMPO_SUB, .submenu = true, .enabled = !rev },
        .{ .separator = true },
        .{ .label = "Reverse", .id = CLIP_ID + 1, .command = .reverse },
        .{ .label = if (clip.audio.warp) "Unwarp" else "Warp", .id = CLIP_ID + 2, .command = .warp },
        .{ .label = if (clip.audio.tune.on) "Untune" else "Tune", .id = CLIP_ID + 3, .command = .tune, .enabled = !rev },
        .{ .separator = true },
        .{ .label = "Zoom to selection", .id = CLIP_ID + 4, .command = .zoom_to_selection },
        .{ .separator = true },
        .{ .label = "Rename clip", .id = CLIP_ID + 5, .command = .rename },
    };
}

fn clipCommand(id: u32) menu.EditCommand {
    if (id < CLIP_ID or id >= CLIP_ID + CLIP_COMMANDS.len) return .none;
    return CLIP_COMMANDS[id - CLIP_ID];
}

/// An unwarped clip's menu: the clip's own commands.
fn plainMenu(ui: *Ui, grid: c.rl.Rectangle, clip: *const clip_mod.Clip, src: *const audio_pool_mod.Source, m: pane.Mouse, res: *Result) void {
    if (pane.contains(grid, m.x, m.y)) _ = menu.openContext(ui, PLAIN_MENU_KEY, bridge.fromRl(grid));
    const tail = clipItems(clip, src.hits() != null);
    const items = tail[1..];
    if (menu.subOpen(PLAIN_MENU_KEY, 0)) |sub| {
        const ex = arrangement.extractItems(false);
        const te = arrangement.tempoItems(false);
        const subs: []const menu.Item = if (sub == EXTRACT_SUB) &ex else &te;
        if (menu.subPick(PLAIN_MENU_KEY, 1, subs)) |i| res.command = subs[i].command;
    }
    if (menu.pick(PLAIN_MENU_KEY, items)) |id| res.command = clipCommand(id);
}

// ── Axis helpers ─────────────────────────────────────────────────────

fn beatToX(grid: c.rl.Rectangle, beat: f64) f32 {
    return grid.x + @as(f32, @floatCast(beat)) * view.px_per_beat - view.scroll_x;
}
fn xToBeat(grid: c.rl.Rectangle, x: f32) f64 {
    return @as(f64, (x - grid.x + view.scroll_x) / view.px_per_beat);
}
fn beatAtX(grid: c.rl.Rectangle, x: f32) f64 {
    return @max(0, xToBeat(grid, x));
}

fn fitPx(grid: c.rl.Rectangle, source_beats: f64) f32 {
    return @max(2.0, grid.width / @as(f32, @floatCast(@max(0.001, source_beats))));
}

fn clampView(grid: c.rl.Rectangle, source_beats: f64) void {
    const min_px = fitPx(grid, source_beats);
    view.px_per_beat = std.math.clamp(view.px_per_beat, min_px, @max(min_px, PX_PER_BEAT_MAX));
    const content_w = @as(f32, @floatCast(source_beats)) * view.px_per_beat;
    const max_sx = @max(0, content_w - grid.width);
    view.scroll_x = std.math.clamp(view.scroll_x, 0, max_sx);
}

fn limits(grid: c.rl.Rectangle, source_beats: f64) timeline.Limits {
    const min_px = fitPx(grid, source_beats);
    return .{ .min_ppb = min_px, .max_ppb = @max(min_px, PX_PER_BEAT_MAX), .vertical = false };
}

/// Song bars across the axis: the song's beat 0 sits at axis beat `grid0`.
fn axis(grid: c.rl.Rectangle) timeline.Axis {
    return .{ .view = &view, .x0 = grid.x, .origin = -grid0, .meter = cur_meter };
}

// ── Drawing ──────────────────────────────────────────────────────────

fn ipx(v: f32) i32 {
    return @intFromFloat(@floor(v));
}

fn frect(x: f32, y: f32, w: f32, h: f32) Rect {
    const x0 = ipx(x);
    const y0 = ipx(y);
    return Rect.xywh(x0, y0, ipx(x + w) - x0, ipx(y + h) - y0);
}

/// Shade the attenuated wedge of a fade as per-column bars (a filled
/// triangle, no AA). For a fade-in the shading is tall at the left (silent)
/// edge and shrinks to nothing; mirrored for a fade-out.
fn shadeFade(ui: *Ui, grid: c.rl.Rectangle, x0: f32, x1: f32, fade_in: bool) void {
    const lo = @max(@min(x0, x1), grid.x);
    const hi = @min(@max(x0, x1), grid.x + grid.width);
    const span = x1 - x0;
    if (hi <= lo or @abs(span) < 1) return;
    const col = ui_style.chassis.alpha(128);
    var x = @floor(lo);
    while (x < hi) : (x += 1) {
        const p = std.math.clamp((x - x0) / span, 0, 1); // 0 at x0 → 1 at x1
        const atten: f32 = if (fade_in) 1 - p else p;
        const h = grid.height * atten;
        if (h >= 1) ui.rect(frect(x, grid.y, 1, h), col);
    }
}

fn drawOverview(ui: *Ui, strip: c.rl.Rectangle, grid: c.rl.Rectangle, src: *const audio_pool_mod.Source, track_color: ui_style.Color, source_beats: f64, rev: bool, play: ?f64, m: pane.Mouse) void {
    const inner_r = ui.well(bridge.fromRl(strip), ui_style.well);
    if (inner_r.w < 2 or inner_r.h < 2) return;
    surf.waveformDir(ui, inner_r, &src.cache, 0, @floatFromInt(src.cache.sample_count), track_color.mix(ui_style.well, 0.35), rev);
    minimap.run(ui, bridge.toRl(inner_r), &view, .{ 0, source_beats }, grid.width, limits(grid, source_beats), play, m, OV_KEY, c.rl.GetTime());
}

// ── Handles ──────────────────────────────────────────────────────────

const EDGE_GRAB: f32 = 4;
const FADE_STRIP: f32 = 9;
const FADE_BOX: f32 = 7;

/// Window edge: a full-height green line with a tab on top; 2px while hot.
fn edgeHandle(ui: *Ui, clip: *clip_mod.Clip, area: c.rl.Rectangle, x: f32, salt: u64, id: u64, m: pane.Mouse) ?f32 {
    const key = pane.keyFromIds(salt, @intFromPtr(clip), id);
    const dragging = pane.isDraggingKey(key);
    // Reserve the top strip for fade handles sitting on the same x.
    const hot = pane.contains(area, m.x, m.y) and @abs(m.x - x) <= EDGE_GRAB and m.y > area.y + FADE_STRIP;
    var out: ?f32 = null;
    if (dragging) {
        if (m.left_down) out = std.math.clamp(m.x, area.x, area.x + area.width) else pane.cancelDrag();
    } else if (hot and m.left_pressed and !pane.hasActiveDrag()) {
        _ = pane.tryStartDrag(key);
    }
    if (hot or dragging) pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 2);
    const lw: f32 = if (hot or dragging) 2 else 1;
    ui.rect(frect(x, area.y, lw, area.height), ui_style.play);
    ui.rect(frect(x - 3, area.y, 7, 4), ui_style.play);
    return out;
}

/// Fade handle: a small square on the fade's knee, in the top strip.
fn fadeHandle(ui: *Ui, clip: *clip_mod.Clip, area: c.rl.Rectangle, x: f32, salt: u64, id: u64, m: pane.Mouse) ?f32 {
    const box = pane.rect(x - @floor(FADE_BOX / 2), area.y, FADE_BOX, FADE_BOX);
    const key = pane.keyFromIds(salt, @intFromPtr(clip), id);
    const dragging = pane.isDraggingKey(key);
    const hot = pane.contains(box, m.x, m.y);
    var out: ?f32 = null;
    if (dragging) {
        if (m.left_down) out = std.math.clamp(m.x, area.x, area.x + area.width) else pane.cancelDrag();
    } else if (hot and m.left_pressed and !pane.hasActiveDrag()) {
        _ = pane.tryStartDrag(key);
    }
    if (hot or dragging) pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 3);
    const br = frect(box.x, box.y, box.width, box.height);
    ui.rect(br, ui_style.edge);
    ui.rect(br.inset(1), if (hot or dragging) ui_style.text else ui_style.text_dim);
    return out;
}

// ── Resolve / title ──────────────────────────────────────────────────

const Resolved = struct { clip: *clip_mod.Clip, color: c.rl.Color };

fn resolveAudioClip(tracks: []track_mod.Track, selected: ?ClipRef) ?Resolved {
    const s = selected orelse return null;
    if (s.track >= tracks.len) return null;
    const t = &tracks[s.track];
    if (s.clip >= t.clips.items.len) return null;
    const clip = &t.clips.items[s.clip];
    if (!clip.isAudio()) return null;
    return .{ .clip = clip, .color = t.color };
}

const VoiceTool = enum { pitch, gain, time };
var voice_tool: VoiceTool = .pitch;
var show_roll = true;
const VoiceDrag = struct {
    key: u64,
    tool: VoiceTool,
    start: tune_mod.Edit,
    pitch: u8,
    mx: f32,
    my: f32,
    step: f32,
    sec: f64,
    beat: f64,
    other: f64,
    anchor: f64,
    original: u8,
    moved: bool = false,
};
var voice_drag: ?VoiceDrag = null;
var roll_hint: [100]u8 = undefined;
var hint_len: usize = 0;
fn rollTools(ui: *Ui, row: *Rect) void {
    _ = row.cutLeft(6);
    const toggle = row.cutLeft(46);
    _ = ctl.button(ui, toggle, "roll", &show_roll, .{ .kind = .latch, .label = "ROLL", .led = ui_style.accent, .flush = true });
    menu.tip(ui, toggle, "Show detected notes on piano keys or inspect the pitch trace");
    if (!show_roll) return;
    inline for (.{ VoiceTool.pitch, VoiceTool.gain, VoiceTool.time }, .{ "PITCH", "DB", "TIME" }, .{ 52, 34, 46 }) |tool, label, width| {
        var on = voice_tool == tool;
        const r = row.cutLeft(width);
        if (ctl.button(ui, r, label, &on, .{ .kind = .latch, .label = label, .led = ui_style.accent, .flush = true })) voice_tool = tool;
        menu.tip(ui, r, switch (tool) {
            .pitch => "Drag a note up or down. Shift-drag for gain. Double-click to reset pitch and gain.",
            .gain => "Drag up or down to adjust one note from -24 to +12 dB",
            .time => "Drag the near end of a note in time. Enables Warp. Option bypasses snap.",
        });
    }
    if (row.w > 80) {
        _ = row.cutLeft(6);
        ui.textIn(&ui.fonts.legend, row.*, if (hint_len > 0) roll_hint[0..hint_len] else switch (voice_tool) {
            .pitch => "DRAG PITCH    SHIFT GAIN",
            .time => "DRAG EITHER EDGE",
            .gain => "DRAG NOTE GAIN",
        }, ui_style.text_dim, .left, true);
    }
}
fn moveVoice(ui_key: u64, m: pane.Mouse, clip: *clip_mod.Clip, alloc: std.mem.Allocator, tmap: *const tempo_mod.TempoMap, seconds: f64, edit_snap: snap_mod.Setting) void {
    const d = if (voice_drag) |*drag| drag else return;
    if (d.key != ui_key or !pane.isDraggingKey(d.key) or !m.left_down or !show_roll or !clip.audio.tune.on) {
        if (pane.isDraggingKey(d.key)) pane.cancelDrag();
        voice_drag = null;
        return;
    }
    const dy = d.my - m.y;
    if (d.tool == .time) {
        if (!d.moved and @abs(m.x - d.mx) < 3) return;
        if (!clip.audio.warp) {
            warp_mod.warpOn(alloc, clip, tmap, seconds, null) catch return;
            clip.audio.mode = .voice;
        }
        if (!warp_mod.valid(clip.warp_markers.items)) return;
        if (!d.moved) {
            const idx = (warp_mod.pinNoteEdge(alloc, clip, d.sec, d.other, d.anchor) catch return) orelse return;
            d.sec = clip.warp_markers.items[idx].sec;
            d.beat = clip.warp_markers.items[idx].beat;
            d.moved = true;
        }
        const idx = markerIndex(clip, d.sec) orelse return;
        const b = snapContent(clip, d.beat + @as(f64, (m.x - d.mx) / view.px_per_beat), edit_snap);
        warp_mod.moveMarker(clip, idx, b);
        return;
    }
    if (@abs(dy) < 2 and !d.moved) return;
    d.moved = true;
    var e = d.start;
    if (d.tool == .gain) {
        e.db = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(e.db)) + @round(dy / 4), -24, 12));
    } else {
        const delta = @round(dy / d.step);
        if (delta != 0) {
            const base: f32 = @floatFromInt(d.original);
            e.target = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(d.pitch)) + delta, @max(1, base - 12), @min(127, base + 12)));
        }
    }
    tune_mod.put(alloc, &clip.tune_edits, e) catch return;
}

const VoiceAxis = struct {
    grid: c.rl.Rectangle,
    wm: ?warp_mod.Map,
    zero: f64,
    spb: f64,
    fn x(self: VoiceAxis, s: f64) f32 {
        return beatToX(self.grid, if (self.wm) |wm| wm.beatAt(s) - self.zero else s / self.spb);
    }
    fn sec(self: VoiceAxis, px: f32) f64 {
        const b = xToBeat(self.grid, px);
        return if (self.wm) |wm| wm.secAt(b + self.zero) else b * self.spb;
    }
};
fn drawRoll(ui: *Ui, g: c.rl.Rectangle, src: *const audio_pool_mod.Source, clip: *clip_mod.Clip, ax: VoiceAxis, m: pane.Mouse, alloc: std.mem.Allocator, key: u64, col: ui_style.Color) void {
    const tn = src.tuning() orelse return;
    const notes = tn.regions.notes;
    const xmin = g.x;
    const xmax = xmin + g.width;
    const from = ax.sec(xmin);
    const to = ax.sec(xmax);
    var a: usize = 0;
    var b = notes.len;
    while (a < b) {
        const j = (a + b) / 2;
        if (notes[j].end <= from) a = j + 1 else b = j;
    }
    var lo: i32 = 128;
    var hi: i32 = 0;
    for (notes[a..]) |n| {
        if (n.sec >= to) break;
        if (tune_mod.editAt(clip.tune_edits.items, tune_mod.Edit.fromNote(n).start)) |e| if (e.target != 0) {
            lo = @min(lo, e.target);
            hi = @max(hi, e.target);
        };
        lo = @min(lo, n.pitch);
        hi = @max(hi, n.pitch);
    }
    if (lo > hi) {
        ui.textIn(&ui.fonts.legend, bridge.fromRl(g), "NO VOICED NOTES", ui_style.text_dim, .center, true);
        return;
    }
    const span = @max(13, hi - lo + 5);
    lo -= @divFloor(span - (hi - lo + 1), 2);
    const step = g.height / @as(f32, @floatFromInt(span));
    const set = clip.audio.tune;
    var k: i32 = 0;
    while (k < span) : (k += 1) {
        const p = lo + k;
        if (p < 0 or p > 127) continue;
        const y = g.y + g.height - @as(f32, @floatFromInt(k + 1)) * step;
        const black = clip_editor.isBlackKey(@intCast(p));
        const pc: u4 = @intCast(@mod(p - @as(i32, set.key), 12));
        const in_scale = (set.scale.mask() & (@as(u12, 1) << pc)) != 0;
        if (black or !in_scale) ui.rect(frect(xmin, y, g.width, step), ui_style.well.alpha(if (in_scale) 72 else 125));
        if (pc == 0) ui.rect(frect(xmin, y + step - 1, g.width, 1), ui_style.text_dim.alpha(72));
        ui.rect(frect(xmin - 36, y, 35, @max(1, step - 1)), if (black) ui_style.well else ui_style.face_hi);
        if (step >= 11 or @mod(p, 12) == 0) {
            var buf: [8]u8 = undefined;
            ui.textIn(&ui.fonts.legend, frect(xmin - 36, y, 35, step), clip_editor.keyName(&buf, @intCast(p)), if (in_scale) ui_style.text else ui_style.text_mute, .center, true);
        }
    }
    const rate = src.sample.sample_rate;
    const cache = src.waves().mid;
    for (notes[a..], a..) |n, ni| {
        if (n.sec >= to) break;
        const x0 = ax.x(n.sec);
        const x1 = ax.x(n.end);
        const left = @max(xmin, x0);
        const right = @min(xmax, x1);
        if (right <= left) continue;
        const region = tune_mod.Edit.fromNote(n);
        const e = tune_mod.editAt(clip.tune_edits.items, region.start) orelse region;
        const target: u8 = if (e.target != 0) e.target else @intFromFloat(std.math.clamp(tune_mod.snap(@floatFromInt(n.pitch), set.key, set.scale.mask()), 1, 127));
        const top = g.y + g.height - @as(f32, @floatFromInt(@as(i32, target) - lo + 1)) * step;
        const h = @max(2, step - 1);
        const y = std.math.clamp(top, g.y, g.y + @max(0, g.height - h));
        const hot = m.x >= left and m.x < right and m.y >= y and m.y < y + h;
        const active = if (voice_drag) |d| d.key == key and d.start.start == region.start else false;
        const ink = if (active) ui_style.accent else if (hot) ui_style.text else col;
        const width = @max(1, right - left - 1);
        ui.rect(frect(left, y, width, h), ui_style.well.mix(ink, if (e.target != 0 or e.db != 0) 0.5 else 0.32));
        ui.rect(frect(left, y, width, 1), ink);
        const center = y + h * 0.5;
        var px = left;
        const amp = @exp2(@as(f32, @floatFromInt(e.db)) / 6.0206);
        while (px < left + width) : (px += 1) {
            const s0 = @max(0, ax.sec(px) * rate);
            const s1 = @max(s0 + 1, ax.sec(px + 1) * rate);
            const peak = cache.rangePeak(s0, s1, s1 - s0);
            const sh = @min(h * 0.44, h * 0.61 * amp * @as(f32, @floatCast(@max(@abs(peak.min), @abs(peak.max)))));
            ui.rect(frect(px, center - sh, 1, @max(1, 2 * sh)), ink.alpha(170));
        }
        // The source pitch stays visible behind a manual correction.
        if (e.target != 0 and e.target != n.pitch) {
            const orig_y = g.y + g.height - (@as(f32, @floatFromInt(@as(i32, n.pitch) - lo)) + 0.5) * step;
            ui.rect(frect(left, orig_y, width, 1), col.alpha(120));
            ui.rect(frect(left, @min(center, orig_y), 1, @abs(center - orig_y)), col.alpha(120));
        }
        if (voice_tool == .time and width > 9) {
            ui.rect(frect(left, y, 2, h), ink);
            ui.rect(frect(left + width - 2, y, 2, h), ink);
        }
        if (hot or active) {
            var buf: [8]u8 = undefined;
            hint_len = (std.fmt.bufPrint(&roll_hint, "{s}   {d} dB   {d:.0} ms", .{ clip_editor.keyName(&buf, target), e.db, (x1 - x0) / view.px_per_beat * @as(f32, @floatCast(ax.spb)) * 1000 }) catch unreachable).len;
            pane.requestCursor(if (voice_tool == .time) c.rl.MOUSE_CURSOR_RESIZE_EW else c.rl.MOUSE_CURSOR_RESIZE_NS, 3);
        }
        if (hot and m.double_clicked and voice_tool != .time) {
            tune_mod.put(alloc, &clip.tune_edits, region) catch {};
            if (pane.isDraggingKey(key)) pane.cancelDrag();
            voice_drag = null;
        } else if (hot and m.left_pressed and !pane.hasActiveDrag() and pane.tryStartDrag(key)) {
            const first = m.x < (x0 + x1) * 0.5;
            const anchor = if (first) (if (ni == 0) 0 else notes[ni - 1].sec) else (if (ni + 1 < notes.len) notes[ni + 1].end else src.seconds());
            voice_drag = .{ .key = key, .start = e, .anchor = anchor, .original = n.pitch, .pitch = target, .mx = m.x, .my = m.y, .step = @max(3, step), .tool = if (gesture.mods().shift) .gain else voice_tool, .sec = if (first) n.sec else n.end, .other = if (first) n.end else n.sec, .beat = 0 };
        }
    }
}
