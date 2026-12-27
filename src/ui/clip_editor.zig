//! Piano-roll clip editor.
//!
//! Modes:
//!   • select — click a note to select, shift-click to
//!     toggle, drag empty area to box-select, drag a note to move all
//!     selected notes, drag a note's right edge to resize.
//!   • draw (default) — drag on empty grid to create a note.
//!   • chord — draw a group of selected notes with one gesture.
//!   • Double-click an existing note to delete it in any tool.
//!
//! Focused shortcuts:
//!   • Delete / Backspace → remove selected notes
//!   • Arrow keys         → nudge selected notes
//!   • Shift+Up/Down     → move selected notes by octave
//!   • Q / H / S          → quantize / humanize / snap to scale
//!   • Pinch              → horizontal zoom around mouse
//!   • Shift+Wheel        → horizontal scroll
//!
//! Visuals:
//!   • Clip-end line in red + a dimmed overlay past the clip length
//!   • Selected notes get a bright border
//!   • Box-select drag shows a rubber band

const std = @import("std");
const c = @import("../c.zig");
const pane = @import("pane_input.zig");
const menu = @import("menu.zig");
const bridge = @import("bridge.zig");
const ui_core = @import("core.zig");
const ui_style = @import("style.zig");
const ctl = @import("controls.zig");
const Ui = ui_core.Ui;
const Rect = ui_core.Rect;
const snap_mod = @import("snap.zig");
const groove_mod = @import("../groove.zig");
const track_mod = @import("../track.zig");
const machine_mod = @import("../machine.zig");
const automation = @import("../automation.zig");
const auto_lane = @import("automation_lane.zig");
const lane_targets = @import("lane_targets.zig");
const timeline = @import("timeline.zig");
const gesture = @import("gesture.zig");
const musical_keys = @import("musical_keys.zig");
const clip_mod = @import("../clip.zig");
const Clip = clip_mod.Clip;
const Note = clip_mod.Note;
const ClipRef = clip_mod.ClipRef;
const meter_mod = @import("../meter.zig");

// ── Grid constants ───────────────────────────────────────────────────

// Active machine's note map (drum machines): mapped rows render as
// labelled lanes, the rest dim out. Set per frame from the resolved
// track's machine; empty = chromatic roll.
var note_map: []const machine_mod.NoteLabel = &.{};

fn mapLabel(pitch: u8) ?[*:0]const u8 {
    for (note_map) |*nl| {
        if (nl.pitch == pitch) return nl.labelZ();
    }
    return null;
}

const KEY_LO: u8 = 12; // C0 (bottom row)
const KEY_HI: u8 = 119; // B8 (top row; inclusive)

// Drum rolls can fold down to fewer lanes: the kit's mapped keys (KIT), or
// only the keys this clip has notes on (CLIP). Row r is then the r-th lane
// from the top. collapsed_pitches is rebuilt each frame, highest first.
pub const Fold = enum { all, kit, clip };
pub var fold: Fold = .kit;
var collapsed_pitches: [128]u8 = undefined;
var collapsed_count: usize = 0;

fn collapsed() bool {
    return fold != .all and collapsed_count > 0;
}

/// The lanes of a fold: KIT keeps the mapped keys plus any key the clip has
/// notes on, so notes on a key the kit doesn't map stay visible and
/// editable; CLIP keeps only the keys with notes (an empty clip shows the
/// kit, there being nothing else to go by). Highest first, into `out`.
fn lanesFor(which: Fold, map: []const machine_mod.NoteLabel, notes: []const Note, out: *[128]u8) usize {
    var seen: [128]bool = @splat(false);
    var any_note = false;
    for (notes) |n| {
        seen[n.pitch & 127] = true;
        any_note = true;
    }
    if (map.len > 0 and (which == .kit or (which == .clip and !any_note)))
        for (map) |*nl| {
            seen[nl.pitch & 127] = true;
        };
    var count: usize = 0;
    var p: usize = 128;
    while (p > 0) {
        p -= 1;
        if (seen[p]) {
            out[count] = @intCast(p);
            count += 1;
        }
    }
    return count;
}

fn setNoteMap(map: []const machine_mod.NoteLabel, clip: ?*const Clip) void {
    if ((note_map.len == 0) != (map.len == 0)) refit_rows = true;
    note_map = map;
    if (map.len == 0) {
        collapsed_count = 0;
        return;
    }
    // A drag keeps the lanes it began with, so they don't shift under it.
    if (fold == .clip and pane.hasActiveDrag() and collapsed_count > 0) return;
    const notes: []const Note = if (clip) |cl| cl.notes() else &.{};
    collapsed_count = lanesFor(fold, map, notes, &collapsed_pitches);
}

fn rowCount() u32 {
    return if (collapsed()) @intCast(collapsed_count) else @as(u32, KEY_HI) - KEY_LO + 1;
}

/// The row a pitch sits on (0 = top), or null when it's folded away.
fn rowOf(pitch: u8) ?i32 {
    if (!collapsed()) return @as(i32, KEY_HI) - @as(i32, pitch);
    for (collapsed_pitches[0..collapsed_count], 0..) |cp, i| if (cp == pitch) return @intCast(i);
    return null;
}

fn pitchOfRow(row: i32) ?u8 {
    if (row < 0) return null;
    if (collapsed()) return if (row < collapsed_count) collapsed_pitches[@intCast(row)] else null;
    const p = @as(i32, KEY_HI) - row;
    return if (p < KEY_LO) null else @intCast(p);
}

// ── Feel & key state (persistent across the session) ─────────────────
//
// key_root + scale constrain edits and shade the in-key rows. scale_idx 0
// is Off (chromatic).

pub var key_root: u8 = 0; // 0=C .. 11=B
pub var scale_idx: usize = 0;

const Scale = struct {
    name: [*:0]const u8,
    // Bit i set = semitone i above the root is in the scale.
    mask: u12,
};

const SCALES = [_]Scale{
    .{ .name = "Off", .mask = 0b111111111111 }, // chromatic — no constraint
    .{ .name = "Major", .mask = 0b101010110101 },
    .{ .name = "Minor", .mask = 0b010110101101 }, // natural minor
    .{ .name = "Dorian", .mask = 0b011010101101 },
    .{ .name = "Phrygian", .mask = 0b010110101011 },
    .{ .name = "Mixolyd", .mask = 0b011010110101 },
    .{ .name = "Penta", .mask = 0b001010010101 }, // major pentatonic
    .{ .name = "MinPenta", .mask = 0b010010101001 },
    .{ .name = "Harm.Min", .mask = 0b100110101101 },
};

const ROOT_NAMES = [_][*:0]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// The key for musical typing: the picker's root and scale (docs/40).
pub fn keyScale() musical_keys.Scale {
    const si = if (scale_idx < SCALES.len) scale_idx else 0;
    return .{ .root = key_root % 12, .mask = SCALES[si].mask, .on = si > 0 };
}

fn scaleActive() bool {
    return scale_idx > 0 and scale_idx < SCALES.len and note_map.len == 0;
}

fn inScale(pitch: u8) bool {
    if (!scaleActive()) return true;
    const degree: u4 = @intCast((@as(u8, pitch) + 12 - (key_root % 12)) % 12);
    return (SCALES[scale_idx].mask >> degree) & 1 == 1;
}

fn isRootPitch(pitch: u8) bool {
    return scaleActive() and (pitch % 12) == (key_root % 12);
}

// Nearest in-scale pitch (search outward; falls back to the input).
fn snapPitchToScale(pitch: u8) u8 {
    if (!scaleActive()) return pitch;
    if (inScale(pitch)) return pitch;
    var off: i32 = 1;
    while (off <= 6) : (off += 1) {
        const up = @as(i32, pitch) + off;
        if (up <= 127 and inScale(@intCast(up))) return @intCast(up);
        const dn = @as(i32, pitch) - off;
        if (dn >= 0 and inScale(@intCast(dn))) return @intCast(dn);
    }
    return pitch;
}
/// The key column's width: the piano's, or with a kit's lane names wide
/// enough for the longest (and the key name beside it).
var gutter_w: f32 = 32;
const GUTTER_MAX: f32 = 160;

fn keyboardW() f32 {
    return gutter_w;
}

/// Size the gutter to the lane names (the legend face, 3 px before, the key
/// name's 26 px after).
fn sizeGutter(ui: *Ui) void {
    var w: i32 = 32;
    for (note_map) |*nl| w = @max(w, ui.fonts.legend.measure(nl.labelSlice()) + 3 + 26);
    gutter_w = @min(@as(f32, @floatFromInt(w)), GUTTER_MAX);
}
fn rulerH() f32 {
    return 16;
}
const MIN_NOTE_BEATS: f64 = 0.25;
const MIN_FINE_NOTE_BEATS: f64 = 0.0625;
const DEFAULT_NOTE_BEATS: f64 = 0.5;
const PX_PER_BEAT_MAX: f32 = 768;
const ROW_H_MIN: f32 = 6;
const ROW_H_MAX: f32 = 24;

// ── Module state ─────────────────────────────────────────────────────

const Mode = enum { select, draw, chord };
const shapes = [_][]const u8{ "AUTO", "MAJ", "MIN", "DIM", "SUS2", "SUS4", "7", "MAJ7", "MIN7", "ADD9", "COMP" };
const intervals = [_][]const u8{ &.{ 0, 4, 7 }, &.{ 0, 4, 7 }, &.{ 0, 3, 7 }, &.{ 0, 3, 6 }, &.{ 0, 2, 7 }, &.{ 0, 5, 7 }, &.{ 0, 4, 7, 10 }, &.{ 0, 4, 7, 11 }, &.{ 0, 3, 7, 10 }, &.{ 0, 4, 7, 14 } };
var shape: u8 = 0;

const comp = @import("comp.zig");
const Voicing = comp.Voicing;
const comp_shape = shapes.len - 1;
var alternative: usize = 0;
var drawn_tones = Voicing{};
var excluded: [MAX_SHOWN]u32 = @splat(0);
var hover_mask: u128 = 0;
var hover_since: f64 = 0;

fn composing() bool {
    return mode == .chord and shape == comp_shape and note_map.len == 0;
}

fn excludedGuide(uid: u32) bool {
    return uid != 0 and std.mem.indexOfScalar(u32, &excluded, uid) != null;
}

fn toggleGuide(uid: u32) void {
    const i = std.mem.indexOfScalar(u32, &excluded, uid) orelse std.mem.indexOfScalar(u32, &excluded, 0) orelse return;
    excluded[i] = if (excluded[i] == 0) uid else 0;
}

fn guideAt(tracks: []track_mod.Track, clip: *const Clip, beat: f64) comp.Guide {
    var g = comp.Guide{};
    const song = clip.start_beat + beat;
    for (shown[0..shown_n]) |ref| {
        const other = clipAt(tracks, ref);
        if (other == clip or excludedGuide(other.uid)) continue;
        const local = song - other.start_beat;
        if (local < 0 or local >= other.length_beats) continue;
        for (other.notes()) |n| {
            if (n.chance > 0 and n.start_beat <= local and local < n.start_beat + n.length_beats) g.add(n.pitch);
        }
    }
    if (scaleActive()) {
        g.scale = 0;
        for (0..12) |p| if (inScale(@intCast(p))) {
            g.scale |= comp.bit(@intCast(p));
        };
    }
    var prev: f64 = -std.math.inf(f64);
    for (clip.notes()) |n| {
        if (n.start_beat >= beat or n.start_beat < prev or n.chance == 0) continue;
        if (n.start_beat > prev) {
            g.previous = 0;
            prev = n.start_beat;
        }
        g.previous |= @as(u128,1) << @intCast(n.pitch);
    }
    return g;
}

fn previewComp(ui: *Ui, grid: c.rl.Rectangle, m: pane.Mouse, name: []const u8) void {
    var buf: [64]u8 = undefined;
    const label = if (std.mem.startsWith(u8, name, "AUTO")) name else std.fmt.bufPrint(&buf, "{s}  {d}/{d}", .{ name, alternative + 1, comp.alternatives }) catch name;
    const area = bridge.fromRl(grid);
    const w = ui.fonts.legend.measure(label) + 10;
    const x = std.math.clamp(ipx(m.x) + 14, area.x, @max(area.x, area.right() - w));
    const y = if (ipx(m.y) > area.y + 24) ipx(m.y) - 21 else ipx(m.y) + 6;
    const tag = Rect.xywh(x, y, w, 16);
    ui.rect(tag, ui_style.well);
    ui.textIn(&ui.fonts.legend, tag, label, ui_style.accent, .center, true);
}

/// Dev startup for a multi-track comping study.
pub fn startCompStudy() void {
    mode = .chord;
    shape = comp_shape;
    alternative = 0;
    key_root = 0;
    scale_idx = 1;
    excluded = @splat(0);
    view.row_h = ROW_H_MIN;
    initialized_scroll = false;
}

fn voicing(root: u8) Voicing {
    var v = Voicing{};
    const fixed = if (shape == comp_shape) 0 else shape;
    const steps: []const u8 = if (mode == .chord and note_map.len == 0) intervals[fixed] else &.{0};
    var p = root;
    for (steps, 0..) |step, i| {
        if (fixed == 0 and scaleActive() and i > 0) {
            // Stack alternate scale degrees above the snapped root.
            for (0..2) |_| {
                p += 1;
                while (p <= KEY_HI and !inScale(p)) p += 1;
            }
        } else p = root + step;
        if (p > KEY_HI and i > 0) break;
        v.pitches[v.count] = p;
        v.count += 1;
    }
    return v;
}

fn insertVoicing(clip: *Clip, alloc: std.mem.Allocator, v: Voicing, start: f64, len: f64) !void {
    const first = clip.notes().len;
    try clip.note_storage.ensureUnusedCapacity(alloc, v.count);
    clip.deselectAll();
    for (v.pitches[0..v.count]) |p| {
        try clip.addNote(alloc, .{ .pitch = p, .start_beat = start, .length_beats = len, .selected = true });
    }
    just_drawn = first;
}

const FollowMode = enum { off, page, smooth };
var follow_mode: FollowMode = .smooth;
var follow_paused = false;

var mode: Mode = .draw;
var view = timeline.View{ .px_per_beat = 24, .row_h = 10 };
var minimap: timeline.Overview = .{};
var vbar: timeline.Scrollbar = .{};
var scrub: timeline.Scrub = .{};
const SCRUB_KEY: u64 = 0x5C2B_C11E_0000_0001;
/// Zoom to the selection on the next frame (Z).
var zoom_req = false;

// ── Several clips (docs/31 §Multi-clip editing) ──────────────────────

const MAX_SHOWN = 16;
const TAB_H: i32 = 16;
/// The clips the editor shows: the edited one and the other selected
/// note clips, by start. One unless several are selected.
var shown: [MAX_SHOWN]ClipRef = undefined;
var shown_n: usize = 0;
/// The beats the editor spans, in the edited clip's beats: the clip, or
/// every shown clip from the first's start to the last's end.
var view_span: [2]f64 = .{ 0, 1 };
/// The shown set last frame, to keep the view when the focus moves
/// within it, and the edited clip's start then.
var prev_shown: [MAX_SHOWN]ClipRef = undefined;
var prev_shown_n: usize = 0;
var prev_start: f64 = 0;

fn gatherShown(tracks: []track_mod.Track, focus: ClipRef, clip: *const Clip) void {
    @memcpy(prev_shown[0..shown_n], shown[0..shown_n]);
    prev_shown_n = shown_n;
    shown[0] = focus;
    shown_n = 1;
    view_span = .{ 0, clipLen(clip.length_beats) };
    // A track with its own tempo counts in its own beats: alone.
    if (cur_rate != 1) return;
    for (tracks, 0..) |*t, ti| {
        if (t.time.rate() != 1) continue;
        for (t.clips.items, 0..) |*o, ci| {
            if (!o.selected or o.isAudio() or (ti == focus.track and ci == focus.clip)) continue;
            if (shown_n >= MAX_SHOWN) break;
            shown[shown_n] = .{ .track = @intCast(ti), .clip = @intCast(ci) };
            shown_n += 1;
            view_span[0] = @min(view_span[0], o.start_beat - clip.start_beat);
            view_span[1] = @max(view_span[1], o.start_beat + o.length_beats - clip.start_beat);
        }
    }
    for (&excluded) |*uid| {
        if (uid.* == 0) continue;
        for (shown[0..shown_n]) |ref| {
            if (clipAt(tracks, ref).uid == uid.*) break;
        } else uid.* = 0;
    }
    if (shown_n < 2) return;
    const Ctx = struct { tracks: []track_mod.Track };
    std.mem.sort(ClipRef, shown[0..shown_n], Ctx{ .tracks = tracks }, struct {
        fn lt(cx: Ctx, a: ClipRef, b: ClipRef) bool {
            const sa = cx.tracks[a.track].clips.items[a.clip].start_beat;
            const sb = cx.tracks[b.track].clips.items[b.clip].start_beat;
            return if (sa != sb) sa < sb else a.track < b.track;
        }
    }.lt);
}

fn wasShown(ref: ClipRef) bool {
    for (prev_shown[0..prev_shown_n]) |p| if (p.track == ref.track and p.clip == ref.clip) return true;
    return false;
}

fn clipAt(tracks: []track_mod.Track, ref: ClipRef) *const Clip {
    return &tracks[ref.track].clips.items[ref.clip];
}

fn colorOf(t: *const track_mod.Track) ui_style.Color {
    return ui_style.nearestTrack(.{ .r = t.color.r, .g = t.color.g, .b = t.color.b });
}

/// A tab per shown clip, in its track's color; the edited one lit.
fn drawTabs(ui: *Ui, r: Rect, tracks: []track_mod.Track, focus: ClipRef) ?ClipRef {
    var row = ui.plate(r, .{});
    const w = @max(40, @min(140, @divFloor(row.w, @as(i32, @intCast(shown_n)))));
    var picked: ?ClipRef = null;
    for (shown[0..shown_n]) |ref| {
        if (row.w < 24) break;
        var tr = row.cutLeft(@min(w, row.w));
        const on = ref.track == focus.track and ref.clip == focus.clip;
        ui.pushId(ref.track);
        defer ui.popId();
        if (composing() and !on) {
            const uid = clipAt(tracks, ref).uid;
            const toggle = tr.cutRight(20);
            const muted = excludedGuide(uid);
            ui.pushId(ref.clip);
            const hit = ctl.button(ui, toggle, "guide", null, .{ .label = if (muted) "-" else "+", .flush = true });
            ui.popId();
            if (hit) toggleGuide(uid);
            menu.tip(ui, toggle, if (muted) "Include in COMP" else "Exclude from COMP, keep visible");
        }
        const b = ui.behaviorEx(ui.id(ref.clip), tr, .{ .focusable = false });
        if (b.clicked and !on) picked = ref;
        const t = &tracks[ref.track];
        var inner = tr;
        if (on) ui.rect(tr, ui_style.face_hi.alpha(60));
        ui.rect(inner.cutLeft(3), colorOf(t));
        ui.textIn(&ui.fonts.legend, inner.insetXY(3, 0), clipAt(tracks, ref).name(), if (on) ui_style.text else ui_style.text_dim, .left, false);
        if (on) ui.rect(Rect.xywh(tr.x, tr.bottom() - 1, tr.w, 1), ui_style.accent);
        ui.rect(Rect.xywh(tr.right() - 1, tr.y, 1, tr.h), ui_style.edge);
        menu.tip(ui, tr, if (on) "The clip being edited" else "Edit this clip");
    }
    return picked;
}

/// The other shown clips' notes, dimmed in their tracks' colors, where
/// they play against the edited clip.
fn drawGhosts(ui: *Ui, grid: c.rl.Rectangle, tracks: []track_mod.Track, clip: Clip) void {
    if (shown_n < 2) return;
    for (shown[0..shown_n]) |ref| {
        const o = clipAt(tracks, ref);
        if (o == &clip or (o.start_beat == clip.start_beat and o.notes().ptr == clip.notes().ptr)) continue;
        const off = o.start_beat - clip.start_beat;
        const col = colorOf(&tracks[ref.track]).mix(ui_style.pane, 0.55);
        for (o.notes()) |n| {
            var g = n;
            g.start_beat += off;
            const fr = noteRect(grid, g);
            if (fr.x + fr.width < grid.x or fr.x > grid.x + grid.width) continue;
            if (fr.y + fr.height < grid.y or fr.y > grid.y + grid.height) continue;
            const nr = frectRl(fr);
            ui.rect(nr, col);
            if (nr.w > 2 and nr.h > 2) ui.rect(nr.inset(1), col.mix(ui_style.pane, 0.4));
        }
    }
}

/// Each shown clip's stretch along the ruler's top, the edited one bright.
fn drawClipBrackets(ui: *Ui, ruler: c.rl.Rectangle, grid: c.rl.Rectangle, tracks: []track_mod.Track, clip: *const Clip) void {
    if (shown_n < 2) return;
    for (shown[0..shown_n]) |ref| {
        const o = clipAt(tracks, ref);
        const a = o.start_beat - clip.start_beat;
        const x0 = std.math.clamp(view.beatToX(grid.x, a), grid.x, grid.x + grid.width);
        const x1 = std.math.clamp(view.beatToX(grid.x, a + o.length_beats), grid.x, grid.x + grid.width);
        if (x1 <= x0) continue;
        const own = o.notes().ptr == clip.notes().ptr and o.start_beat == clip.start_beat;
        const col = colorOf(&tracks[ref.track]);
        ui.rect(frect(x0, ruler.y, x1 - x0, 2), if (own) col else col.alpha(110));
    }
}

/// The recording pass writes the clip on screen: show its open notes.
var rec_here = false;

/// Hear notes as they are pressed and dragged (the HEAR latch).
var hear_notes = true;
/// The key the keyboard column is held on (a drag glides across keys).
var kbd_pitch: ?u8 = null;
const KBD_KEY: u64 = 0x4B42_D0C1_0000_0001;

/// The pitches to hold this frame: the keyboard's key, and with HEAR the
/// notes being pressed, dragged or drawn (at most eight, lowest first).
fn hearSet(clip: *const Clip) u128 {
    var set: u128 = 0;
    if (kbd_pitch) |kp| set |= @as(u128, 1) << @intCast(kp);
    if (!hear_notes) return set;
    if (draw_active) set |= drawn_tones.mask();
    if (move_active or resize_active) {
        var n: usize = 0;
        var pi: u8 = 0;
        while (pi < 128 and n < 8) : (pi += 1) {
            for (clip.notes()) |note| if (note.selected and note.pitch == pi) {
                set |= @as(u128, 1) << @intCast(pi);
                n += 1;
                break;
            };
        }
    }
    return set;
}

/// The keyboard column: press a key to play it, drag to glide across
/// keys; ⇧-click selects every note of that pitch.
fn handleKeyboard(kbd: c.rl.Rectangle, grid: c.rl.Rectangle, clip: *Clip, m: pane.Mouse) void {
    if (kbd_pitch != null) {
        if (!pane.isDraggingKey(KBD_KEY) or !m.left_down) {
            if (pane.isDraggingKey(KBD_KEY)) pane.cancelDrag();
            kbd_pitch = null;
            return;
        }
        if (pitchAtY(grid, std.math.clamp(m.y, grid.y, grid.y + grid.height - 1))) |p| kbd_pitch = p;
        return;
    }
    if (pane.contains(kbd, m.x, m.y) and !pane.hasActiveDrag()) pane.requestCursor(c.rl.MOUSE_CURSOR_POINTING_HAND, 1);
    if (!m.left_pressed or !pane.contains(kbd, m.x, m.y) or pane.hasActiveDrag()) return;
    const p = pitchAtY(grid, m.y) orelse return;
    if (gesture.mods().shift) {
        clip.deselectAll();
        for (clip.editNotes()) |*n| {
            if (n.pitch == p) n.selected = true;
        }
    }
    if (!pane.tryStartDrag(KBD_KEY)) return;
    kbd_pitch = p;
}

/// The time selection the last box drew, in the clip's beats.
var note_range: ?[2]f64 = null;

/// The time selection in song beats (⌘L loops it).
pub fn timeRange(tracks: []track_mod.Track, selected: ?ClipRef) ?[2]f64 {
    const nr = note_range orelse return null;
    const res = resolveClip(tracks, selected) orelse return null;
    return .{ res.clip.start_beat + nr[0] / cur_rate, res.clip.start_beat + nr[1] / cur_rate };
}

/// The last click on empty grid, in song beats (docs/31 §Keys).
var cursor: ?timeline.Cursor = null;

pub fn editCursor() ?timeline.Cursor {
    return cursor;
}

/// Show the selected notes, or the whole clip (docs/31 §Keys: Z).
pub fn zoomToSelection() void {
    zoom_req = true;
}

fn selectedSpan(clip: Clip) ?[2]f64 {
    if (note_range) |nr| return nr;
    var lo: f64 = std.math.inf(f64);
    var hi: f64 = -std.math.inf(f64);
    for (clip.notes()) |n| {
        if (!n.selected) continue;
        lo = @min(lo, n.start_beat);
        hi = @max(hi, n.start_beat + n.length_beats);
    }
    return if (hi > lo) .{ lo, hi } else null;
}
var initialized_scroll: bool = false;
var refit_rows: bool = false;
// Live meter map + the edited clip's absolute start beat, captured per
// frame so the grid draws bars in project (absolute) beat space.
var ce_default_meter_pts = [_]meter_mod.MeterPoint{.{ .start_bar = 0, .numerator = 4, .denominator = 4 }};
var cur_meter: meter_mod.MeterMap = .{ .points = &ce_default_meter_pts };
var cur_clip_start: f64 = 0;
/// The clip's track's tempo ratio, p/q: its content runs in the track's
/// beats, the clip's song length times this.
var cur_rate: f64 = 1;
/// A track's own meter, as a map.
var track_meter_pts: [1]meter_mod.MeterPoint = undefined;

/// A clip's length as the editor shows it, in its track's beats.
fn clipLen(len: f64) f64 {
    return len * cur_rate;
}
var last_clip_key: u64 = 0; // to detect clip switch → clear selection

fn overviewH() f32 {
    return 16;
}
fn velocityLaneH() f32 {
    return 48;
}
/// The envelope strip: the clip's automation lanes, one shown at a time
/// (docs/22 §Clip lanes).
fn envLaneH() f32 {
    return 44;
}
var env_lane: usize = 0;
var overlay = false;
var chance_lane = false;

fn overlayActive(clip: *const Clip) bool {
    return overlay and !expr_mode and clip.lanes.items.len > 0;
}
const ENV_MENU_KEY: u64 = 0xE7E1_0FE5_0000_0001;

// Draw-mode in-progress note.
var draw_active: bool = false;
var draw_start_beat: f64 = 0;
var draw_current_beat: f64 = 0;
var draw_pitch: u8 = 60;
var draw_start_x: f32 = 0;
/// The note the last click drew (its double-click must not delete it).
var just_drawn: ?usize = null;

// Box select.
var box: gesture.Box = .{};

// Move drag.
const MoveSnap = struct { idx: u32, start_beat: f64, pitch: u8 };
var move_active: bool = false;
/// Past the drag threshold yet.
var move_moved = false;
/// ⌥ at the press: the drag leaves copies behind (docs/31 §Pointer).
var move_dup = false;
var move_alloc: std.mem.Allocator = undefined;
/// The note count before an ⌥-drag appended its copies.
var move_notes_before: usize = 0;
var move_start_mouse_x: f32 = 0;
var move_start_mouse_y: f32 = 0;
var move_snaps: std.ArrayList(MoveSnap) = .empty;

// Resize drag (right edge).
const ResizeSnap = struct { idx: u32, start: f64, length: f64 };
var resize_active: bool = false;
var resize_start_mouse_x: f32 = 0;
/// Which end is being dragged: the left moves the start, keeping the end.
var resize_left: bool = false;
var resize_snaps: std.ArrayList(ResizeSnap) = .empty;

// Velocity lane drag.
const VelocityDragMode = enum { none, one, selected };
var velocity_active: bool = false;
var velocity_drag_idx: usize = 0;
var fine_stem: ?struct { y: f32, start: f32 } = null;
var velocity_drag_mode: VelocityDragMode = .none;




// Drag keys so we can coexist with other module drags.
const BOX_KEY: u64 = 0xB0B0_0001_5ADB_E1EC;
const MOVE_KEY: u64 = 0x507E_0001_AAAA_BBBB;
const RESIZE_KEY: u64 = 0xBEEF_1000_0000_0001;
const DRAW_KEY: u64 = 0xD00D_2222_3333_4444;
const VELOCITY_KEY: u64 = 0x7110_C17E_AAAA_0001;
const OVERVIEW_KEY: u64 = 0x00FE_7_AAAA_BBBB;
const SB_KEY: u64 = 0x5CB0_1111_2222_3333;
const PR_CONTEXT_KEY: u64 = 0xC077_7E17_BBBB_0001;

pub fn deinit(alloc: std.mem.Allocator) void {
    dim_lane.deinit(alloc);
    move_snaps.deinit(alloc);
    resize_snaps.deinit(alloc);
}

/// Escape: end whatever drag runs, the moved or resized notes back where
/// it found them (docs/31 §Pointer).
pub fn cancelInteractions(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const had_active = draw_active or box.active or move_active or resize_active or velocity_active or minimap.grab != .none or vbar.dragging;
    if (resolveClip(tracks, selected)) |res| {
        const notes = res.clip.editNotes();
        if (move_active) for (move_snaps.items) |sn| if (sn.idx < notes.len) {
            notes[sn.idx].start_beat = sn.start_beat;
            notes[sn.idx].pitch = sn.pitch;
        };
        // An ⌥-drag's copies go again.
        if (move_active and move_dup and move_moved and res.clip.notes().len > move_notes_before)
            res.clip.truncateNotes(move_notes_before);
        if (resize_active) for (resize_snaps.items) |sn| if (sn.idx < notes.len) {
            notes[sn.idx].start_beat = sn.start;
            notes[sn.idx].length_beats = sn.length;
        };
    }
    cancelAllDrags();
    return had_active;
}

pub const Result = struct {
    minimize: bool = false,
    close: bool = false,
    command: menu.EditCommand = .none,
    command_beat: ?f64 = null,
    command_pitch: ?u8 = null,
    rename_rect: ?c.rl.Rectangle = null,
    /// The ruler was clicked or dragged: seek the song here.
    seek: ?f64 = null,
    /// The pitches the editor wants held on the clip's track this frame
    /// (pressed or dragged notes, the keyboard); main starts and releases
    /// the difference (docs/31 §Note editing).
    hear: u128 = 0,
    /// The ruler was ⇧-dragged: loop these song beats.
    loop: ?[2]f64 = null,
    /// Only a tab click changes the edited clip.
    focus: ?ClipRef = null,
};

const ContextTarget = struct {
    beat: f64 = 0,
    pitch: ?u8 = null,
};

var context_target: ContextTarget = .{};

pub fn deleteSelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    if (resolved.clip.selectedCount() == 0) return false;
    resolved.clip.removeSelected();
    return true;
}

pub fn clearSelection(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    const changed = resolved.clip.selectedCount() > 0 or note_range != null;
    note_range = null;
    resolved.clip.deselectAll();
    return changed;
}

pub fn selectAllNotes(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    var changed = false;
    for (resolved.clip.editNotes()) |*note| {
        if (!note.selected) changed = true;
        note.selected = true;
    }
    return changed;
}

pub fn copySelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef, alloc: std.mem.Allocator, out: *std.ArrayList(Note)) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    out.clearRetainingCapacity();
    var min_start: f64 = std.math.inf(f64);
    for (resolved.clip.notes()) |note| {
        if (!note.selected) continue;
        min_start = @min(min_start, note.start_beat);
    }
    if (min_start == std.math.inf(f64)) return false;
    for (resolved.clip.notes()) |note| {
        if (!note.selected) continue;
        var copied = note;
        copied.start_beat -= min_start;
        copied.selected = true;
        out.append(alloc, copied) catch |err| {
            std.log.err("copy note failed: {s}", .{@errorName(err)});
        };
    }
    return out.items.len > 0;
}

pub fn pasteNotes(tracks: []track_mod.Track, selected: ?ClipRef, alloc: std.mem.Allocator, notes: []const Note, arrangement_beat: f64, target_pitch: ?u8, edit_snap: snap_mod.Setting) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    if (notes.len == 0) return false;
    const local_target = snap_mod.snapPositive(edit_snap, @max(0.0, (arrangement_beat - resolved.clip.start_beat) * resolved.track.time.rate()), false);
    const pitch_delta: i32 = if (target_pitch) |pitch| blk: {
        var min_pitch: u8 = notes[0].pitch;
        for (notes) |note| min_pitch = @min(min_pitch, note.pitch);
        break :blk @as(i32, @intCast(pitch)) - @as(i32, @intCast(min_pitch));
    } else 0;
    resolved.clip.deselectAll();
    var changed = false;
    for (notes) |src| {
        var note = src;
        note.start_beat = local_target + src.start_beat;
        note.pitch = @intCast(std.math.clamp(@as(i32, @intCast(src.pitch)) + pitch_delta, 0, 127));
        note.selected = true;
        resolved.clip.addNote(alloc, note) catch |err| {
            std.log.err("paste note failed: {s}", .{@errorName(err)});
            continue;
        };
        changed = true;
    }
    return changed;
}

pub fn nudgeSelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef, beat_delta: f64, pitch_delta: i32) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    var changed = false;
    for (resolved.clip.editNotes()) |*note| {
        if (!note.selected) continue;
        // By the step, like a drag's delta: off-grid stays off-grid, and
        // ⌥'s fine step isn't rounded away (docs/31 §Keys).
        const next_start = @max(0, note.start_beat + beat_delta);
        const next_pitch_i = std.math.clamp(@as(i32, @intCast(note.pitch)) + pitch_delta, 0, 127);
        const next_pitch: u8 = @intCast(next_pitch_i);
        if (next_start != note.start_beat or next_pitch != note.pitch) changed = true;
        note.start_beat = next_start;
        note.pitch = next_pitch;
    }
    return changed;
}

pub fn duplicateSelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef, alloc: std.mem.Allocator, edit_snap: snap_mod.Setting) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    if (resolved.clip.selectedCount() == 0) return false;

    var first_start: f64 = std.math.inf(f64);
    var last_end: f64 = 0;
    for (resolved.clip.notes()) |note| {
        if (!note.selected) continue;
        first_start = @min(first_start, note.start_beat);
        last_end = @max(last_end, note.start_beat + note.length_beats);
    }
    const raw_offset = @max(last_end - first_start, MIN_NOTE_BEATS);
    const snapped_offset = snap_mod.snapNearest(edit_snap, raw_offset, false);
    // With a time selection, by its length (gaps and all), and it moves
    // onto the copy (docs/31 §Time selection).
    const offset = if (note_range) |nr| nr[1] - nr[0] else if (snapped_offset >= minNoteBeats(edit_snap)) snapped_offset else raw_offset;
    if (note_range) |nr| note_range = .{ nr[1], nr[1] + offset };
    const original_len = resolved.clip.notes().len;

    var i: usize = 0;
    while (i < original_len) : (i += 1) {
        if (!resolved.clip.notes()[i].selected) continue;
        var note = resolved.clip.notes()[i];
        resolved.clip.editNotes()[i].selected = false;
        note.start_beat += offset;
        note.selected = true;
        resolved.clip.addNote(alloc, note) catch |err| {
            std.log.err("duplicate note failed: {s}", .{@errorName(err)});
        };
    }
    return true;
}

/// A groove from the clip's timing and accents (the selected notes, or
/// all), on the edit grid (1/16 by default), over a beat; added to the
/// pool under the clip's name and given to its track.
pub fn extractGroove(tracks: []track_mod.Track, selected: ?ClipRef, edit_snap: snap_mod.Setting) ?[]const u8 {
    const cx = groove_mod.active orelse return null;
    const res = resolveClip(tracks, selected) orelse return null;
    const step = @min(0.5, snap_mod.activeStep(edit_snap, false) orelse 0.25);
    const steps: u8 = @intFromFloat(std.math.clamp(@round(1 / step), 2, @as(f64, groove_mod.MAX_STEPS)));
    var starts: [512]f64 = undefined;
    var vels: [512]u8 = undefined;
    var n: usize = 0;
    const only_sel = res.clip.selectedCount() > 0;
    for (res.clip.notes()) |note| {
        if (only_sel and !note.selected) continue;
        if (n == starts.len) break;
        starts[n] = res.clip.start_beat + note.start_beat;
        vels[n] = note.velocity;
        n += 1;
    }
    if (n == 0) return null;
    var nb: [32]u8 = undefined;
    const name = std.ascii.upperString(&nb, res.clip.name()[0..@min(32, res.clip.name().len)]);
    const g = groove_mod.extract(if (name.len > 0) name else "EXTRACTED", starts[0..n], vels[0..n], 1.0 / @as(f64, @floatFromInt(steps)), steps);
    const i = cx.pool.put(g) orelse return null;
    res.track.groove.pick = @intCast(groove_mod.PICK_POOL + i);
    return cx.pool.grooves[i].name.get();
}

/// Write the track's groove into its notes (every clip), as they play, and
/// set it to play straight.
pub fn commitGroove(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const cx = groove_mod.active orelse return false;
    const res = resolveClip(tracks, selected) orelse return false;
    const t = res.track;
    for (t.clips.items) |*cl| {
        if (cl.isAudio()) continue;
        for (cl.editNotes()) |*note| {
            const on = cl.start_beat + note.start_beat;
            const p = groove_mod.play(cx, t.groove, on, on + note.length_beats, note.pitch, note.velocity);
            note.start_beat = @max(0, p.on - cl.start_beat);
            note.length_beats = p.off - p.on;
            note.velocity = p.velocity;
        }
    }
    t.groove = .{ .pick = groove_mod.PICK_NONE };
    return true;
}

pub fn quantizeSelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef, edit_snap: snap_mod.Setting) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    var changed = false;
    for (resolved.clip.editNotes()) |*note| {
        if (!note.selected) continue;
        // The straight grid: the groove moves it as it plays.
        const next_start = snap_mod.snapPositive(edit_snap, note.start_beat, false);
        const next_len = @max(minNoteBeats(edit_snap), snap_mod.snapNearest(edit_snap, note.length_beats, false));
        if (next_start != note.start_beat or next_len != note.length_beats) changed = true;
        note.start_beat = next_start;
        note.length_beats = next_len;
    }
    return changed;
}

pub fn mirrorSelected(tracks: []track_mod.Track, selected: ?ClipRef, time: bool) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    return mirror(resolved.clip.editNotes(), time);
}

// Reflect note intervals, preserving duration and the performance inside each note.
fn mirror(notes: []Note, time: bool) bool {
    var first = std.math.inf(f64);
    var last = -std.math.inf(f64);
    var low: u8 = 127;
    var high: u8 = 0;
    for (notes) |n| {
        if (!n.selected) continue;
        low = @min(low, n.pitch);
        high = @max(high, n.pitch);
        first = @min(first, n.start_beat);
        last = @max(last, n.start_beat + n.length_beats);
    }
    var changed = false;
    for (notes) |*n| {
        if (!n.selected) continue;
        if (time) {
            const start = first + (last - (n.start_beat + n.length_beats));
            if (@abs(n.start_beat - start) < 1e-10) continue;
            n.start_beat = start;
        } else {
            const pitch = low + (high - n.pitch);
            if (pitch == n.pitch) continue;
            n.pitch = pitch;
        }
        changed = true;
    }
    return changed;
}

// A visual preview and Apply use the same seed and unchanged source notes.
const Humanize = struct {
    timing: f32 = 25,
    velocity: f32 = 14,
    together: bool = false,
    seed: u64 = 0x5eed_1234,

    const Change = struct { start: f64, velocity: u8 };

    fn change(self: Humanize, n: *const Note, idx: usize, step: f64, velocity_only: bool) Change {
        const key = [_]u64{ @bitCast(n.start_beat), if (self.together) 0 else idx };
        const roll = std.hash.Wyhash.hash(self.seed, std.mem.asBytes(&key));
        const dt = @as(f64, @floatFromInt(roll & 65535)) / 32767.5 - 1;
        const vel_roll = std.hash.Wyhash.hash(self.seed +% 1, std.mem.asBytes(&idx));
        const dv = @as(f32, @floatFromInt(vel_roll & 65535)) / 32767.5 - 1;
        const v = @as(f32, @floatFromInt(n.velocity)) + @round(dv * @round(self.velocity));
        return .{
            .start = if (velocity_only or @round(self.timing) == 0) n.start_beat else @max(0, n.start_beat + dt * step * @round(self.timing) / 100),
            .velocity = if (@round(self.velocity) == 0) n.velocity else @intFromFloat(std.math.clamp(v, 1, 127)),
        };
    }

    fn reseed(self: *Humanize) void {
        self.seed +%= 0x9E37_79B9_7F4A_7C15;
    }
};

var human = Humanize{};
var human_panel = false;

pub fn humanizeSelectedNotes(tracks: []track_mod.Track, selected: ?ClipRef, edit_snap: snap_mod.Setting, velocity_only: bool) bool {
    const resolved = resolveClip(tracks, selected) orelse return false;
    const step = snap_mod.activeStep(edit_snap, false) orelse 0.25;
    var changed = false;
    for (resolved.clip.editNotes(), 0..) |*note, i| {
        if (!note.selected) continue;
        const edit = human.change(note, i, step, velocity_only);
        if (edit.start != note.start_beat or edit.velocity != note.velocity) changed = true;
        note.start_beat = edit.start;
        note.velocity = edit.velocity;
    }
    human.reseed();
    human_panel = false;
    return changed;
}

fn humanField(ui: *Ui, row: *Rect, label: []const u8, value: *f32, initial: f32, limit: f32, unit: []const u8, tip: []const u8) void {
    ui.textIn(&ui.fonts.legend, row.cutLeft(44), label, ui_style.text_dim, .center, true);
    const field = row.cutLeft(48);
    const id = ui.id(label);
    const b = ui.behavior(id, field, false);
    if (b.double) value.* = initial else if (b.held) value.* = std.math.clamp(value.* - ui.in.dy * ui.renderer.zoom * 0.5, 0, limit);
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d:.0}{s}", .{ value.*, unit }) catch "";
    ctl.display(ui, field, text, .{ .align_ = .right, .flush = true, .color = if (b.held) ui_style.vfd_hi else ui_style.vfd });
    if (ui.isHot(id)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    menu.tip(ui, field, tip);
}

fn humanTools(ui: *Ui, rect: Rect, clip: *Clip) bool {
    ui.pushId("humanize");
    defer ui.popId();
    var row = ui.plate(rect, .{});
    humanField(ui, &row, "TIME", &human.timing, 25, 100, "%", "Maximum shift in either direction as a percentage of one grid step");
    humanField(ui, &row, "VEL", &human.velocity, 14, 127, "", "Maximum velocity change in either direction");
    const link = row.cutLeft(72);
    _ = ctl.button(ui, link, "together", &human.together, .{ .kind = .latch, .label = "CHORDS", .led = ui_style.accent, .flush = true });
    menu.tip(ui, link, "Keep simultaneous notes together while varying their individual velocities");
    if (ctl.button(ui, row.cutLeft(60), "seed", null, .{ .label = "RESEED", .flush = true })) human.reseed();
    if (ctl.button(ui, row.cutLeft(60), "cancel", null, .{ .label = "CANCEL", .flush = true })) human_panel = false;
    const selected = clip.selectedCount() > 0;
    const apply = ctl.button(ui, row.cutLeft(56), "apply", null, .{ .label = "APPLY", .flush = true, .disabled = !selected });
    ui.textIn(&ui.fonts.legend, row, if (selected) "  PREVIEW" else "  SELECT NOTES", ui_style.text_dim, .left, true);
    return apply;
}

fn humanPreview(ui: *Ui, grid: c.rl.Rectangle, clip: *const Clip, edit_snap: snap_mod.Setting) void {
    const step = snap_mod.activeStep(edit_snap, false) orelse 0.25;
    for (clip.notes(), 0..) |*n, i| {
        if (!n.selected) continue;
        const edit = human.change(n, i, step, false);
        var ghost = n.*;
        ghost.start_beat = edit.start;
        const rect = frectRl(noteRect(grid, ghost));
        ui.bevel(rect, ui_style.text, ui_style.text);
        const h = @max(1, @divFloor(rect.h * @as(i32, edit.velocity), 127));
        ui.rect(Rect.xywh(rect.x, rect.bottom() - h, 2, h), ui_style.text);
    }
}

// ── Snap selected notes' pitches to the active scale ─────────────────

pub fn snapSelectedToScale(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    if (!scaleActive()) return false;
    const resolved = resolveClip(tracks, selected) orelse return false;
    var changed = false;
    for (resolved.clip.editNotes()) |*note| {
        if (!note.selected) continue;
        const np = snapPitchToScale(note.pitch);
        if (np != note.pitch) changed = true;
        note.pitch = np;
    }
    return changed;
}

// ── Header tools: KEY / SCALE / SWING, drawn into the pane header ─────

const KEYSCALE_MENU_KEY: u64 = 0x5CA1_E5E1_EC70_0001;

// ── Pane head (shared with the audio clip editor) ────────────────────

pub const HEAD_H: i32 = 20;

pub const Head = struct {
    body: Rect,
    /// Title tile (also the rename field's anchor).
    title: Rect,
    /// Room cut for the caller's tools, right of the title; empty when the
    /// bar is too narrow to keep the title legible.
    tools: Rect = .{},
    minimize: bool = false,
    close: bool = false,
};

/// Editor pane head: one 20px toolbar of flush tiles — optional note tools,
/// the title (track-color bar, engraved kind, clip name), the caller's
/// tools, collapse and close.
pub fn paneHead(ui: *Ui, r: Rect, kind: []const u8, name: []const u8, color: ?ui_style.Color, show_tools: bool, tools_w: i32) Head {
    var rest = r;
    var bar = rest.cutTop(HEAD_H);
    var out = Head{ .body = rest, .title = .{} };
    const close_r = bar.cutRight(18);
    out.close = ctl.button(ui, close_r, "close", null, .{ .label = "\u{D7}", .flush = true });
    menu.tip(ui, close_r, "Close panel");
    const min_r = bar.cutRight(18);
    out.minimize = ctl.button(ui, min_r, "min", null, .{ .label = "-", .flush = true });
    menu.tip(ui, min_r, "Collapse panel");
    if (show_tools) {
        for ([_]Mode{ .select, .draw, .chord }, [_][]const u8{ "SELECT", "DRAW", "CHORD" }) |tool, label| {
            if (tool == .chord and note_map.len != 0) continue;
            const tile = bar.cutLeft(56);
            var active = mode == tool and !expr_mode and !overlay;
            if (ctl.button(ui, tile, label, &active, .{ .kind = .latch, .label = label, .led = ui_style.accent, .flush = true })) {
                mode = tool;
                overlay = false;
                expr_mode = false;
                cancelAllDrags();
            }
            menu.tip(ui, tile, switch (tool) {
                .select => "Drag a box to select. Hold Command to draw",
                .draw => "Drag empty space to draw a note",
                .chord => "Draw a chord and select all its notes together",
            });
        }
        if (mode == .chord) {
            const cr = bar.cutLeft(64);
            const plate = ui.plate(cr, .{});
            _ = ctl.displaySelectEx(ui, plate.insetXY(2, @divFloor(plate.h - ctl.displayHeight(false), 2)), "shape", &shape, &shapes, "CHORD", .{ .align_ = .left });
            menu.tip(ui, cr, "AUTO stacks scale thirds. COMP harmonizes the other tabs at the snapped beat");
            if (composing()) {
                const cycle = bar.cutLeft(44);
                var buf: [12]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{d}/{d}", .{ alternative + 1, comp.alternatives }) catch "";
                if (ctl.button(ui, cycle, "next", null, .{ .label = text, .flush = true })) alternative = (alternative + 1) % comp.alternatives;
                menu.tip(ui, cycle, "Next harmony. Hover the roll and press backslash or Shift-backslash to cycle");
            }
        }
        const hr = bar.cutLeft(60);
        if (ctl.button(ui, hr, "human", &human_panel, .{ .kind = .latch, .label = "HUMAN", .led = ui_style.accent, .flush = true })) {
            if (human_panel) {
                overlay = false;
                expr_mode = false;
                cancelAllDrags();
            }
        }
        menu.tip(ui, hr, "Preview humanization on selected notes. H applies both amounts, Shift-H only velocity");
        const fr = bar.cutLeft(72);
        const label = if (follow_paused) "RESUME" else switch (follow_mode) {
            .off => "FOLLOW OFF",
            .page => "PAGE",
            .smooth => "SMOOTH",
        };
        if (ctl.button(ui, fr, "follow", null, .{ .label = label, .flush = true })) {
            if (!follow_paused) follow_mode = switch (follow_mode) {
                .off => .page,
                .page => .smooth,
                .smooth => .off,
            };
            follow_paused = false;
            view.follow.reset();
        }
        menu.tip(ui, fr, "Playhead follow. Pan to pause, click RESUME to return");
    }
    if (tools_w > 0) {
        if (bar.w >= tools_w + 96) out.tools = bar.cutRight(tools_w) else if (bar.w >= CORE_W + 80) out.tools = bar.cutRight(CORE_W);
    }
    out.title = bar;
    var body = ui.plate(bar, .{});
    if (color) |col| ui.rect(body.cutLeft(3), col);
    const kw = ui.engraved(&ui.fonts.legend, body.x + 4, body.y + @divFloor(body.h - 12, 2), kind, ui_style.text_mute);
    _ = body.cutLeft(4 + kw + 8);
    ui.textIn(&ui.fonts.body_bold, body, name, ui_style.text_dim, .left, true);
    return out;
}

/// Empty editor body: flat glass with a centred engraved note.
pub fn emptyBody(ui: *Ui, r: Rect, msg: []const u8) void {
    ui.rect(r, ui_style.pane);
    ui.textIn(&ui.fonts.legend, r, msg, ui_style.text_mute, .center, false);
}

const CORE_W: i32 = EXPR_W + HEAR_W + KS_W;
const TOOLS_W: i32 = CORE_W + GROOVE_W + AMOUNT_W + SHIFT_W;
const HEAR_W: i32 = 48;
const GROOVE_W: i32 = 128;
const AMOUNT_W: i32 = 40;
const SHIFT_W: i32 = 52;
const EXPR_W: i32 = 48;
const KS_W: i32 = 92;

// One combined "C Major" picker (root → scale submenu sets both) and the
// track's groove, flush tiles at the right end of the head.
fn drawHeaderTools(ui: *Ui, tools: Rect, track: ?*track_mod.Track) void {
    // Key/scale picker menu (modal) — ticked unconditionally so it stays live
    // even if the strip is hidden by a narrow header. Top level is the 12
    // roots (each a submenu); a root expanded shows the scales. Clicking a
    // root sets the root and keeps the scale; clicking a scale sets both.
    if (menu.isOpen(KEYSCALE_MENU_KEY)) {
        var roots: [12]menu.Item = undefined;
        for (ROOT_NAMES, 0..) |nm, i| roots[i] = .{ .label = std.mem.span(nm), .id = @intCast(i), .submenu = true };
        if (menu.pick(KEYSCALE_MENU_KEY, &roots)) |rid| key_root = @intCast(rid);
        if (menu.subOpen(KEYSCALE_MENU_KEY, 0)) |rid| {
            var scales: [SCALES.len]menu.Item = undefined;
            for (SCALES, 0..) |sc, i| scales[i] = .{ .label = std.mem.span(sc.name), .id = @intCast(i) };
            if (menu.subPick(KEYSCALE_MENU_KEY, 1, &scales)) |sid| {
                key_root = @intCast(rid);
                scale_idx = @intCast(sid);
            }
        }
    }
    if (tools.empty()) return;

    var t = tools;
    {
        const er = t.cutLeft(EXPR_W);
        var on = expr_mode;
        if (ctl.button(ui, er, "expr", &on, .{ .kind = .latch, .label = "EXPR", .led = ui_style.auto, .flush = true })) toggleExpressionMode();
        menu.tip(ui, er, "Expression (E): drag notes to bend them, edit their pitch curves");
    }
    {
        const hr = t.cutLeft(HEAR_W);
        _ = ctl.button(ui, hr, "hear", &hear_notes, .{ .kind = .latch, .label = "HEAR", .led = ui_style.accent, .flush = true });
        menu.tip(ui, hr, "Hear notes as you press and drag them (the keyboard always plays)");
    }
    if (note_map.len > 0) {
        // Drum lanes have no key; the slot folds the roll to the mapped keys.
        const fr = t.cutLeft(KS_W);
        var on = fold != .all;
        const label = switch (fold) {
            .all => "ALL KEYS",
            .kit => "KIT KEYS",
            .clip => "CLIP KEYS",
        };
        if (ctl.button(ui, fr, "foldkeys", &on, .{ .label = label, .flush = true })) {
            fold = switch (fold) {
                .all => .kit,
                .kit => .clip,
                .clip => .all,
            };
            initialized_scroll = false;
        }
        menu.tip(ui, fr, switch (fold) {
            .all => "Every key. Click: only the kit's keys",
            .kit => "Only the keys the kit has sounds on. Click: only the keys this clip uses",
            .clip => "Only the keys this clip has notes on (an empty clip shows the kit's). Click: every key",
        });
    } else {
        var buf: [24]u8 = undefined;
        const root = std.mem.span(ROOT_NAMES[key_root % 12]);
        const label = if (scale_idx == 0)
            root
        else
            (std.fmt.bufPrint(&buf, "{s} {s}", .{ root, std.mem.span(SCALES[scale_idx].name) }) catch root);
        const ks_r = t.cutLeft(KS_W);
        const open = menu.isOpen(KEYSCALE_MENU_KEY);
        if (ctl.button(ui, ks_r, "keyscale", null, .{ .label = label, .flush = true }) and !open) {
            menu.openBelow(KEYSCALE_MENU_KEY, ks_r);
        }
        menu.tip(ui, ks_r, "Key & scale: pick a root, then a scale");
    }
    if (!t.empty()) if (track) |tr| grooveTools(ui, t, tr);
}

/// The groove names GROOVE lists: the song's, none, then the pool's.
var groove_labels: [groove_mod.MAX_GROOVES + 2][]const u8 = undefined;

/// GROOVE (the track's: SONG follows the song and its sections, NONE
/// plays straight), AMOUNT and SHIFT, for the clip's track (docs/28
/// §Groove). The press took main's undo snapshot.
fn grooveTools(ui: *Ui, r_: Rect, tr: *track_mod.Track) void {
    const cx = groove_mod.active orelse return;
    var r = r_;
    ui.pushId("groove");
    defer ui.popId();
    const g = &tr.groove;
    {
        const gr = r.cutLeft(GROOVE_W);
        groove_labels[0] = "SONG";
        groove_labels[1] = "STRAIGHT";
        for (cx.pool.slice(), 0..) |*gv, i| groove_labels[i + 2] = gv.name.get();
        const body = ui.plate(gr, .{});
        var v = g.pick;
        _ = ctl.displaySelectEx(ui, body.insetXY(2, @divFloor(body.h - ctl.displayHeight(false), 2)), "pick", &v, groove_labels[0 .. cx.pool.count + 2], "GROOVE", .{ .align_ = .left });
        g.pick = v;
        menu.tip(ui, gr, "Groove: SONG follows the song's and its sections'; played, not written");
    }
    // AMOUNT and SHIFT drag like the tempo: up for more.
    {
        const ar = r.cutLeft(AMOUNT_W);
        const wid = ui.id("amount");
        const b = ui.behavior(wid, ar, g.pick == groove_mod.PICK_NONE);
        if (b.double) g.amount = 1 else if (b.held) g.amount = std.math.clamp(g.amount - ui.in.dy * ui.renderer.zoom * 0.005, 0, 1);
        var buf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}%", .{@as(i32, @intFromFloat(@round(g.amount * 100)))}) catch "";
        ctl.display(ui, ar, s, .{ .align_ = .right, .flush = true, .color = if (g.pick == groove_mod.PICK_NONE) ui_style.text_mute else if (ui.active == wid) ui_style.vfd_hi else ui_style.vfd });
        if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
        menu.tip(ui, ar, "Amount of the groove: drag, double-click 100%");
    }
    {
        const sr = r.cutLeft(SHIFT_W);
        const wid = ui.id("shift");
        const b = ui.behavior(wid, sr, false);
        if (b.double) g.shift_ms = 0 else if (b.held) g.shift_ms = std.math.clamp(@round((g.shift_ms - ui.in.dy * ui.renderer.zoom * 0.25) * 4) / 4, -50, 50);
        var buf: [12]u8 = undefined;
        const ms: i32 = @intFromFloat(@round(g.shift_ms));
        const s = std.fmt.bufPrint(&buf, "{s}{d}MS", .{ if (ms > 0) "+" else "", ms }) catch "";
        ctl.display(ui, sr, s, .{ .align_ = .right, .flush = true, .color = if (ui.active == wid) ui_style.vfd_hi else ui_style.vfd });
        if (ui.isHot(wid)) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
        menu.tip(ui, sr, "Shift: early (-) or late (+), the whole track; double-click 0");
    }
}

pub fn draw(
    ui: *Ui,
    r: c.rl.Rectangle,
    tracks: []track_mod.Track,
    alloc: std.mem.Allocator,
    selected: ?ClipRef,
    meter_map: meter_mod.MeterMap,
    edit_snap: snap_mod.Setting,
    can_paste_notes: bool,
    play_beat: ?f64,
    m: pane.Mouse,
) Result {
    cur_meter = meter_map;
    ui.pushId("clip-editor");
    defer ui.popId();

    const clip_opt = resolveClip(tracks, selected);
    if (clip_opt) |res| {
        if (res.clip.lanes.items.len == 0) overlay = false;
        setNoteMap(res.note_labels, res.clip);
        if (mode == .chord and note_map.len > 0) mode = .draw;
    }
    const name = if (clip_opt) |res| res.clip.name() else "";
    const color: ?ui_style.Color = if (clip_opt) |res| ui_style.nearestTrack(.{ .r = res.color.r, .g = res.color.g, .b = res.color.b }) else null;
    const head = paneHead(ui, bridge.fromRl(r), "NOTES", name, color, clip_opt != null, if (clip_opt != null) TOOLS_W else 0);

    const resolved = clip_opt orelse {
        emptyBody(ui, head.body, "NO CLIP SELECTED");
        return .{ .minimize = head.minimize, .close = head.close };
    };

    sizeGutter(ui);
    cur_rate = resolved.track.time.rate();
    if (resolved.track.time.hasMeter()) {
        track_meter_pts[0] = .{ .start_bar = 0, .numerator = resolved.track.time.num, .denominator = resolved.track.time.den };
        cur_meter = .{ .points = &track_meter_pts };
    }
    drawHeaderTools(ui, head.tools, resolved.track);
    cur_groove = resolved.track.groove;
    gatherShown(tracks, selected.?, resolved.clip);
    rec_here = if (musical_keys.take.target) |tg| tg[0] == selected.?.track and tg[1] == selected.?.clip else false;
    maybeResetOnClipChange(selected, resolved.clip);
    var body = head.body;
    const apply_human = human_panel and humanTools(ui, body.cutTop(HEAD_H), resolved.clip);
    const tab_focus = if (shown_n > 1) drawTabs(ui, body.cutTop(TAB_H), tracks, selected.?) else null;
    const pres = drawPianoRoll(ui, bridge.toRl(body), tracks, resolved.clip, resolved.track, resolved.color, alloc, edit_snap, can_paste_notes, play_beat, m);

    return .{
        .minimize = head.minimize,
        .close = head.close,
        .seek = pres.seek,
        .hear = pres.hear,
        .focus = tab_focus,
        .loop = pres.loop,
        .command = if (apply_human) .humanize else pres.command,
        .command_beat = pres.command_beat,
        .command_pitch = pres.command_pitch,
        .rename_rect = bridge.toRl(head.title),
    };
}

// ── Resolution + reset on switch ─────────────────────────────────────

const Resolved = struct {
    clip: *Clip,
    track: *track_mod.Track,
    color: c.rl.Color,
    note_labels: []const machine_mod.NoteLabel = &.{},
};

fn resolveClip(tracks: []track_mod.Track, selected: ?ClipRef) ?Resolved {
    const s = selected orelse return null;
    if (s.track >= tracks.len) return null;
    const t = &tracks[s.track];
    if (s.clip >= t.clips.items.len) return null;
    return .{
        .clip = &t.clips.items[s.clip],
        .track = t,
        .color = t.color,
        .note_labels = t.machine.noteLabels(),
    };
}

fn maybeResetOnClipChange(selected: ?ClipRef, clip: *Clip) void {
    defer prev_start = clip.start_beat;
    const key = if (selected) |s| pane.keyFromIds(0xC11EC011, s.track, s.clip) else 0;
    if (key != last_clip_key) {
        last_clip_key = key;
        cursor = null;
        note_range = null;
        clip.deselectAll();
        env_lane = 0;
        overlay = false;
        human_panel = false;
        // Focus moving among clips shown together: the view stays on the
        // same song time (its origin moves with the edited clip's start).
        if (selected != null and wasShown(selected.?) and shown_n > 1) {
            view.scroll_x += @as(f32, @floatCast(prev_start - clip.start_beat)) * view.px_per_beat;
        } else initialized_scroll = false;
        // Cancel any in-progress drag state.
        cancelAllDrags();
    }
}

fn cancelAllDrags() void {
    expr_drag = .none;
    draw_active = false;
    box.cancel();
    move_active = false;
    resize_active = false;
    velocity_active = false;
    velocity_drag_mode = .none;
    minimap.cancel();
    vbar.cancel();
    scrub.cancel();
    kbd_pitch = null;
    pane.cancelDrag();
}


// ── Piano roll draw + input ──────────────────────────────────────────

const PianoRollResult = struct {
    focus: ?ClipRef = null,
    hear: u128 = 0,
    seek: ?f64 = null,
    loop: ?[2]f64 = null,
    command: menu.EditCommand = .none,
    command_beat: ?f64 = null,
    command_pitch: ?u8 = null,
};

fn drawPianoRoll(
    ui: *Ui,
    r: c.rl.Rectangle,
    tracks: []track_mod.Track,
    clip: *Clip,
    track: *track_mod.Track,
    track_color_rl: c.rl.Color,
    alloc: std.mem.Allocator,
    edit_snap: snap_mod.Setting,
    can_paste_notes: bool,
    play_beat: ?f64,
    m: pane.Mouse,
) PianoRollResult {
    const track_color = ui_style.nearestTrack(.{ .r = track_color_rl.r, .g = track_color_rl.g, .b = track_color_rl.b });
    // Overview strip, ruler, keyboard + grid, velocity lane — stacked.
    const overview_rect = pane.rect(r.x, r.y, r.width, overviewH());
    const ruler_rect = pane.rect(r.x, r.y + overviewH(), r.width, rulerH());

    const grid_top = ruler_rect.y + rulerH();
    const vel_h = @round(@min(velocityLaneH(), @max(28, r.height * 0.22)));
    const over_notes = overlayActive(clip);
    const env_h = envLaneH();
    const grid_h = @max(48, r.height - overviewH() - rulerH() - vel_h - env_h);
    const kbd_rect = pane.rect(r.x, grid_top, keyboardW(), grid_h);
    const grid_rect = pane.rect(r.x + keyboardW(), grid_top, r.width - keyboardW(), grid_h);
    const vel_rect = pane.rect(grid_rect.x, grid_rect.y + grid_rect.height, grid_rect.width, vel_h);
    const env_rect = pane.rect(grid_rect.x, vel_rect.y + vel_h, grid_rect.width, env_h);
    // A press on the notes clears lane points and vice versa.
    if (!over_notes and m.left_pressed and pane.contains(grid_rect, m.x, m.y)) {
        for (clip.lanes.items) |*l| l.deselectAll();
    }

    // A tempo ratio: the clip's content in the track's beats from its
    // start, its own meter's grid from there (docs/28 §Polymeter and
    // polytempo); a meter alone counts from the song's start.
    cur_clip_start = if (cur_rate != 1) 0 else clip.start_beat;
    initScrollIfNeeded(grid_rect, clip.*);
    const before_pan = view.scroll_x;
    const before_zoom = view.px_per_beat;
    if (zoom_req) {
        zoom_req = false;
        const zs = selectedSpan(clip.*) orelse view_span;
        view.zoomTo(zs[0], zs[1], grid_rect.width, limits(grid_rect, clip.*));
    }
    handleWheel(grid_rect, clip.*, m);
    clampScroll(grid_rect, clip.*);
    const local_play: ?f64 = if (play_beat) |b| (b - clip.start_beat) * cur_rate else null;
    const in_clip = if (local_play) |lb| lb >= 0 and lb < clipLen(clip.length_beats) else false;
    // Follow counts from the span's start (it may start before the clip).
    const in_span = if (local_play) |lb| lb >= view_span[0] and lb < view_span[1] else false;
    const lo_px = @as(f32, @floatCast(view_span[0])) * view.px_per_beat;
    var follow_x = view.scroll_x - lo_px;
    const max_scroll = @max(0, @as(f32, @floatCast(view_span[1] - view_span[0])) * view.px_per_beat - grid_rect.width);
    const ph = if (in_span) @as(f32, @floatCast(local_play.?)) * view.px_per_beat - lo_px else null;
    const busy = pane.hasActiveDrag() and pane.contains(r, m.x, m.y);
    if (play_beat == null) {
        follow_paused = false;
        view.follow.reset();
    } else if (follow_mode != .off and (before_zoom != view.px_per_beat or before_pan != view.scroll_x)) {
        follow_paused = true;
    }
    if (!follow_paused) switch (follow_mode) {
        .off => {},
        .page => if (ph) |x| {
            if (!busy) follow_x = pageScroll(follow_x, x, grid_rect.width, max_scroll);
        },
        .smooth => view.follow.step(&follow_x, ph, grid_rect.width, max_scroll, c.rl.GetFrameTime(), busy),
    };
    view.scroll_x = follow_x + lo_px;

    drawRuler(ui, ruler_rect, grid_rect, edit_snap);
    drawClipBrackets(ui, ruler_rect, grid_rect, tracks, clip);
    var seek: ?f64 = null;
    var loop: ?[2]f64 = null;
    if (scrub.run(ruler_rect, &view, grid_rect.x, m, SCRUB_KEY, edit_snap)) |out| switch (out) {
        .seek => |local| seek = clip.start_beat + local / cur_rate,
        .loop => |l| loop = .{ clip.start_beat + l[0] / cur_rate, clip.start_beat + l[1] / cur_rate },
    };
    handleKeyboard(kbd_rect, grid_rect, clip, m);
    // The keys pressed now (column, computer keyboard, a note being
    // drawn) and the note the pointer would add echo in every octave.
    const in_expr_now = expr_mode and !collapsed();
    const hover = if (in_expr_now or over_notes) null else hoverGhost(grid_rect, clip.*, edit_snap, m);
    var tones_at_pointer = Voicing{};
    var name_buf: [24]u8 = undefined;
    var chord_name: []const u8 = "";
    if (hover) |h| {
        tones_at_pointer = voicing(h.pitch);
        if (composing()) {
            const guides = guideAt(tracks, clip, h.start_beat);
            if (guides.classes != 0) {
                if (ui.in.keyPressed(c.rl.KEY_BACKSLASH)) {
                    const delta: usize = if (gesture.mods().shift) comp.alternatives - 1 else 1;
                    alternative = (alternative + delta) % comp.alternatives;
                }
                const choice = comp.suggest(guides, alternative);
                tones_at_pointer = choice.voice(guides, h.pitch);
                chord_name = choice.label(&name_buf, guides.low);
            } else chord_name = "AUTO (no guide)";
        }
    }
    var pressed: u128 = musical_keys.sounding();
    if (kbd_pitch) |kp| pressed |= @as(u128, 1) << @intCast(kp);
    if (draw_active) pressed |= drawn_tones.mask();
    var echo = pitchClasses(pressed);
    echo |= pitchClasses(tones_at_pointer.mask());
    if (note_map.len > 0) echo = 0;
    drawKeyboard(ui, kbd_rect, track.sounding128() | pressed, echo, track_color);

    // Everything that scrolls is clipped to the grid viewport so notes and
    // draw-previews never bleed into the keyboard or the adjacent panes.
    ui.clip(bridge.fromRl(grid_rect));
    drawGrid(ui, grid_rect, edit_snap, track_color, if (note_map.len > 0) 0 else pressed, echo);
    drawGhosts(ui, grid_rect, tracks, clip.*);
    drawExistingNotes(ui, grid_rect, clip.*, track_color, if (in_clip) local_play else null, track.sounding128());
    drawBends(ui, grid_rect, clip.*, track_color, track.machine.takes_expression, m);
    drawClipEndOverlay(ui, grid_rect, clip.*);
    if (rec_here) drawTakePreview(ui, grid_rect, clip.*, track_color);

    if (draw_active) {
        const start = @min(draw_start_beat, draw_current_beat);
        const end = @max(draw_start_beat, draw_current_beat);
        const len = @max(end - start, minNoteBeats(edit_snap));
        const ghost = Note{ .pitch = draw_pitch, .start_beat = start, .length_beats = len };
        const tones = drawn_tones;
        if (tones.count == 1) drawOctaveGhosts(ui, grid_rect, ghost, track_color);
        for (tones.pitches[0..tones.count]) |pitch| {
            var preview = ghost;
            preview.pitch = pitch;
            const nr = frectRl(noteRect(grid_rect, preview));
            ui.rect(nr, track_color.mix(ui_style.text, 0.3));
            ui.bevel(nr, ui_style.text, ui_style.text);
        }
    } else if (hover) |h| {
        const tones = tones_at_pointer;
        if (tones.count == 1) drawOctaveGhosts(ui, grid_rect, h, track_color);
        for (tones.pitches[0..tones.count]) |pitch| {
            var preview = h;
            preview.pitch = pitch;
            const nr = frectRl(noteRect(grid_rect, preview));
            ui.rect(nr, track_color.alpha(90));
            ui.bevel(nr, track_color.mix(ui_style.text, 0.4), track_color);
        }
    }
    if (chord_name.len > 0) previewComp(ui, grid_rect, m, chord_name);
    if (human_panel) humanPreview(ui, grid_rect, clip, edit_snap);
    drawNoteRange(ui, grid_rect);
    box.draw(ui, m);
    ui.unclip();

    // Lazy vertical scrollbar (over the grid).
    drawAndHandleScrollbar(ui, grid_rect, m);
    const velocity_consumed = handleVelocityLane(vel_rect, grid_rect, clip, m);
    drawVelocityLane(ui, pane.rect(r.x, vel_rect.y, keyboardW(), vel_h), vel_rect, grid_rect, clip, track_color, edit_snap);
    drawEnvelopeStrip(ui, alloc, pane.rect(r.x, env_rect.y, keyboardW(), env_h), env_rect, grid_rect, clip, track, edit_snap, track_color, m);

    drawOverview(ui, overview_rect, grid_rect, clip.*, track_color, if (in_clip) local_play else null, m);
    if (play_beat) |b| drawPlayhead(ui, grid_rect, ruler_rect.y, env_rect.y + env_h, (b - clip.start_beat) * cur_rate, view_span);

    const in_expr = in_expr_now;
    if (in_expr and !velocity_consumed) handleExpression(ui, grid_rect, clip, edit_snap, m);
    if (!velocity_consumed and !in_expr and !over_notes) handleInput(ui, grid_rect, clip, alloc, edit_snap, m, tones_at_pointer);
    var result = PianoRollResult{ .seek = seek, .loop = loop };
    result.hear = if (in_expr) (if (kbd_pitch) |kp| @as(u128, 1) << @intCast(kp) else 0) else hearSet(clip);
    // Dwell avoids a flurry of attacks while crossing the grid. Release
    // even if the pointer stays parked over the suggestion.
    const audition = if (hear_notes and chord_name.len > 0 and !draw_active) tones_at_pointer.mask() else 0;
    if (audition != hover_mask) {
        hover_mask = audition;
        hover_since = ui.in.time;
    }
    if (audition != 0 and ui.in.time - hover_since < 0.85) {
        ui.animate();
        if (ui.in.time - hover_since >= 0.14) result.hear |= audition;
    }
    exprMenuTick(clip);
    if (!in_expr and !over_notes) _ = menu.openContext(ui, PR_CONTEXT_KEY, bridge.fromRl(grid_rect));
    const has_selection = clip.selectedCount() > 0;
    const has_notes = clip.notes().len > 0;
    // The shared order (docs/31 §Menus): edit, the notes' own, selection,
    // name.
    const pr_context_items = [_]menu.Item{
        .{ .label = "Cut", .command = .cut, .enabled = has_selection },
        .{ .label = "Copy", .command = .copy, .enabled = has_selection },
        .{ .label = "Paste", .command = .paste, .enabled = can_paste_notes },
        .{ .label = "Duplicate", .command = .duplicate, .enabled = has_selection },
        .{ .label = "Delete", .command = .delete, .enabled = has_selection },
        .{ .separator = true },
        .{ .label = "Octave up", .command = .octave_up, .enabled = has_selection },
        .{ .label = "Octave down", .command = .octave_down, .enabled = has_selection },
        .{ .label = "Quantize", .command = .quantize, .enabled = has_selection },
        .{ .label = "Humanize", .command = .humanize, .enabled = has_selection },
        .{ .label = "Humanize velocity", .command = .humanize_velocity, .enabled = has_selection },
        .{ .label = "Mirror time", .command = .mirror_time, .enabled = has_selection },
        .{ .label = "Mirror pitch", .command = .mirror_pitch, .enabled = has_selection },
        .{ .label = "Snap to scale", .command = .snap_to_scale, .enabled = has_selection and scaleActive() },
        .{ .label = "Extract groove", .command = .extract_groove, .enabled = has_notes },
        .{ .label = "Commit groove", .command = .commit_groove, .enabled = has_notes },
        .{ .separator = true },
        .{ .label = "Select all", .command = .select_all, .enabled = has_notes },
        .{ .label = "Clear selection", .command = .clear_selection, .enabled = has_selection },
        .{ .label = "Zoom to selection", .command = .zoom_to_selection },
        .{ .separator = true },
        .{ .label = "Loop selection", .command = .loop_selection, .enabled = note_range != null },
        .{ .separator = true },
        .{ .label = "Rename clip", .command = .rename },
    };
    result.command = menu.command(PR_CONTEXT_KEY, &pr_context_items);
    if (result.command != .none) {
        result.command_beat = context_target.beat / cur_rate + clip.start_beat;
        result.command_pitch = context_target.pitch;
    }
    return result;
}

fn initScrollIfNeeded(grid: c.rl.Rectangle, clip: Clip) void {
    if (initialized_scroll and !refit_rows) return;
    // Changing the sampler gutter can fold or expand pitch lanes.
    // Keep the time zoom, position and follow state on the same clip.
    refit_rows = false;
    if (!initialized_scroll) {
        view.follow.reset();
        follow_paused = false;
        view.px_per_beat = minPxPerBeat(grid, clip);
        view.scroll_x = @as(f32, @floatCast(view_span[0])) * view.px_per_beat;
    }
    const rows = @as(f32, @floatFromInt(rowCount()));
    if (collapsed()) {
        // Folded drum lanes: fit them all, top down.
        view.row_h = std.math.clamp(grid.height / rows, ROW_H_MIN, ROW_H_MAX);
        view.scroll_y = 0;
        initialized_scroll = true;
        clampScroll(grid, clip);
        return;
    }

    var lo_pitch: u8 = 60;
    var hi_pitch: u8 = 60;
    if (clip.notes().len > 0) {
        lo_pitch = clip.notes()[0].pitch;
        hi_pitch = clip.notes()[0].pitch;
        for (clip.notes()) |note| {
            if (note.pitch < lo_pitch) lo_pitch = note.pitch;
            if (note.pitch > hi_pitch) hi_pitch = note.pitch;
        }
        const span = @as(f32, @floatFromInt(@as(u32, hi_pitch) - @as(u32, lo_pitch) + 5));
        view.row_h = std.math.clamp(grid.height / span, ROW_H_MIN, ROW_H_MAX);
        const center_pitch = (@as(f32, @floatFromInt(lo_pitch)) + @as(f32, @floatFromInt(hi_pitch))) / 2.0;
        const center_row = @as(f32, @floatFromInt(KEY_HI)) - center_pitch;
        view.scroll_y = center_row * view.row_h - grid.height / 2.0;
        initialized_scroll = true;
        clampScroll(grid, clip);
        return;
    }

    if (note_map.len > 0) {
        // Empty clip on a drum machine: zoom to the declared lanes.
        var lo: u8 = note_map[0].pitch;
        var hi: u8 = note_map[0].pitch;
        for (note_map) |*nl| {
            lo = @min(lo, nl.pitch);
            hi = @max(hi, nl.pitch);
        }
        const span = @as(f32, @floatFromInt(@as(u32, hi) - @as(u32, lo) + 5));
        view.row_h = std.math.clamp(grid.height / span, ROW_H_MIN, ROW_H_MAX);
        const center_pitch = (@as(f32, @floatFromInt(lo)) + @as(f32, @floatFromInt(hi))) / 2.0;
        const center_row = @as(f32, @floatFromInt(KEY_HI)) - center_pitch;
        view.scroll_y = center_row * view.row_h - grid.height / 2.0;
        initialized_scroll = true;
        clampScroll(grid, clip);
        return;
    }

    const total = rows * view.row_h;
    if (grid.height < total) {
        // Start centered around the middle of the pitch range (≈ C4).
        view.scroll_y = (total - grid.height) / 2;
    } else {
        view.scroll_y = 0;
    }
    initialized_scroll = true;
}

fn minPxPerBeat(grid: c.rl.Rectangle, clip: Clip) f32 {
    _ = clip;
    return @max(1.0, grid.width / @max(@as(f32, @floatCast(view_span[1] - view_span[0])), 1.0));
}

fn clampPxPerBeat(v: f32, grid: c.rl.Rectangle, clip: Clip) f32 {
    const min_px = minPxPerBeat(grid, clip);
    const max_px = @max(min_px, PX_PER_BEAT_MAX);
    return std.math.clamp(v, min_px, max_px);
}

fn clampScroll(grid: c.rl.Rectangle, clip: Clip) void {
    const rows = @as(f32, @floatFromInt(rowCount()));
    const total_h = rows * view.row_h;
    const max_sy = @max(0, total_h - grid.height);
    if (view.scroll_y < 0) view.scroll_y = 0;
    if (view.scroll_y > max_sy) view.scroll_y = max_sy;
    view.px_per_beat = clampPxPerBeat(view.px_per_beat, grid, clip);
    // Within the span the editor shows (several clips: all of them).
    const lo_sx = @as(f32, @floatCast(view_span[0])) * view.px_per_beat;
    const hi_sx = @max(lo_sx, @as(f32, @floatCast(view_span[1])) * view.px_per_beat - grid.width);
    view.scroll_x = std.math.clamp(view.scroll_x, lo_sx, hi_sx);
}

fn limits(grid: c.rl.Rectangle, clip: Clip) timeline.Limits {
    const min_px = minPxPerBeat(grid, clip);
    return .{ .min_ppb = min_px, .max_ppb = @max(min_px, PX_PER_BEAT_MAX), .rows = .{ ROW_H_MIN, ROW_H_MAX } };
}

fn pageScroll(scroll: f32, ph: f32, width: f32, max_scroll: f32) f32 {
    if (width <= 0 or (ph >= scroll and ph < scroll + width)) return scroll;
    return std.math.clamp(@floor(ph / width) * width, 0, max_scroll);
}

fn handleWheel(grid: c.rl.Rectangle, clip: Clip, m: pane.Mouse) void {
    if (!pane.contains(grid, m.x, m.y)) return;
    view.wheel(m, gesture.mods(), limits(grid, clip), c.rl.GetTime());
    view.pinchZoom(grid.x, grid.y, m, gesture.mods(), limits(grid, clip), c.rl.GetTime());
}

/// The song's bars across the clip: local beat 0 is song beat
/// `cur_clip_start`.
fn axis(grid: c.rl.Rectangle) timeline.Axis {
    return .{ .view = &view, .x0 = grid.x, .origin = cur_clip_start, .meter = cur_meter };
}

// Local clip-beat → x. Local beat 0 is the clip start (absolute
// cur_clip_start), so the grid lines up with the project meter.
fn ceBeatToX(x0: f32, local_beat: f64) f32 {
    return x0 + @as(f32, @floatCast(local_beat)) * view.px_per_beat - view.scroll_x;
}







fn ipx(v: f32) i32 {
    return @intFromFloat(@floor(v));
}

fn frect(x: f32, y: f32, w: f32, h: f32) Rect {
    const x0 = ipx(x);
    const y0 = ipx(y);
    return Rect.xywh(x0, y0, ipx(x + w) - x0, ipx(y + h) - y0);
}

fn frectRl(r: c.rl.Rectangle) Rect {
    return frect(r.x, r.y, r.width, r.height);
}

/// Ruler faceplate: snap sub-ticks, meter-driven beat/bar ticks and bar
/// numbers, aligned to the grid below (the part over the keyboard is blank
/// plate).
fn drawRuler(ui: *Ui, ruler: c.rl.Rectangle, grid: c.rl.Rectangle, edit_snap: snap_mod.Setting) void {
    const rr = bridge.fromRl(ruler);
    ui.clip(rr);
    defer ui.unclip();
    timeline.rulerTicks(ui, ui.plate(rr, .{}), grid.x, grid.x + grid.width - 2, axis(grid), edit_snap);
}

/// Key column (hardware): white bed with black-key bars and octave labels
/// on the Cs; with a drum note map, labelled lanes on faceplate and unmapped
/// rows dark.
fn drawKeyboard(ui: *Ui, r: c.rl.Rectangle, lit: u128, echo: u12, col: ui_style.Color) void {
    const kr = bridge.fromRl(r);
    ui.clip(kr);
    defer ui.unclip();
    const drum = note_map.len > 0;
    ui.rect(kr, if (drum) ui_style.face_lo else ui_style.key_white);
    const bw = @divFloor(kr.w * 62, 100);
    const seam = ui_style.key_white.shade(-50);

    var ri: i32 = 0;
    while (pitchOfRow(ri)) |pitch| : (ri += 1) {
        const fy = pitchTopY(r, pitch);
        if (fy + view.row_h >= r.y and fy <= r.y + r.height) {
            const y = ipx(fy);
            const h = ipx(fy + view.row_h) - y;
            if (drum) {
                // Every lane names its key on the right, so an unmapped row
                // still says where it is; mapped lanes add the sound's name.
                const row = Rect.xywh(kr.x, y, kr.w, h);
                var kb: [8]u8 = undefined;
                const kname = keyName(&kb, pitch);
                if (mapLabel(pitch)) |label| {
                    ui.rect(row, ui_style.face);
                    ui.rect(Rect.xywh(kr.x, y + h - 1, kr.w, 1), ui_style.edge);
                    if (h >= 8) ui.textIn(&ui.fonts.legend, row.insetXY(2, 0), kname, ui_style.text_mute, .right, false);
                    const name_w = if (h >= 8) kr.w - 26 else kr.w;
                    ui.textIn(&ui.fonts.legend, Rect.xywh(kr.x + 3, y, name_w - 3, h), std.mem.span(label), ui_style.text_dim, .left, true);
                } else {
                    ui.rect(Rect.xywh(kr.x, y + h - 1, kr.w, 1), if (pitch % 12 == 0) ui_style.edge.shade(20) else ui_style.edge);
                    if (h >= 8) ui.textIn(&ui.fonts.legend, row.insetXY(2, 0), kname, ui_style.text_mute.shade(-30), .right, false);
                }
            } else if (isBlackKey(pitch)) {
                ui.rect(Rect.xywh(kr.x, y, bw, h), ui_style.key_black);
                ui.rect(Rect.xywh(kr.x, y, bw, 1), ui_style.key_black.shade(30));
                // White-key seam behind the black key's middle.
                ui.rect(Rect.xywh(kr.x + bw, y + @divFloor(h, 2), kr.w - bw, 1), seam);
                scaleMark(ui, kr.x, y, h, pitch, col);
            } else {
                const n = pitch % 12;
                // Out of the key: the key goes grey, the scale's keys stay
                // white (docs/40 §Scale).
                if (!inScale(pitch)) ui.rect(Rect.xywh(kr.x, y, kr.w - 1, h), ui_style.key_white.mix(ui_style.face, 0.5));
                scaleMark(ui, kr.x, y, h, pitch, col);
                // Adjacent white keys (E|F, B|C) meet on a row boundary.
                if (n == 4 or n == 11) ui.rect(Rect.xywh(kr.x, y, kr.w, 1), seam);
                if (n == 0) {
                    ui.rect(Rect.xywh(kr.x, y + h - 1, kr.w, 1), ui_style.key_white.shade(-70));
                    if (h >= 8) {
                        var buf: [8]u8 = undefined;
                        const octave = @as(i32, @intCast(pitch / 12)) - 1;
                        const s = std.fmt.bufPrint(&buf, "C{d}", .{octave}) catch "C";
                        ui.textIn(&ui.fonts.legend, Rect.xywh(kr.x, y, kr.w - 2, h), s, ui_style.text_mute.shade(-30), .right, false);
                    }
                }
            }
        }
    }
    // Keys sounding now, in the track's color (docs/31 §Note editing).
    if (lit != 0) {
        var rj: i32 = 0;
        while (pitchOfRow(rj)) |pitch| : (rj += 1) {
            if (lit & (@as(u128, 1) << @intCast(pitch)) == 0) continue;
            const fy = pitchTopY(r, pitch);
            if (fy + view.row_h < r.y or fy > r.y + r.height) continue;
            const y = ipx(fy);
            const h = ipx(fy + view.row_h) - y;
            const w = if (!drum and isBlackKey(pitch)) bw else kr.w - 1;
            ui.rect(Rect.xywh(kr.x, y, w, h), col.alpha(200));
        }
    }
    // The same note in the other octaves, faintly (docs/40 §Octaves).
    if (echo != 0 and !drum) {
        var rj: i32 = 0;
        while (pitchOfRow(rj)) |pitch| : (rj += 1) {
            if (echo & (@as(u12, 1) << @intCast(pitch % 12)) == 0) continue;
            if (lit & (@as(u128, 1) << @intCast(pitch)) != 0) continue;
            const fy = pitchTopY(r, pitch);
            if (fy + view.row_h < r.y or fy > r.y + r.height) continue;
            const y = ipx(fy);
            const h = ipx(fy + view.row_h) - y;
            const w = if (isBlackKey(pitch)) bw else kr.w - 1;
            ui.rect(Rect.xywh(kr.x, y, w, h), col.alpha(if (isBlackKey(pitch)) 110 else 80));
        }
    }
    // Seam against the grid.
    ui.rect(Rect.xywh(kr.right() - 1, kr.y, 1, kr.h), ui_style.edge);
}

/// A scale's mark on a key: a track-color stripe down its left edge,
/// solid on the root.
fn scaleMark(ui: *Ui, x: i32, y: i32, h: i32, pitch: u8, col: ui_style.Color) void {
    if (!scaleActive() or !inScale(pitch)) return;
    if (isRootPitch(pitch)) {
        ui.rect(Rect.xywh(x, y, 3, h), col);
    } else ui.rect(Rect.xywh(x, y, 2, h), col.alpha(120));
}

fn pitchClasses(set: u128) u12 {
    var out: u12 = 0;
    var s = set;
    while (s != 0) {
        const p: u8 = @intCast(@ctz(s));
        out |= @as(u12, 1) << @intCast(p % 12);
        s &= s - 1;
    }
    return out;
}

/// The note a click would add under the pointer (DRAW, or ⌘ held, over
/// empty grid), if any.
fn hoverGhost(grid: c.rl.Rectangle, clip: Clip, edit_snap: snap_mod.Setting, m: pane.Mouse) ?Note {
    if (draw_active or pane.hasActiveDrag() or box.active) return null;
    if (mode == .select and !gesture.mods().cmd) return null;
    if (!pane.contains(grid, m.x, m.y) or menu.active()) return null;
    if (findNoteAt(grid, clip, m.x, m.y) != null) return null;
    const pitch = pitchAtY(grid, m.y) orelse return null;
    return .{
        .pitch = snapPitchToScale(pitch),
        .start_beat = snap_mod.snapDownPositive(edit_snap, beatAtX(grid, m.x), altBypassSnap()),
        .length_beats = defaultNoteBeats(edit_snap),
    };
}

/// Outlines of `n` in every other octave on the roll.
fn drawOctaveGhosts(ui: *Ui, grid: c.rl.Rectangle, n: Note, col: ui_style.Color) void {
    if (note_map.len > 0) return;
    var p: i32 = @as(i32, n.pitch % 12);
    while (p <= KEY_HI) : (p += 12) {
        if (p < KEY_LO or p == n.pitch) continue;
        var g = n;
        g.pitch = @intCast(p);
        const nr = frectRl(noteRect(grid, g));
        ui.rect(nr, col.alpha(22));
        ui.bevel(nr, col.alpha(110), col.alpha(110));
    }
}

/// The notes a recording pass holds open, growing to the playhead.
fn drawTakePreview(ui: *Ui, grid: c.rl.Rectangle, clip: Clip, col: ui_style.Color) void {
    const t = &musical_keys.take;
    if (!t.active or t.open == 0) return;
    for (0..128) |p| {
        if (t.open & (@as(u128, 1) << @intCast(p)) == 0) continue;
        const s = (t.open_start[p] - clip.start_beat) * cur_rate;
        const e = (t.last_beat - clip.start_beat) * cur_rate;
        const nr = frectRl(noteRect(grid, .{ .pitch = @intCast(p), .start_beat = s, .length_beats = @max(e - s, 1.0 / 64.0) }));
        ui.rect(nr, col);
        ui.bevel(nr, ui_style.rec, ui_style.rec);
    }
}

/// Note grid (flat glass): lit rows for white keys / in-scale / mapped
/// pitches, root rows a step brighter, octave lines under the Cs, then the
/// swung snap sub-grid and the meter's beat and bar lines.
fn drawGrid(ui: *Ui, r: c.rl.Rectangle, edit_snap: snap_mod.Setting, col: ui_style.Color, pressed: u128, echo: u12) void {
    const gr = bridge.fromRl(r);
    ui.rect(gr, ui_style.pane);
    // A scale tints its rows faintly in the track's color, the root's a
    // step more; the rest fall back a little (docs/40 §Scale).
    const scale_on = scaleActive();
    const in_key = ui_style.pane_alt.mix(col, 0.05);
    const root_row = ui_style.pane_alt.mix(col, 0.12);
    const off_key = ui_style.pane.shade(-3);

    var ri: i32 = 0;
    while (pitchOfRow(ri)) |pitch| : (ri += 1) {
        const fy = pitchTopY(r, pitch);
        if (fy + view.row_h >= r.y and fy <= r.y + r.height) {
            const y = ipx(fy);
            const h = ipx(fy + view.row_h) - y;
            const lit = if (note_map.len > 0)
                mapLabel(pitch) != null
            else if (scaleActive())
                inScale(pitch)
            else
                !isBlackKey(pitch);
            const row = Rect.xywh(gr.x, y, gr.w, h);
            if (scale_on) {
                ui.rect(row, if (!lit) off_key else if (isRootPitch(pitch)) root_row else in_key);
            } else if (lit) ui.rect(row, ui_style.pane_alt);
            if (pressed & (@as(u128, 1) << @intCast(pitch)) != 0) {
                ui.rect(row, col.alpha(30));
            } else if (echo & (@as(u12, 1) << @intCast(pitch % 12)) != 0) ui.rect(row, col.alpha(14));
            if (pitch % 12 == 0 and !collapsed()) ui.rect(Rect.xywh(gr.x, y + h - 1, gr.w, 1), ui_style.grid_beat);
            if (collapsed()) ui.rect(Rect.xywh(gr.x, y + h - 1, gr.w, 1), ui_style.edge);
        }
    }

    // Beat and bar lines from the song's meter (absolute, no swing:
    // notes are written straight and the groove moves them as they play).
    timeline.gridLines(ui, r, axis(r), edit_snap);
}

/// The transport's position while it plays inside the clip: one amber
/// line from the ruler down through the lanes, like the arrangement's.
fn drawPlayhead(ui: *Ui, grid: c.rl.Rectangle, top: f32, bottom: f32, local_beat: f64, within: [2]f64) void {
    if (local_beat < within[0] or local_beat >= within[1]) return;
    const x = ceBeatToX(grid.x, local_beat);
    if (x < grid.x or x >= grid.x + grid.width) return;
    ui.rect(Rect.xywh(ipx(x), ipx(top), 1, ipx(bottom - top)), ui_style.accent);
}

/// Past the clip end the glass goes to chassis; the end itself is a red line.
fn drawClipEndOverlay(ui: *Ui, r: c.rl.Rectangle, clip: Clip) void {
    // Several clips shown: outside the edited one is dimmed, not hidden,
    // so the others' ghosts read through.
    const shade = if (shown_n > 1) ui_style.chassis.alpha(150) else ui_style.chassis;
    const start_x = r.x - view.scroll_x;
    if (start_x > r.x) ui.rect(frect(r.x, r.y, @min(start_x, r.x + r.width) - r.x, r.height), shade);
    if (shown_n > 1 and start_x >= r.x and start_x < r.x + r.width) ui.rect(frect(start_x, r.y, 1, r.height), ui_style.rec);
    const end_x = r.x + @as(f32, @floatCast(clipLen(clip.length_beats))) * view.px_per_beat - view.scroll_x;
    if (end_x >= r.x + r.width) return;
    const x0 = @max(end_x, r.x);
    ui.rect(frect(x0, r.y, r.x + r.width - x0, r.height), shade);
    if (end_x >= r.x) ui.rect(frect(end_x, r.y, 1, r.height), ui_style.rec);
}

/// Notes: dark rim, body brightness follows velocity, a lit top line;
/// amber outline when selected.
fn drawExistingNotes(ui: *Ui, grid: c.rl.Rectangle, clip: Clip, col: ui_style.Color, play: ?f64, lit: u128) void {
    const rim = col.mix(ui_style.chassis, 0.55);
    for (clip.notes()) |note| {
        // Sounding under the playhead: lit (docs/31 §Note editing).
        const now = if (play) |pb| pb >= note.start_beat and pb < note.start_beat + note.length_beats and lit & (@as(u128, 1) << @intCast(note.pitch)) != 0 else false;
        const fr = noteRect(grid, note);
        if (fr.x + fr.width < grid.x or fr.x > grid.x + grid.width) continue;
        if (fr.y + fr.height < grid.y or fr.y > grid.y + grid.height) continue;
        const nr = frectRl(fr);
        const vel = @as(f32, @floatFromInt(note.velocity)) / 127.0;
        const fill = if (now) col.mix(ui_style.text, 0.45) else col.mix(ui_style.pane, 0.55 * (1 - vel));
        ui.rect(nr, rim);
        if (nr.w > 2 and nr.h > 2) {
            ui.rect(nr.inset(1), fill);
            ui.rect(Rect.xywh(nr.x + 1, nr.y + 1, nr.w - 2, 1), fill.mix(ui_style.text, 0.35));
        }
        if (note.selected) ui.bevel(nr, ui_style.accent, ui_style.accent);
        if (note.chance < 100 and nr.w > 2 and nr.h > 3) {
            const w = @max(1, @divFloor((nr.w - 2) * @as(i32, note.chance), 100));
            ui.rect(Rect.xywh(nr.x + 1, nr.bottom() - 3, nr.w - 2, 2), ui_style.chassis);
            if (note.chance > 0) ui.rect(Rect.xywh(nr.x + 1, nr.bottom() - 3, w, 2), ui_style.text);
            if (!overlayActive(&clip) and nr.contains(ui.in.ix(), ui.in.iy())) {
                var tip: [48]u8 = undefined;
                menu.tip(ui, nr, std.fmt.bufPrint(&tip, "Chance {d}%{s}", .{ note.chance, if (note.chance_link) " linked" else "" }) catch "");
            }
        }
        // Where the groove plays it, when that isn't where it's written.
        if (cur_rate == 1) if (groove_mod.active) |cx| {
            const on = clip.start_beat + note.start_beat;
            const p = groove_mod.play(cx, cur_groove, on, on + note.length_beats, note.pitch, note.velocity);
            const dx = (p.on - on) * view.px_per_beat;
            if (@abs(dx) >= 1) {
                const tx = ipx(fr.x + @as(f32, @floatCast(dx)));
                ui.rect(Rect.xywh(tx, nr.y - 1, 1, nr.h + 2), ui_style.text);
            }
        };
    }
}

/// The track's groove, for the played-position ticks.
var cur_groove: groove_mod.TrackGroove = .{};

/// Velocity lane: a faceplate label tile under the keyboard, then a 3px
/// stem per note (height = velocity) with a lit cap over flat glass;
/// selected stems carry an amber cap.
fn drawVelocityLane(ui: *Ui, label_r: c.rl.Rectangle, r: c.rl.Rectangle, grid: c.rl.Rectangle, clip: *Clip, col: ui_style.Color, edit_snap: snap_mod.Setting) void {
    var lr = bridge.fromRl(label_r);
    const toggle = lr.cutTop(if (chance_lane) @divFloor(lr.h, 2) else lr.h);
    if (ctl.button(ui, toggle, "stemMode", null, .{ .label = if (chance_lane) "%" else "VEL", .flush = true })) {
        chance_lane = !chance_lane;
    }
    menu.tip(ui, toggle, "Switch velocity and chance (%). Shift-drag a stem for fine control");
    if (chance_lane and !lr.empty()) {
        var linked = true;
        var any = false;
        for (clip.notes()) |n| if (n.selected) {
            any = true;
            linked = linked and n.chance_link;
        };
        linked = linked and any;
        if (ctl.button(ui, lr, "linkChance", &linked, .{ .kind = .latch, .label = "LK", .flush = true, .disabled = !any, .led = ui_style.accent })) {
            for (clip.editNotes()) |*n| if (n.selected) {
                n.chance_link = linked;
            };
        }
        menu.tip(ui, lr, "Link the chance rolls of selected notes with the same attack");
    }
    const vr = bridge.fromRl(r);
    ui.rect(vr, ui_style.pane);
    ui.rect(Rect.xywh(vr.x, vr.y, vr.w, 1), ui_style.edge);
    ui.clip(vr);
    defer ui.unclip();

    const base_y = r.y + r.height - velBottomPad();
    const max_h = base_y - (r.y + velTopPad());
    const n = layoutStems(r, grid, clip.*);
    const hot: ?usize = if (velocity_active) velocity_drag_idx else if (pane.contains(r, ui.in.mx, ui.in.my)) nearestStem(r, clip.*, ui.in.mx, ui.in.my, n) else null;
    ui.rect(frect(r.x, base_y, r.width, 1), ui_style.grid_bar);
    for (stems[0..n]) |st| {
        const note = clip.notes()[st.idx];
        const stem = frect(st.x, base_y - stemHeight(note, max_h), STEM_W, stemHeight(note, max_h));
        if (human_panel and note.selected and !chance_lane) {
            const edit = human.change(&note, st.idx, snap_mod.activeStep(edit_snap, false) orelse 0.25, false);
            const x = st.x + @as(f32, @floatCast(edit.start - note.start_beat)) * view.px_per_beat;
            const y = base_y - max_h * @as(f32, @floatFromInt(edit.velocity)) / 127;
            ui.rect(frect(x - 1, y, STEM_W + 2, 2), ui_style.text);
        }
        ui.rect(stem, if (note.selected) col else col.mix(ui_style.pane, 0.5));
        ui.rect(Rect.xywh(stem.x, stem.y, STEM_W, 2), if (note.selected) ui_style.accent else col);
    }
    if (hot) |idx| if (idx < clip.notes().len and (velocity_active or pane.contains(r, ui.in.mx, ui.in.my))) {
        const note = clip.notes()[idx];
        var buf: [16]u8 = undefined;
        const text = if (chance_lane) std.fmt.bufPrint(&buf, "{d}%", .{note.chance}) catch "" else std.fmt.bufPrint(&buf, "{d}", .{note.velocity}) catch "";
        const tag = Rect.xywh(std.math.clamp(ui.in.ix() + 6, vr.x, @max(vr.x, vr.right() - 36)), vr.y + 2, 36, 14);
        ui.rect(tag, ui_style.well);
        ui.textIn(&ui.fonts.legend, tag, text, ui_style.accent, .center, true);
    };
}

const STEM_W: i32 = 3;
const STEM_STEP: f32 = 4;
const MAX_STEMS: usize = 4096;

/// One note's stem in the velocity lane.
const Stem = struct { idx: u32, x: f32 };
var stems: [MAX_STEMS]Stem = undefined;

fn stemHeight(note: Note, max_h: f32) f32 {
    const ratio = if (chance_lane) @as(f32, @floatFromInt(note.chance)) / 100 else @as(f32, @floatFromInt(note.velocity)) / 127;
    return @max(2, ratio * max_h);
}

/// Where each visible note's stem stands, into `stems` (draw order). Notes
/// that start together (a chord) would hide each other on one line, so
/// they fan out to the right, as far as the next start leaves room; where
/// there is none, the lowest velocity draws last so every cap shows.
fn layoutStems(r: c.rl.Rectangle, grid: c.rl.Rectangle, clip: Clip) usize {
    var n: usize = 0;
    for (clip.notes(), 0..) |note, i| {
        const nr = noteRect(grid, note);
        if (nr.x + nr.width < r.x or nr.x > r.x + r.width) continue;
        if (n >= MAX_STEMS) break;
        stems[n] = .{ .idx = @intCast(i), .x = nr.x };
        n += 1;
    }
    const notes = clip.notes();
    std.sort.pdq(Stem, stems[0..n], notes, struct {
        fn before(ns: []const Note, a: Stem, b: Stem) bool {
            const na = ns[a.idx];
            const nb = ns[b.idx];
            if (na.start_beat != nb.start_beat) return na.start_beat < nb.start_beat;
            return na.pitch < nb.pitch;
        }
    }.before);
    var i: usize = 0;
    while (i < n) {
        var j = i + 1;
        while (j < n and @abs(notes[stems[j].idx].start_beat - notes[stems[i].idx].start_beat) < 1e-4) j += 1;
        const count = j - i;
        if (count > 1) {
            const room = (if (j < n) stems[j].x else r.x + r.width) - stems[i].x;
            const step = std.math.clamp(@floor((room - @as(f32, STEM_W) - 1) / @as(f32, @floatFromInt(count - 1))), 0, STEM_STEP);
            if (step >= 2) {
                for (stems[i..j], 0..) |*st, k| st.x += step * @as(f32, @floatFromInt(k));
            } else {
                // Tallest first, so the shorter ones stay in front.
                std.sort.insertion(Stem, stems[i..j], notes, struct {
                    fn before(ns: []const Note, a: Stem, b: Stem) bool {
                        return if (chance_lane) ns[a.idx].chance > ns[b.idx].chance else ns[a.idx].velocity > ns[b.idx].velocity;
                    }
                }.before);
            }
        }
        i = j;
    }
    return n;
}

/// The ENV strip: the clip lane picked in its menu, edited with the lane
/// gestures (docs/22 §Editing curves). The label opens the target picker;
/// picking a target the clip already automates switches to it.
fn drawEnvelopeStrip(
    ui: *Ui,
    alloc: std.mem.Allocator,
    label_r: c.rl.Rectangle,
    strip: c.rl.Rectangle,
    grid: c.rl.Rectangle,
    clip: *Clip,
    track: *track_mod.Track,
    edit_snap: snap_mod.Setting,
    col: ui_style.Color,
    m: pane.Mouse,
) void {
    ui.pushId("env");
    defer ui.popId();
    // Expression mode with notes selected: the strip edits their pressure,
    // slide or gain curve instead (docs/22 §Note expression).
    if (expr_mode and !collapsed() and clip.selectedCount() > 0) {
        drawNoteDimStrip(ui, alloc, label_r, strip, clip, edit_snap, col, m);
        return;
    }
    const has_lane = clip.lanes.items.len > 0;
    if (env_lane >= clip.lanes.items.len) env_lane = 0;
    const over = overlayActive(clip);
    const r = if (over) grid else strip;
    var labels = bridge.fromRl(label_r);
    const label = labels.cutTop(@divFloor(labels.h, 2));
    if (ctl.button(ui, labels, "overlay", &overlay, .{ .kind = .latch, .label = "OVR", .led = ui_style.accent, .flush = true, .disabled = !has_lane or expr_mode })) {
        human_panel = false;
        cancelAllDrags();
    }
    menu.tip(ui, labels, "Edit this automation lane over the notes. Click again to return");
    if (ctl.button(ui, label, "pick", null, .{ .label = "ENV", .flush = true })) lane_targets.open(ENV_MENU_KEY, label);
    menu.tip(ui, label, "Pick the clip automation to show, or add one");

    if (!has_lane) {
        const vr = bridge.fromRl(r);
        ui.rect(vr, ui_style.pane.shade(-3));
        ui.rect(Rect.xywh(vr.x, vr.y, vr.w, 1), ui_style.edge);
        _ = ui.text(&ui.fonts.legend, vr.x + 4, vr.y + 16, "NO CLIP AUTOMATION: CLICK ENV TO ADD A LANE", ui_style.text_mute);
        if (m.left_pressed and pane.contains(r, m.x, m.y)) lane_targets.open(ENV_MENU_KEY, vr);
    } else {
        const lane = &clip.lanes.items[env_lane];
        var nb: [64]u8 = undefined;
        const info = lane_targets.laneInfo(&nb, track, lane);
        if (over) {
            const panel = ui.plate(bridge.fromRl(strip), .{});
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "OVERLAY   {s}     DOUBLE-CLICK TO ADD A POINT     OVR TO RETURN", .{info.name}) catch info.name;
            ui.textIn(&ui.fonts.legend, panel.inset(4), msg, ui_style.text_dim, .left, true);
        }
        const res = auto_lane.draw(ui, alloc, lane, .{
            .rect = r,
            .timeline_x0 = r.x,
            .scroll_x = view.scroll_x,
            .px_per_beat = view.px_per_beat,
            .edit_snap = edit_snap,
            .color = if (over) ui_style.auto else col,
            .overlay = over,
            .lo = info.lo,
            .hi = info.hi,
            .key = pane.keyFromIds(0xE7E1_1A4E_0000_0001, @intFromPtr(clip), env_lane),
            .name = info.name,
            .fmt = .{ .ctx = &info.fmt, .f = lane_targets.formatLane, .parse = lane_targets.parseLane },
        }, m);
        if (res.pressed) clip.deselectAll();
        // Past the clip's end nothing plays.
        const end_x = ceBeatToX(r.x, clipLen(clip.length_beats));
        if (end_x < r.x + r.width) {
            const x0 = @max(end_x, r.x);
            ui.rect(frect(x0, r.y, r.x + r.width - x0, r.height), ui_style.chassis.alpha(150));
        }
    }

    const picked = lane_targets.tick(ENV_MENU_KEY, track, .{ .lanes = clip.lanes.items, .remove = has_lane }) orelse return;
    switch (picked) {
        .remove => if (has_lane) {
            clip.removeLane(alloc, env_lane);
            if (clip.lanes.items.len == 0) overlay = false;
            env_lane = 0;
        },
        .target => |pk| {
            for (clip.lanes.items, 0..) |*l, i| if (l.target.eql(pk.target)) {
                env_lane = i;
                return;
            };
            _ = clip.laneFor(alloc, pk.target, pk.stepped) catch return;
            env_lane = clip.lanes.items.len - 1;
        },
    }
}

var env_dim: clip_mod.ExprDim = .gain;
const DIM_MENU_KEY: u64 = 0xE7E1_D1E5_0000_0001;
/// A scratch lane the note curve is edited through, copied from the note
/// every frame and written back to every selected note.
var dim_lane: automation.Lane = .{ .target = automation.Target.volume() };

const DimFmt = struct { dim: clip_mod.ExprDim };

fn formatDim(ctx: *const anyopaque, v: f32, buf: []u8) []const u8 {
    const f: *const DimFmt = @ptrCast(@alignCast(ctx));
    return switch (f.dim) {
        .gain => std.fmt.bufPrint(buf, "{d:.1} DB", .{v}) catch "?",
        .pressure, .slide => std.fmt.bufPrint(buf, "{d:.2}", .{v}) catch "?",
    };
}

fn parseDim(ctx: *const anyopaque, text: []const u8) ?f32 {
    const f: *const DimFmt = @ptrCast(@alignCast(ctx));
    var t = std.mem.trim(u8, text, " \t");
    if (f.dim == .gain and std.ascii.endsWithIgnoreCase(t, "db")) t = std.mem.trim(u8, t[0 .. t.len - 2], " ");
    return std.fmt.parseFloat(f32, t) catch null;
}

fn dimName(d: clip_mod.ExprDim) []const u8 {
    return switch (d) {
        .pressure => "PRESSURE",
        .slide => "SLIDE",
        .gain => "GAIN",
    };
}

/// The selected notes' pressure/slide/gain curve, timed from the first
/// selected note's start. Edits apply to every selected note.
fn drawNoteDimStrip(
    ui: *Ui,
    alloc: std.mem.Allocator,
    label_r: c.rl.Rectangle,
    r: c.rl.Rectangle,
    clip: *Clip,
    edit_snap: snap_mod.Setting,
    col: ui_style.Color,
    m: pane.Mouse,
) void {
    const label = bridge.fromRl(label_r);
    if (ctl.button(ui, label, "dim", null, .{ .label = switch (env_dim) {
        .pressure => "PRES",
        .slide => "SLID",
        .gain => "GAIN",
    }, .flush = true })) menu.openBelow(DIM_MENU_KEY, label);
    menu.tip(ui, label, "Which per-note curve to edit: pressure, slide or gain");
    if (menu.isOpen(DIM_MENU_KEY)) {
        const items = [_]menu.Item{
            .{ .label = "Pressure", .id = 0 },
            .{ .label = "Slide", .id = 1 },
            .{ .label = "Gain", .id = 2 },
        };
        if (menu.pick(DIM_MENU_KEY, &items)) |id| env_dim = @enumFromInt(id);
    }
    var first: ?usize = null;
    for (clip.notes(), 0..) |n, i| if (n.selected) {
        first = i;
        break;
    };
    const ni = first orelse return;
    const note = &clip.notes()[ni];
    const cv = note.dimConst(env_dim);
    const rg = clip_mod.dimRange(env_dim);
    dim_lane.points.clearRetainingCapacity();
    dim_lane.points.appendSlice(alloc, cv.points()) catch return;
    var name_buf: [48]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "NOTE {s}{s}", .{ dimName(env_dim), if (clip.selectedCount() > 1) " (ALL SELECTED)" else "" }) catch "NOTE";
    const fmt_ctx = DimFmt{ .dim = env_dim };
    const res = auto_lane.draw(ui, alloc, &dim_lane, .{
        .rect = r,
        .timeline_x0 = r.x + @as(f32, @floatCast(note.start_beat)) * view.px_per_beat,
        .scroll_x = view.scroll_x,
        .px_per_beat = view.px_per_beat,
        .edit_snap = edit_snap,
        .color = col,
        .lo = rg.lo,
        .hi = rg.hi,
        .key = pane.keyFromIds(0xD1E5_1A4E_0000_0001, @intFromPtr(clip), ni),
        .name = name,
        .fmt = .{ .ctx = &fmt_ctx, .f = formatDim, .parse = parseDim },
    }, m);
    // Outside the note nothing plays.
    const x0 = ceBeatToX(r.x, note.start_beat);
    const x1 = ceBeatToX(r.x, note.start_beat + note.length_beats);
    if (x0 > r.x) ui.rect(frect(r.x, r.y, x0 - r.x, r.height), ui_style.chassis.alpha(150));
    if (x1 < r.x + r.width) ui.rect(frect(@max(x1, r.x), r.y, r.x + r.width - @max(x1, r.x), r.height), ui_style.chassis.alpha(150));
    if (!res.edited) {
        // Keep point selection across frames.
        const n = @min(dim_lane.points.items.len, clip_mod.MAX_BEND);
        for (dim_lane.points.items[0..n], 0..) |pt, i| if (i < cv.n) {
            if (cv.pts[i].selected != pt.selected)
                clip.editNotes()[ni].dim(env_dim).pts[i].selected = pt.selected;
        };
        return;
    }
    const n: u8 = @intCast(@min(dim_lane.points.items.len, clip_mod.MAX_BEND));
    for (clip.editNotes()) |*other| {
        if (!other.selected) continue;
        const oc = other.dim(env_dim);
        @memcpy(oc.pts[0..n], dim_lane.points.items[0..n]);
        oc.n = n;
        for (oc.slice()) |*pt| pt.value = std.math.clamp(pt.value, rg.lo, rg.hi);
    }
}

/// Delete key in the piano roll: the selected envelope points win over
/// notes.
pub fn deleteSelectedPoints(tracks: []track_mod.Track, selected: ?ClipRef) bool {
    const res = resolveClip(tracks, selected) orelse return false;
    var any = false;
    for (res.clip.lanes.items) |*l| if (l.selectedCount() > 0) {
        l.removeSelected();
        any = true;
    };
    // Selected pitch and pressure/slide/gain points on notes.
    if (expr_mode) for (res.clip.editNotes()) |*n| {
        var i: usize = n.bend_n;
        while (i > 0) {
            i -= 1;
            if (n.bend[i].selected) {
                n.removeBend(i);
                any = true;
            }
        }
        for (&n.dims) |*cv| {
            var w: u8 = 0;
            for (cv.points()) |pt| {
                if (pt.selected) continue;
                cv.pts[w] = pt;
                w += 1;
            }
            if (w != cv.n) any = true;
            cv.n = w;
        }
    };
    return any;
}

fn velTopPad() f32 {
    return 6;
}
fn velBottomPad() f32 {
    return 3;
}

fn handleVelocityLane(r: c.rl.Rectangle, grid: c.rl.Rectangle, clip: *Clip, m: pane.Mouse) bool {
    if (velocity_active) {
        if (!pane.isDraggingKey(VELOCITY_KEY) or !m.left_down) {
            velocity_active = false;
            velocity_drag_mode = .none;
            pane.cancelDrag();
            return true;
        }
        applyVelocityAt(r, clip, m.y);
        pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 3);
        return true;
    }

    if (!pane.contains(r, m.x, m.y)) return false;
    pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 1);
    if (!m.left_pressed or pane.hasActiveDrag()) return true;
    const idx = findVelocityBarAt(r, grid, clip.*, m.x, m.y) orelse return true;
    if (!pane.tryStartDrag(VELOCITY_KEY)) return true;
    velocity_active = true;
    velocity_drag_idx = idx;
    const original = clip.notes()[idx];
    fine_stem = if (gesture.mods().shift) .{ .y = m.y, .start = @floatFromInt(if (chance_lane) original.chance else original.velocity) } else null;
    if (clip.notes()[idx].selected) {
        velocity_drag_mode = .selected;
    } else {
        clip.deselectAll();
        clip.editNotes()[idx].selected = true;
        velocity_drag_mode = .one;
    }
    applyVelocityAt(r, clip, m.y);
    return true;
}

fn applyVelocityAt(r: c.rl.Rectangle, clip: *Clip, y: f32) void {
    const top = r.y + velTopPad();
    const bottom = r.y + r.height - velBottomPad();
    const norm = 1.0 - std.math.clamp((y - top) / @max(1, bottom - top), 0.0, 1.0);
    const fine: ?f32 = if (fine_stem) |drag| @round(drag.start + (drag.y - y) * 0.5) else null;
    const velocity: u8 = @intFromFloat(std.math.clamp(fine orelse @round(norm * 127.0), 1, 127));
    if (velocity_drag_mode == .none) return;
    const chance: u8 = @intFromFloat(std.math.clamp(fine orelse @round(norm * 100), 0, 100));
    for (clip.editNotes(), 0..) |*note, i| {
        if (if (velocity_drag_mode == .one) i != velocity_drag_idx else !note.selected) continue;
        if (chance_lane) note.chance = chance else note.velocity = velocity;
    }
}

/// The stem under x, and among stems stacked there the one whose cap is
/// nearest the pointer's height `y`.
fn findVelocityBarAt(r: c.rl.Rectangle, grid: c.rl.Rectangle, clip: Clip, x: f32, y: f32) ?usize {
    return nearestStem(r, clip, x, y, layoutStems(r, grid, clip));
}

fn nearestStem(r: c.rl.Rectangle, clip: Clip, x: f32, y: f32, n: usize) ?usize {
    const base_y = r.y + r.height - velBottomPad();
    const max_h = base_y - (r.y + velTopPad());
    var best: ?usize = null;
    var best_d: f32 = std.math.inf(f32);
    for (stems[0..n]) |st| {
        const note = clip.notes()[st.idx];
        if (x < st.x - 2 or x > st.x + @as(f32, STEM_W) + 2) continue;
        const cap = base_y - stemHeight(note, max_h);
        // A selected stem wins a near tie: it is the one being worked.
        const d = @abs(y - cap) - if (note.selected) @as(f32, 1) else 0;
        if (d < best_d) {
            best_d = d;
            best = st.idx;
        }
    }
    return best;
}

/// A folded-away pitch lands far above the grid, so its notes neither draw
/// nor take clicks.
fn pitchTopY(r: c.rl.Rectangle, pitch: u8) f32 {
    const pitch_row = rowOf(pitch) orelse return r.y - 1.0e7;
    return r.y + @as(f32, @floatFromInt(pitch_row)) * view.row_h - view.scroll_y;
}

fn noteRect(grid: c.rl.Rectangle, note: Note) c.rl.Rectangle {
    const y = pitchTopY(grid, note.pitch);
    const x = grid.x + @as(f32, @floatCast(note.start_beat)) * view.px_per_beat - view.scroll_x;
    const w = @max(@as(f32, @floatCast(note.length_beats)) * view.px_per_beat, 2);
    return pane.rect(x, y + 1, w, view.row_h - 2);
}

// ── Input ────────────────────────────────────────────────────────────

fn handleInput(
    ui: *Ui,
    grid: c.rl.Rectangle,
    clip: *Clip,
    alloc: std.mem.Allocator,
    edit_snap: snap_mod.Setting,
    m: pane.Mouse,
    preview: Voicing,
) void {
    if (updateInProgressDrag(grid, clip, alloc, edit_snap, m)) return;

    if (pane.contains(grid, m.x, m.y) and !pane.hasActiveDrag()) {
        if (findNoteAt(grid, clip.*, m.x, m.y)) |h| {
            pane.requestCursor(gesture.edgeCursor(h.part), 1);
        }
    }

    if (!m.left_pressed and !m.right_pressed) return;
    if (!pane.contains(grid, m.x, m.y)) return;
    if (pane.hasActiveDrag()) return;

    if (m.right_pressed) {
        context_target = .{
            .beat = snap_mod.snapDownPositive(edit_snap, beatAtX(grid, m.x), altBypassSnap()),
            .pitch = pitchAtY(grid, m.y),
        };
        if (findNoteAt(grid, clip.*, m.x, m.y)) |h| {
            if (!clip.notes()[h.idx].selected) {
                clip.deselectAll();
                clip.editNotes()[h.idx].selected = true;
            }
        }
        _ = menu.openContext(ui, PR_CONTEXT_KEY, bridge.fromRl(grid));
        return;
    }

    const pitch = pitchAtY(grid, m.y) orelse return;
    // Drawn notes land on the swung grid (matches the shifted off-beat lines).
    const beat = blk: {
        const snapped = snap_mod.snapDownPositive(edit_snap, beatAtX(grid, m.x), altBypassSnap());
        break :blk snapped;
    };
    const hit = findNoteAt(grid, clip.*, m.x, m.y);
    const md = gesture.mods();
    const toggle = md.shift or md.cmd;
    const proposed = if (preview.count != 0) preview else voicing(snapPitchToScale(pitch));
    const drawn = just_drawn;
    just_drawn = null;

    // Double-click (docs/31 §Pointer): on a note deletes it (unless the
    // first click of the pair just drew it), on empty grid adds one.
    if (m.double_clicked) {
        if (hit) |h| {
            if (drawn == null or drawn.? != h.idx) {
                cancelAllDrags();
                clip.removeNoteAt(h.idx);
                return;
            }
        } else {
            insertVoicing(clip, alloc, proposed, beat, defaultNoteBeats(edit_snap)) catch {};
            return;
        }
    }

    // A note: click selects (⇧/⌘ toggles), drag moves, an edge resizes
    // from that end; the same in both modes.
    if (hit) |h| {
        if (!toggle) note_range = null;
        const n = &clip.editNotes()[h.idx];
        if (h.part != .body) {
            if (!n.selected) {
                if (!toggle) clip.deselectAll();
                n.selected = true;
            }
            beginResize(alloc, clip.*, m, h.part == .left) catch {};
        } else {
            if (toggle) {
                n.selected = !n.selected;
            } else if (!n.selected) {
                clip.deselectAll();
                n.selected = true;
            }
            beginMove(alloc, clip.*, m) catch {};
        }
        return;
    }

    // Ghosts are visual guides. Only notes in the active clip take hits.
    if (mode != .select or md.cmd) {
        if (!pane.tryStartDrag(DRAW_KEY)) return;
        draw_active = true;
        draw_pitch = snapPitchToScale(pitch);
        drawn_tones = proposed;
        draw_start_beat = beat;
        draw_current_beat = beat + defaultNoteBeats(edit_snap);
        draw_start_x = m.x;
        return;
    }
    if (!md.shift) clip.deselectAll();
    cursor = .{ .beat = beat / cur_rate + clip.start_beat, .pitch = pitch };
    _ = box.begin(BOX_KEY, m, md.shift);
}

const Hit = struct { idx: u32, part: gesture.Part };

/// The topmost note under the pointer and which part of it (docs/31
/// §Pointer: edges reach a little outside a note, so a note under the
/// pointer wins over a neighbour's edge zone).
fn findNoteAt(grid: c.rl.Rectangle, clip: Clip, x: f32, y: f32) ?Hit {
    for ([_]bool{ true, false }) |inside| {
        var i: usize = clip.notes().len;
        while (i > 0) {
            i -= 1;
            const nr = noteRect(grid, clip.notes()[i]);
            if (inside and !pane.contains(nr, x, y)) continue;
            const part = gesture.rectPart(nr, x, y) orelse continue;
            return .{ .idx = @intCast(i), .part = part };
        }
    }
    return null;
}

fn updateInProgressDrag(
    grid: c.rl.Rectangle,
    clip: *Clip,
    alloc: std.mem.Allocator,
    edit_snap: snap_mod.Setting,
    m: pane.Mouse,
) bool {
    if (draw_active) {
        updateDraw(grid, clip, alloc, edit_snap, m);
        return true;
    }
    if (box.active) {
        updateBox(grid, clip, edit_snap, m);
        return true;
    }
    if (move_active) {
        updateMove(grid, clip, edit_snap, m);
        return true;
    }
    if (resize_active) {
        updateResize(grid, clip, edit_snap, m);
        return true;
    }
    return false;
}

fn updateDraw(grid: c.rl.Rectangle, clip: *Clip, alloc: std.mem.Allocator, edit_snap: snap_mod.Setting, m: pane.Mouse) void {
    if (!pane.isDraggingKey(DRAW_KEY) or !m.left_down) {
        const start = @min(draw_start_beat, draw_current_beat);
        const end = @max(draw_start_beat, draw_current_beat);
        const len = @max(end - start, minNoteBeats(edit_snap));
        insertVoicing(clip, alloc, drawn_tones, start, len) catch |err| std.log.err("add notes failed: {s}", .{@errorName(err)});
        draw_active = false;
        pane.cancelDrag();
        return;
    }
    if (@abs(m.x - draw_start_x) >= gesture.DRAG_THRESHOLD) {
        draw_current_beat = snap_mod.snapPositive(edit_snap, beatAtX(grid, m.x), altBypassSnap());
    }
}

fn updateBox(grid: c.rl.Rectangle, clip: *Clip, edit_snap: snap_mod.Setting, m: pane.Mouse) void {
    // A box dragged to the edge of the grid scrolls it.
    const pull = box.edgePull(m, grid, c.rl.GetFrameTime());
    if (pull[0] != 0 or pull[1] != 0) {
        const sx = view.scroll_x;
        const sy = view.scroll_y;
        view.scroll_x += pull[0];
        view.scroll_y += pull[1];
        clampScroll(grid, clip.*);
        box.shift(view.scroll_x - sx, view.scroll_y - sy);
    }
    if (box.active and box.moved(m)) {
        // The box's stretch of time is the time selection (docs/31).
        const a = snap_mod.snapNearest(edit_snap, @max(0, beatAtX(grid, box.x0)), altBypassSnap());
        const b = snap_mod.snapNearest(edit_snap, @max(0, beatAtX(grid, m.x)), altBypassSnap());
        note_range = if (@abs(b - a) > 1e-9) .{ @min(a, b), @max(a, b) } else null;
    }
    switch (box.finish(m)) {
        .rect => |box_r| for (clip.editNotes()) |*n| {
            if (gesture.overlaps(noteRect(grid, n.*), box_r)) n.selected = true;
        },
        .click => note_range = null,
        .none => {},
    }
}

/// The time selection over the grid: a light wash, its edges marked.
fn drawNoteRange(ui: *Ui, grid: c.rl.Rectangle) void {
    const nr = note_range orelse return;
    const x0 = beatAtXInv(grid, nr[0]);
    const x1 = beatAtXInv(grid, nr[1]);
    const r = frect(x0, grid.y, x1 - x0, grid.height);
    ui.rect(r, ui_style.text.alpha(20));
    ui.rect(Rect.xywh(r.x, r.y, 1, r.h), ui_style.text_dim);
    ui.rect(Rect.xywh(r.right() - 1, r.y, 1, r.h), ui_style.text_dim);
}

fn beatAtXInv(grid: c.rl.Rectangle, beat: f64) f32 {
    return view.beatToX(grid.x, beat);
}

fn beginMove(alloc: std.mem.Allocator, clip: Clip, m: pane.Mouse) !void {
    if (!pane.tryStartDrag(MOVE_KEY)) return;
    move_alloc = alloc;
    move_snaps.clearRetainingCapacity();
    for (clip.notes(), 0..) |n, i| {
        if (n.selected) {
            try move_snaps.append(alloc, .{
                .idx = @intCast(i),
                .start_beat = n.start_beat,
                .pitch = n.pitch,
            });
        }
    }
    if (move_snaps.items.len == 0) {
        pane.cancelDrag();
        return;
    }
    move_active = true;
    move_moved = false;
    move_dup = gesture.mods().alt;
    move_start_mouse_x = m.x;
    move_start_mouse_y = m.y;
}

fn updateMove(grid: c.rl.Rectangle, clip: *Clip, edit_snap: snap_mod.Setting, m: pane.Mouse) void {
    _ = grid;
    if (!pane.isDraggingKey(MOVE_KEY) or !m.left_down) {
        move_active = false;
        pane.cancelDrag();
        return;
    }
    pane.requestCursor(c.rl.MOUSE_CURSOR_POINTING_HAND, 3);
    if (!move_moved) {
        if (@abs(m.x - move_start_mouse_x) < gesture.DRAG_THRESHOLD and @abs(m.y - move_start_mouse_y) < gesture.DRAG_THRESHOLD) return;
        move_moved = true;
        move_notes_before = clip.notes().len;
        // ⌥-drag: copies stay where the notes were (appended, so the
        // drag's indexes hold) and the originals move.
        if (move_dup) for (move_snaps.items) |sn| if (sn.idx < clip.notes().len) {
            var cp = clip.notes()[sn.idx];
            cp.selected = false;
            clip.addNote(move_alloc, cp) catch {};
        };
    }
    // ⌥ that started a duplicate keeps the grid; held later, it frees it.
    const d_beats = snap_mod.snapNearest(edit_snap, @as(f64, (m.x - move_start_mouse_x) / view.px_per_beat), altBypassSnap() and !move_dup);
    const d_rows = std.math.clamp(@as(i32, @intFromFloat(@round((m.y - move_start_mouse_y) / view.row_h))), -127, 127);
    const notes = clip.editNotes();
    for (move_snaps.items) |s| {
        if (s.idx >= notes.len) continue;
        const n = &notes[s.idx];
        const new_start = s.start_beat + d_beats;
        n.start_beat = if (new_start < 0) 0 else new_start;
        if (collapsed()) {
            // Folded: step through the lanes, not the semitones.
            const from = rowOf(s.pitch) orelse continue;
            const to = std.math.clamp(from + d_rows, 0, @as(i32, @intCast(collapsed_count)) - 1);
            n.pitch = pitchOfRow(to) orelse s.pitch;
            continue;
        }
        const new_pitch: i32 = @as(i32, @intCast(s.pitch)) - d_rows; // up = higher pitch
        n.pitch = snapPitchToScale(@intCast(std.math.clamp(new_pitch, 0, 127)));
    }
}

fn beginResize(alloc: std.mem.Allocator, clip: Clip, m: pane.Mouse, left: bool) !void {
    if (!pane.tryStartDrag(RESIZE_KEY)) return;
    resize_snaps.clearRetainingCapacity();
    for (clip.notes(), 0..) |n, i| {
        if (n.selected) {
            try resize_snaps.append(alloc, .{
                .idx = @intCast(i),
                .start = n.start_beat,
                .length = n.length_beats,
            });
        }
    }
    if (resize_snaps.items.len == 0) {
        pane.cancelDrag();
        return;
    }
    resize_active = true;
    resize_left = left;
    resize_start_mouse_x = m.x;
}

fn updateResize(grid: c.rl.Rectangle, clip: *Clip, edit_snap: snap_mod.Setting, m: pane.Mouse) void {
    _ = grid;
    if (!pane.isDraggingKey(RESIZE_KEY) or !m.left_down) {
        resize_active = false;
        pane.cancelDrag();
        return;
    }
    pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 3);
    const d_beats = snap_mod.snapNearest(edit_snap, @as(f64, (m.x - resize_start_mouse_x) / view.px_per_beat), altBypassSnap());
    const min_len = resizeMinNoteBeats(edit_snap, altBypassSnap());
    const notes = clip.editNotes();
    for (resize_snaps.items) |s| {
        if (s.idx >= notes.len) continue;
        const n = &notes[s.idx];
        if (resize_left) {
            // The end stays; the start moves, not past 0 or the end.
            const end = s.start + s.length;
            const start = std.math.clamp(s.start + d_beats, 0, end - min_len);
            n.start_beat = start;
            n.length_beats = end - start;
        } else {
            n.length_beats = @max(min_len, s.length + d_beats);
        }
    }
}

// ── Vertical scrollbar (lazy) ────────────────────────────────────────

fn drawAndHandleScrollbar(ui: *Ui, grid: c.rl.Rectangle, m: pane.Mouse) void {
    const rows = @as(f32, @floatFromInt(rowCount()));
    vbar.run(ui, grid, &view, rows * view.row_h, m, SB_KEY, c.rl.GetTime());
}

// ── Overview / minimap strip ─────────────────────────────────────────

fn drawOverview(
    ui: *Ui,
    strip: c.rl.Rectangle,
    grid: c.rl.Rectangle,
    clip: Clip,
    track_color: ui_style.Color,
    play: ?f64,
    m: pane.Mouse,
) void {
    if (strip.width <= 4 or strip.height <= 4 or grid.width <= 0 or grid.height <= 0) return;

    _ = ui.well(bridge.fromRl(strip), ui_style.well);
    const inner = pane.rect(strip.x + 2, strip.y + 2, strip.width - 4, strip.height - 4);

    // The strip represents the clip [0 .. length_beats] horizontally.
    // Pitch compresses into the strip's vertical span.
    // The strip spans what the editor shows (several clips: all of them).
    const clip_beats: f32 = @max(@as(f32, @floatCast(view_span[1] - view_span[0])), 1.0);
    const ov_lo: f32 = @floatCast(view_span[0]);
    const px_per_beat_ov = inner.width / clip_beats;
    const rows: f32 = @floatFromInt(rowCount() - 1);
    const px_per_row_ov = inner.height / (rows + 1);

    // Notes as short horizontal dashes.
    for (clip.notes()) |note| {
        const n_x = inner.x + (@as(f32, @floatCast(note.start_beat)) - ov_lo) * px_per_beat_ov;
        const n_w = @max(@as(f32, @floatCast(note.length_beats)) * px_per_beat_ov, 1.0);
        const pitch_idx: f32 = @floatFromInt(rowOf(note.pitch) orelse continue);
        const n_y = inner.y + pitch_idx * px_per_row_ov;
        ui.rect(frect(@max(n_x, inner.x), std.math.clamp(n_y, inner.y, inner.y + inner.height - 1), @min(n_w, inner.x + inner.width - n_x), 1), track_color);
    }

    const old_x = view.scroll_x;
    const old_zoom = view.px_per_beat;
    minimap.run(ui, inner, &view, view_span, grid.width, limits(grid, clip), play, m, OVERVIEW_KEY, c.rl.GetTime());
    if (play != null and follow_mode != .off and (old_x != view.scroll_x or old_zoom != view.px_per_beat)) follow_paused = true;
}


// ── Utilities ────────────────────────────────────────────────────────

// ── Note expression (docs/22 §Note expression) ──────────────────────

var expr_mode: bool = false;
const ExprDrag = enum { none, point, bend, converge };
var expr_drag: ExprDrag = .none;
var expr_note: usize = 0;
var expr_point: usize = 0;
var expr_start_x: f32 = 0;
var expr_start_y: f32 = 0;
var expr_orig: automation.Point = .{ .beat = 0, .value = 0 };
const EXPR_KEY: u64 = 0xE7A2_0001_0000_0001;
const EXPR_MENU_KEY: u64 = 0xE7A2_0001_0000_0002;
const EXPR_HIT: f32 = 4;
/// The converge gesture's default bend: slow start, then onto the target.
const CONVERGE_TENSION: f32 = -0.3;

/// E, or the EXPR latch: the piano roll edits pitch curves instead of notes.
pub fn toggleExpressionMode() void {
    overlay = false;
    human_panel = false;
    expr_mode = !expr_mode;
    cancelAllDrags();
}

/// Row centre of a (fractional) pitch; the roll must be chromatic.
fn pitchY(grid: c.rl.Rectangle, p: f32) f32 {
    return grid.y + (@as(f32, @floatFromInt(KEY_HI)) - p) * view.row_h - view.scroll_y + view.row_h * 0.5;
}

fn pitchAtYf(grid: c.rl.Rectangle, y: f32) f32 {
    return @as(f32, @floatFromInt(KEY_HI)) - (y - grid.y + view.scroll_y - view.row_h * 0.5) / view.row_h;
}

fn bendX(grid: c.rl.Rectangle, note: Note, beat: f64) f32 {
    return grid.x + @as(f32, @floatCast(note.start_beat + beat)) * view.px_per_beat - view.scroll_x;
}

/// A bend value from a pointer y: whole semitones, Alt free (cents).
fn bendValueAt(grid: c.rl.Rectangle, note: Note, y: f32) f32 {
    var v = pitchAtYf(grid, y) - @as(f32, @floatFromInt(note.pitch));
    if (!altBypassSnap()) v = @round(v);
    return std.math.clamp(v, -clip_mod.MAX_BEND_SEMIS, clip_mod.MAX_BEND_SEMIS);
}

/// Pitch curves: drawn from each note's own row across the pitch rows.
/// Faint outside expression mode; in it, selected notes get handles.
fn drawBends(ui: *Ui, grid: c.rl.Rectangle, clip: Clip, track_col: ui_style.Color, takes: bool, m: pane.Mouse) void {
    if (collapsed()) return;
    const in_expr = expr_mode;
    // A machine without a note-expr word plays bends flat: mute them.
    const col = if (takes) track_col else ui_style.text_mute;
    for (clip.notes()) |note| {
        if (note.bend_n == 0 and !(in_expr and note.selected)) continue;
        const x0 = bendX(grid, note, 0);
        const x1 = bendX(grid, note, note.length_beats);
        if (x1 < grid.x or x0 > grid.x + grid.width) continue;
        const base: f32 = @floatFromInt(note.pitch);
        const line_col = if (!in_expr) col.alpha(150) else if (note.selected) col.mix(ui_style.text, 0.55) else col;
        var px = @max(x0, grid.x);
        var py = pitchY(grid, base + note.bendAt(@as(f64, (px - x0) / view.px_per_beat)));
        const right = @min(x1, grid.x + grid.width);
        while (px < right) {
            const nx = @min(px + 2, right);
            const ny = pitchY(grid, base + note.bendAt(@as(f64, (nx - x0) / view.px_per_beat)));
            ui.line(px, py, nx, ny, line_col);
            px = nx;
            py = ny;
        }
        if (!takes and note.bend_n > 0) {
            const tr = frect(x0, pitchY(grid, base) - view.row_h, @max(x1 - x0, 4), view.row_h * 2);
            menu.tip(ui, tr, "This machine takes no pitch expression: it plays the note unbent");
        }
        if (!(in_expr and note.selected)) continue;
        for (note.bendPoints()) |pt| {
            const hx: i32 = @intFromFloat(@round(bendX(grid, note, pt.beat)));
            const hy: i32 = @intFromFloat(@round(pitchY(grid, base + pt.value)));
            if (pt.selected) {
                ui.rect(Rect.xywh(hx - 1, hy - 1, 3, 3), ui_style.accent);
            } else {
                ui.rect(Rect.xywh(hx - 1, hy - 1, 3, 3), ui_style.text);
                ui.px(hx, hy, ui_style.pane);
            }
        }
    }
    // Converge preview: each selected note's line to the target.
    if (in_expr and expr_drag == .converge and pane.isDraggingKey(EXPR_KEY)) {
        const target = pitchAtYf(grid, m.y);
        const t_pitch = if (altBypassSnap()) target else @round(target);
        for (clip.notes()) |note| {
            if (!note.selected) continue;
            const sx = @max(expr_start_x, bendX(grid, note, 0));
            ui.line(sx, pitchY(grid, @floatFromInt(note.pitch)), m.x, pitchY(grid, t_pitch), ui_style.accent);
        }
    }
    if (in_expr) {
        const gr = frectRl(grid);
        const hint = if (takes) "EXPRESSION: DRAG NOTES TO BEND, DOUBLE-CLICK A CURVE TO ADD A POINT" else "EXPRESSION: THIS MACHINE TAKES NO PITCH EXPRESSION (BENDS PLAY FLAT)";
        _ = ui.text(&ui.fonts.legend, gr.x + 4, gr.y + 2, hint, if (takes) ui_style.auto.mix(ui_style.pane, 0.3) else ui_style.text_mute);
    }
}

const BendHit = struct { note: usize, point: usize };

fn bendPointAt(grid: c.rl.Rectangle, clip: *const Clip, x: f32, y: f32) ?BendHit {
    for (clip.notes(), 0..) |note, ni| {
        if (!note.selected) continue;
        const base: f32 = @floatFromInt(note.pitch);
        for (note.bendPoints(), 0..) |pt, pi| {
            const dx = @abs(bendX(grid, note, pt.beat) - x);
            const dy = @abs(pitchY(grid, base + pt.value) - y);
            if (@max(dx, dy) <= EXPR_HIT) return .{ .note = ni, .point = pi };
        }
    }
    return null;
}

/// A note whose curve passes near (x, y), and the bend segment there (null
/// before its first point or past its last). Selected notes win; any
/// note's curve is clickable, so a click on it selects that note.
fn bendCurveAt(grid: c.rl.Rectangle, clip: *const Clip, x: f32, y: f32) ?struct { note: usize, seg: ?usize } {
    for ([_]bool{ true, false }) |want_sel| for (clip.notes(), 0..) |note, ni| {
        if (note.selected != want_sel) continue;
        if (note.bend_n == 0 and !note.selected) continue;
        const beat = @as(f64, (x - bendX(grid, note, 0)) / view.px_per_beat);
        if (beat < 0 or beat > note.length_beats) continue;
        const cy = pitchY(grid, @as(f32, @floatFromInt(note.pitch)) + note.bendAt(beat));
        if (@abs(cy - y) > @max(EXPR_HIT, view.row_h * 0.5)) continue;
        var seg: ?usize = null;
        if (automation.segmentIndex(note.bendPoints(), beat)) |i| {
            if (i + 1 < note.bend_n) seg = i;
        }
        return .{ .note = ni, .seg = seg };
    };
    return null;
}

fn handleExpression(ui: *Ui, grid: c.rl.Rectangle, clip: *Clip, edit_snap: snap_mod.Setting, m: pane.Mouse) void {
    _ = ui;
    // ── Continue ──
    if (expr_drag != .none and pane.isDraggingKey(EXPR_KEY)) {
        const dx = m.x - expr_start_x;
        switch (expr_drag) {
            .none => {},
            .point => if (expr_note < clip.notes().len and expr_point < clip.notes()[expr_note].bend_n) {
                pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_ALL, 3);
                const note = &clip.editNotes()[expr_note];
                const pts = note.bendSlice();
                const lo: f64 = if (expr_point > 0) pts[expr_point - 1].beat else 0;
                const hi: f64 = if (expr_point + 1 < pts.len) pts[expr_point + 1].beat else note.length_beats;
                const db = snap_mod.snapNearest(edit_snap, @as(f64, dx / view.px_per_beat), altBypassSnap());
                pts[expr_point].beat = std.math.clamp(expr_orig.beat + db, lo, @max(lo, hi));
                pts[expr_point].value = bendValueAt(grid, note.*, m.y);
            },
            .bend => if (expr_note < clip.notes().len) {
                pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 3);
                const src = clip.notes()[expr_note];
                if (expr_point + 1 < src.bend_n) {
                    const p0 = src.bend[expr_point];
                    const p1 = src.bend[expr_point + 1];
                    const span = p1.value - p0.value;
                    if (@abs(span) > 1e-4) {
                        const v = pitchAtYf(grid, m.y) - @as(f32, @floatFromInt(src.pitch));
                        const t = automation.tensionForMidpoint((v - p0.value) / span);
                        // The same segment bends on every selected note.
                        for (clip.editNotes()) |*n| {
                            if (!n.selected or expr_point + 1 >= n.bend_n) continue;
                            n.bend[expr_point].shape = .curve;
                            n.bend[expr_point].tension = t;
                        }
                    }
                }
            },
            .converge => pane.requestCursor(c.rl.MOUSE_CURSOR_CROSSHAIR, 3),
        }
        if (!m.left_down) {
            if (expr_drag == .converge and @abs(dx) >= 3) {
                const s = @max(0, snap_mod.snapNearest(edit_snap, beatAtX(grid, expr_start_x), altBypassSnap()));
                const e = snap_mod.snapNearest(edit_snap, beatAtX(grid, m.x), altBypassSnap());
                const target = pitchAtYf(grid, m.y);
                const t_pitch = if (altBypassSnap()) target else @round(target);
                if (e > s) for (clip.editNotes()) |*n| {
                    if (!n.selected) continue;
                    const e0 = e - n.start_beat;
                    if (e0 <= 0) continue;
                    const s0 = @max(s - n.start_beat, 0);
                    n.clearBend();
                    _ = n.addBend(.{ .beat = s0, .value = 0, .shape = .curve, .tension = CONVERGE_TENSION });
                    _ = n.addBend(.{ .beat = @max(e0, s0), .value = t_pitch - @as(f32, @floatFromInt(n.pitch)) });
                };
            }
            expr_drag = .none;
            pane.cancelDrag();
        }
        return;
    }

    if (!pane.contains(grid, m.x, m.y) or pane.hasActiveDrag()) return;
    const hot_point = bendPointAt(grid, clip, m.x, m.y);
    const hot_curve = if (hot_point == null) bendCurveAt(grid, clip, m.x, m.y) else null;
    if (hot_point != null) {
        pane.requestCursor(c.rl.MOUSE_CURSOR_POINTING_HAND, 2);
    } else if (hot_curve != null) {
        pane.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_NS, 2);
    }
    const shift = c.rl.IsKeyDown(c.rl.KEY_LEFT_SHIFT) or c.rl.IsKeyDown(c.rl.KEY_RIGHT_SHIFT);
    const alt = c.rl.IsKeyDown(c.rl.KEY_LEFT_ALT) or c.rl.IsKeyDown(c.rl.KEY_RIGHT_ALT);

    if (m.right_pressed) {
        if (hot_point) |h| {
            expr_note = h.note;
            expr_point = h.point;
            menu.openAt(EXPR_MENU_KEY, @intFromFloat(m.x), @intFromFloat(m.y));
        }
        return;
    }
    if (m.double_clicked) {
        if (hot_point) |h| {
            clip.editNotes()[h.note].removeBend(h.point);
        } else if (hot_curve) |h| {
            const note = &clip.editNotes()[h.note];
            if (!note.selected) {
                if (!shift) clip.deselectAll();
                note.selected = true;
            }
            // A note's first point pins its own pitch at its start.
            if (note.bend_n == 0) _ = note.addBend(.{ .beat = 0, .value = 0 });
            const b = std.math.clamp(snap_mod.snapNearest(edit_snap, beatAtX(grid, m.x) - note.start_beat, altBypassSnap()), 0, note.length_beats);
            _ = note.addBend(.{ .beat = b, .value = bendValueAt(grid, note.*, m.y) });
        }
        return;
    }
    if (!m.left_pressed) return;
    expr_start_x = m.x;
    expr_start_y = m.y;
    if (hot_point) |h| {
        if (!pane.tryStartDrag(EXPR_KEY)) return;
        const note = &clip.editNotes()[h.note];
        for (note.bendSlice()) |*pt| pt.selected = false;
        note.bend[h.point].selected = true;
        expr_note = h.note;
        expr_point = h.point;
        expr_orig = note.bend[h.point];
        expr_drag = .point;
        return;
    }
    if (hot_curve) |h| {
        const n = &clip.editNotes()[h.note];
        if (alt) if (h.seg) |sg| {
            if (!n.selected) {
                if (!shift) clip.deselectAll();
                n.selected = true;
            }
            if (!pane.tryStartDrag(EXPR_KEY)) return;
            expr_note = h.note;
            expr_point = sg;
            expr_drag = .bend;
            return;
        };
        // Off the note's own row (its bent part): a click selects it.
        if (findNoteAt(grid, clip.*, m.x, m.y) == null) {
            if (shift) {
                n.selected = !n.selected;
            } else if (!n.selected) {
                clip.deselectAll();
                n.selected = true;
            }
            return;
        }
    }
    if (findNoteAt(grid, clip.*, m.x, m.y)) |h| {
        const n = &clip.editNotes()[h.idx];
        if (shift) {
            n.selected = !n.selected;
            return;
        }
        if (!n.selected) {
            clip.deselectAll();
            n.selected = true;
        }
        // Drag from a selected note: the converge gesture.
        if (pane.tryStartDrag(EXPR_KEY)) expr_drag = .converge;
        return;
    }
    if (!shift) clip.deselectAll();
}

const E_HOLD: u32 = 1;
const E_LINEAR: u32 = 2;
const E_CURVE: u32 = 3;
const E_RESET: u32 = 4;
const E_DELETE: u32 = 5;
const E_CLEAR: u32 = 6;

/// The bend point menu (right-click a handle in expression mode).
fn exprMenuTick(clip: *Clip) void {
    if (!menu.isOpen(EXPR_MENU_KEY)) return;
    if (expr_note >= clip.notes().len or expr_point >= clip.notes()[expr_note].bend_n) {
        menu.close();
        return;
    }
    const note = &clip.editNotes()[expr_note];
    const items = [_]menu.Item{
        .{ .label = "Hold", .id = E_HOLD },
        .{ .label = "Linear", .id = E_LINEAR },
        .{ .label = "Curve", .id = E_CURVE },
        .{ .label = "Reset tension", .id = E_RESET, .enabled = note.bend[expr_point].tension != 0 },
        .{ .separator = true },
        .{ .label = "Delete point", .id = E_DELETE },
        .{ .label = "Clear bend", .id = E_CLEAR },
    };
    const picked = menu.pick(EXPR_MENU_KEY, &items) orelse return;
    switch (picked) {
        E_HOLD => note.bend[expr_point].shape = .hold,
        E_LINEAR => note.bend[expr_point].shape = .linear,
        E_CURVE => note.bend[expr_point].shape = .curve,
        E_RESET => note.bend[expr_point].tension = 0,
        E_DELETE => note.removeBend(expr_point),
        E_CLEAR => note.clearBend(),
        else => {},
    }
}

fn beatAtX(grid: c.rl.Rectangle, x: f32) f64 {
    return @as(f64, (x - grid.x + view.scroll_x) / view.px_per_beat);
}

fn pitchAtY(grid: c.rl.Rectangle, y: f32) ?u8 {
    if (y < grid.y or y >= grid.y + grid.height) return null;
    const row = @as(i32, @intFromFloat((y - grid.y + view.scroll_y) / view.row_h));
    return pitchOfRow(row);
}

fn altBypassSnap() bool {
    return c.rl.IsKeyDown(c.rl.KEY_LEFT_ALT) or c.rl.IsKeyDown(c.rl.KEY_RIGHT_ALT);
}

fn minNoteBeats(edit_snap: snap_mod.Setting) f64 {
    return @min(edit_snap.beats() orelse MIN_NOTE_BEATS, MIN_NOTE_BEATS);
}

fn resizeMinNoteBeats(edit_snap: snap_mod.Setting, snap_bypassed: bool) f64 {
    if (snap_bypassed) return @min(minNoteBeats(edit_snap), MIN_FINE_NOTE_BEATS);
    return minNoteBeats(edit_snap);
}

fn defaultNoteBeats(edit_snap: snap_mod.Setting) f64 {
    return @max(edit_snap.beats() orelse DEFAULT_NOTE_BEATS, MIN_NOTE_BEATS);
}

pub fn keyName(buf: []u8, pitch: u8) []const u8 {
    const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    const octave = @as(i32, @intCast(pitch / 12)) - 1;
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[pitch % 12], octave }) catch "";
}

pub fn isBlackKey(pitch: u8) bool {
    return switch (pitch % 12) {
        1, 3, 6, 8, 10 => true,
        else => false,
    };
}




test "scale membership, root, and snap" {
    note_map = &.{};
    // C Major.
    key_root = 0;
    scale_idx = 1;
    try std.testing.expect(inScale(60)); // C
    try std.testing.expect(!inScale(61)); // C#
    try std.testing.expect(inScale(62)); // D
    try std.testing.expect(inScale(64)); // E
    try std.testing.expect(!inScale(66)); // F#
    try std.testing.expect(inScale(67)); // G
    try std.testing.expect(isRootPitch(72)); // C
    try std.testing.expect(!isRootPitch(74)); // D
    try std.testing.expect(inScale(snapPitchToScale(61))); // off-key snaps in-key
    // A natural minor (same notes as C major).
    key_root = 9;
    scale_idx = 2;
    try std.testing.expect(inScale(69)); // A
    try std.testing.expect(inScale(60)); // C
    try std.testing.expect(!inScale(61)); // C#
    // Off = chromatic, everything passes.
    scale_idx = 0;
    try std.testing.expect(inScale(61));
    // reset module state
    key_root = 0;
    scale_idx = 0;
}


test "option resize can go below sixteenth" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), resizeMinNoteBeats(.note_16, false), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0625), resizeMinNoteBeats(.note_16, true), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0625), resizeMinNoteBeats(.note_64, true), 1e-9);
}

test "several selected note clips show together, the span covering them all" {
    const alloc = std.testing.allocator;
    const col = c.rl.Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "a", col, track_mod.testMachine()),
        try track_mod.Track.init(alloc, "b", col, track_mod.testMachine()),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    var a = Clip.init("a", 8, 4);
    a.selected = true;
    try tracks[0].addClip(alloc, a);
    var b = Clip.init("b", 4, 12);
    b.selected = true;
    try tracks[1].addClip(alloc, b);
    try tracks[1].addClip(alloc, Clip.init("c", 0, 4)); // not selected
    cur_rate = 1;
    defer shown_n = 0;
    gatherShown(&tracks, .{ .track = 0, .clip = 0 }, &tracks[0].clips.items[0]);
    try std.testing.expectEqual(@as(usize, 2), shown_n);
    // By start: b (4) then a (8); the span from b's start to b's end, in a's beats.
    try std.testing.expectEqual(@as(u32, 1), shown[0].track);
    try std.testing.expectEqual(@as(f64, -4), view_span[0]);
    try std.testing.expectEqual(@as(f64, 8), view_span[1]);
    // B's note at song beat 9 is a guide at local beat 1 in A.
    const active = &tracks[0].clips.items[0];
    const other = &tracks[1].clips.items[0];
    try other.addNote(alloc, .{ .pitch = 60, .start_beat = 5, .length_beats = 1 });
    const saved = .{ view, mode, cursor, just_drawn, note_map, scale_idx };
    defer {
        cancelAllDrags();
        pane.cancelDrag();
        view, mode, cursor, just_drawn, note_map, scale_idx = saved;
    }
    note_map = &.{};
    scale_idx = 0;
    view = .{ .px_per_beat = 64, .row_h = 12, .scroll_y = (KEY_HI - 60) * @as(f32, 12) };
    const grid = pane.rect(0, 0, 256, 96);
    var ui: Ui = undefined; // Only the context menu uses UI on this path.
    var press = std.mem.zeroes(pane.Mouse);
    press.x = 68;
    press.y = 6;
    press.left_pressed = true;
    press.left_down = true;
    mode = .select;
    handleInput(&ui, grid, active, alloc, .note_16, press, .{});
    try std.testing.expect(box.active);
    box.cancel();
    pane.cancelDrag();
    mode = .draw;
    handleInput(&ui, grid, active, alloc, .note_16, press, .{});
    try std.testing.expect(draw_active);
    handleInput(&ui, grid, active, alloc, .note_16, std.mem.zeroes(pane.Mouse), .{});
    try std.testing.expectEqual(@as(usize, 1), active.notes().len);
    try std.testing.expect(active.notes()[0].pitch == 60 and active.notes()[0].start_beat == 1);
    try std.testing.expect(other.notes().len == 1 and other.notes()[0].start_beat == 5);
    // COMP sees only B, in song time, with half-open note bounds.
    try other.addNote(alloc, .{ .pitch = 76, .start_beat = 5, .length_beats = 2 });
    try std.testing.expectEqual(@as(u12, 0), guideAt(&tracks, active, 0.99).classes);
    try std.testing.expectEqual(comp.bit(60) | comp.bit(76), guideAt(&tracks, active, 1).classes);
    try std.testing.expectEqual(comp.bit(76), guideAt(&tracks, active, 2).classes);
    toggleGuide(other.uid);
    try std.testing.expectEqual(@as(u12, 0), guideAt(&tracks, active, 1).classes);
    toggleGuide(other.uid);
    const guides = guideAt(&tracks, active, 1.5);
    try std.testing.expectEqual(@as(u128, 1) << 60, guides.previous);
    const suggestion = comp.suggest(guides, 0).voice(guides, 60);
    try insertVoicing(active, alloc, suggestion, 1.5, 1);
    for (active.notes()[1..], suggestion.pitches[0..suggestion.count]) |note, p| {
        try std.testing.expect(note.pitch == p and note.selected and note.length_beats == 1);
    }

    // Alone when the other isn't selected.
    tracks[1].clips.items[0].selected = false;
    gatherShown(&tracks, .{ .track = 0, .clip = 0 }, &tracks[0].clips.items[0]);
    try std.testing.expectEqual(@as(usize, 1), shown_n);
    try std.testing.expectEqual(@as(f64, 0), view_span[0]);
}

test "a chord's velocity stems fan out and the pointer picks the nearest cap" {
    const alloc = std.testing.allocator;
    var clip = Clip.init("chord", 0, 4);
    defer clip.deinit(alloc);
    try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 1, .length_beats = 1, .velocity = 120 });
    try clip.addNote(alloc, .{ .pitch = 64, .start_beat = 1, .length_beats = 1, .velocity = 80 });
    try clip.addNote(alloc, .{ .pitch = 67, .start_beat = 1, .length_beats = 1, .velocity = 40 });
    try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 3, .length_beats = 1, .velocity = 100 });

    const saved = view;
    defer view = saved;
    view = .{ .px_per_beat = 48, .row_h = 10 };
    const grid = pane.rect(0, 0, 400, 300);
    const lane = pane.rect(0, 300, 400, 64);

    const n = layoutStems(lane, grid, clip);
    try std.testing.expectEqual(@as(usize, 4), n);
    // The chord's three stems stand apart; none sits on the next chord.
    try std.testing.expect(stems[1].x - stems[0].x >= 2);
    try std.testing.expect(stems[2].x - stems[1].x >= 2);
    try std.testing.expect(stems[2].x < stems[3].x);

    // Each is reachable: the pointer at its own cap picks it.
    const base_y = lane.y + lane.height - velBottomPad();
    const max_h = base_y - (lane.y + velTopPad());
    for (stems[0..3]) |st| {
        const cap = base_y - stemHeight(clip.notes()[st.idx], max_h);
        const hit = findVelocityBarAt(lane, grid, clip, st.x + 1, cap).?;
        try std.testing.expectEqual(@as(usize, st.idx), hit);
    }
    // And with no room to fan out they stack, the nearest cap still wins.
    view.px_per_beat = 4;
    clip.editNotes()[3].start_beat = 1.1;
    _ = layoutStems(lane, grid, clip);
    const cap = base_y - stemHeight(clip.notes()[1], max_h);
    const x = noteRect(grid, clip.notes()[1]).x + 1;
    try std.testing.expectEqual(@as(usize, 1), findVelocityBarAt(lane, grid, clip, x, cap).?);
}

test "CLIP lanes are the keys with notes; the kit's when there are none" {
    var map: [3]machine_mod.NoteLabel = undefined;
    for (&map, [_]u8{ 36, 38, 42 }) |*nl, p| nl.* = .{ .pitch = p };
    var out: [128]u8 = undefined;
    const notes = [_]Note{
        .{ .pitch = 42, .start_beat = 0, .length_beats = 1 },
        .{ .pitch = 42, .start_beat = 1, .length_beats = 1 },
        .{ .pitch = 36, .start_beat = 0, .length_beats = 1 },
        .{ .pitch = 50, .start_beat = 2, .length_beats = 1 },
    };
    // Only what has notes, highest first, an unmapped key included.
    try std.testing.expectEqual(@as(usize, 3), lanesFor(.clip, &map, &notes, &out));
    try std.testing.expectEqualSlices(u8, &.{ 50, 42, 36 }, out[0..3]);
    // KIT: the mapped keys and the unmapped one with a note.
    try std.testing.expectEqual(@as(usize, 4), lanesFor(.kit, &map, &notes, &out));
    // An empty clip falls back to the kit.
    try std.testing.expectEqual(@as(usize, 3), lanesFor(.clip, &map, &.{}, &out));
}

test "sampler gutter change refits lanes without losing horizontal zoom or scroll" {
    const saved = view;
    const span = view_span;
    const was_initialized = initialized_scroll;
    const was_refit = refit_rows;
    const labels = note_map;
    const old_fold = fold;
    const old_count = collapsed_count;
    const old_rows = collapsed_pitches;
    defer {
        view = saved;
        view_span = span;
        initialized_scroll = was_initialized;
        refit_rows = was_refit;
        note_map = labels;
        fold = old_fold;
        collapsed_count = old_count;
        collapsed_pitches = old_rows;
    }
    const grid = pane.rect(0, 0, 400, 300);
    var clip = Clip.init("sax", 0, 32);
    defer clip.deinit(std.testing.allocator);
    view_span = .{ 0, 32 };
    view = .{ .px_per_beat = 72, .scroll_x = 240, .row_h = 14 };
    initialized_scroll = true;
    fold = .kit;
    note_map = &.{};
    setNoteMap(&.{.{ .pitch = 60 }}, &clip);
    initScrollIfNeeded(grid, clip);
    try std.testing.expect(collapsed());
    setNoteMap(&.{}, &clip);
    initScrollIfNeeded(grid, clip);
    try std.testing.expect(!collapsed());
    try std.testing.expectEqual(@as(f32, 72), view.px_per_beat);
    try std.testing.expectEqual(@as(f32, 240), view.scroll_x);
    try std.testing.expect(view.scroll_y > 0);
}

test "roll tools mirror note ends and pitches reversibly" {
    var notes = [_]Note{
        .{ .pitch = 60, .start_beat = 1, .length_beats = 0.5, .selected = true },
        .{ .pitch = 67, .start_beat = 3, .length_beats = 2, .selected = true },
        .{ .pitch = 90, .start_beat = 9, .length_beats = 1 },
    };
    const original = notes;
    try std.testing.expect(mirror(&notes, true));
    try std.testing.expect(notes[0].start_beat == 4.5 and notes[1].start_beat == 1);
    try std.testing.expect(mirror(&notes, false));
    try std.testing.expect(notes[0].pitch == 67 and notes[1].pitch == 60 and notes[2].pitch == 90);
    try std.testing.expect(mirror(&notes, false) and mirror(&notes, true));
    try std.testing.expectEqualDeep(original, notes);
}

test "roll tools auto chord previews match insertion and scale" {
    const saved = .{ mode, shape, scale_idx, key_root, note_map, just_drawn };
    defer {
        mode, shape, scale_idx, key_root, note_map, just_drawn = saved;
    }
    mode = .chord;
    note_map = &.{};
    shape = 0;
    key_root = 0;
    scale_idx = 1;
    const v = voicing(62);
    try std.testing.expectEqualSlices(u8, &.{ 62, 65, 69 }, v.pitches[0..v.count]);
    var clip = Clip.init("chord", 0, 4);
    defer clip.deinit(std.testing.allocator);
    try insertVoicing(&clip, std.testing.allocator, voicing(62), 1, 0.5);
    try std.testing.expectEqual(@as(usize, 3), clip.selectedCount());
    for (clip.notes(), 0..) |note, i| try std.testing.expect(note.pitch == v.pitches[i] and note.start_beat == 1 and note.length_beats == 0.5);
    shape = 8;
    try std.testing.expectEqual([4]u8{ 60, 63, 67, 70 }, voicing(60).pitches);
    try std.testing.expectEqual(@as(usize, 1), voicing(KEY_HI).count);
}

test "roll tools page follow holds, advances, clamps and wraps" {
    try std.testing.expect(pageScroll(0, 399, 400, 650) == 0);
    try std.testing.expect(pageScroll(0, 400, 400, 650) == 400);
    try std.testing.expect(pageScroll(400, 800, 400, 650) == 650);
    try std.testing.expect(pageScroll(650, 5, 400, 650) == 0);
}

test "roll tools velocity-only humanization keeps timing and unselected notes" {
    const alloc = std.testing.allocator;
    var tracks = [_]track_mod.Track{try track_mod.Track.init(alloc, "a", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, track_mod.testMachine())};
    defer tracks[0].deinit(alloc);
    try tracks[0].addClip(alloc, Clip.init("a", 0, 4));
    const clip = &tracks[0].clips.items[0];
    for (0..8) |i| try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 0.125, .length_beats = 0.5, .selected = i != 0 });
    try std.testing.expect(humanizeSelectedNotes(&tracks, .{ .track = 0, .clip = 0 }, .note_16, true));
    try std.testing.expectEqual(@as(u8, 100), clip.notes()[0].velocity);
    for (clip.notes()) |n| try std.testing.expect(n.start_beat == 0.125 and n.length_beats == 0.5 and n.velocity >= 86 and n.velocity <= 114);
}

test "roll humanize preview is stable and simultaneous starts can stay together" {
    const n = Note{ .pitch = 60, .start_beat = 2, .length_beats = 0.5 };
    var opts = Humanize{ .together = true, .velocity = 0, .timing = 40 };
    const first = opts.change(&n, 0, 0.25, false);
    try std.testing.expectEqual(first, opts.change(&n, 0, 0.25, false));
    try std.testing.expectEqual(first.start, opts.change(&n, 1, 0.25, false).start);
    try std.testing.expect(first.velocity == n.velocity and @abs(first.start - n.start_beat) <= 0.1);
    opts.reseed();
    try std.testing.expect(first.start != opts.change(&n, 0, 0.25, false).start);
    try std.testing.expectEqual(n.start_beat, opts.change(&n, 0, 0.25, true).start);
}

test "roll chance stems change selected probabilities independently of velocity" {
    const saved = .{ chance_lane, velocity_drag_mode, fine_stem };
    defer {
        chance_lane, velocity_drag_mode, fine_stem = saved;
    }
    const alloc = std.testing.allocator;
    var clip = Clip.init("chance", 0, 4);
    defer clip.deinit(alloc);
    for (0..3) |i| try clip.addNote(alloc, .{ .pitch = 60, .start_beat = @floatFromInt(i), .length_beats = 0.5, .selected = i < 2 });
    chance_lane = true;
    velocity_drag_mode = .selected;
    const lane = pane.rect(0, 0, 200, 48);
    fine_stem = null;
    applyVelocityAt(lane, &clip, 48);
    try std.testing.expect(clip.notes()[0].chance == 0 and clip.notes()[1].chance == 0);
    fine_stem = .{ .start = 50, .y = 24 };
    applyVelocityAt(lane, &clip, 22);
    try std.testing.expect(clip.notes()[0].chance == 51 and clip.notes()[1].velocity == 100);
    try std.testing.expectEqual(@as(u8, 100), clip.notes()[2].chance);
}
