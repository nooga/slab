//! Meter (time signature) as a view over the beat axis. See
//! docs/07-transport.md (Meter map). Meter is NOT a clock: the atomic
//! musical unit stays the quarter-note beat (the transport maps
//! beats<->samples). Meter only groups quarter-beats into bars — it
//! answers "where is the downbeat", never "how fast". Nothing here runs
//! on the audio thread and nothing allocates: a `MeterMap` is a borrowed
//! slice of points plus pure functions over it.
//!
//! A bar of N/D spans `N * (4/D)` quarter-beats: 4/4 = 4, 7/8 = 3.5,
//! 13/16 = 3.25. Meter changes happen at bar boundaries, so the map is
//! keyed by bar index, not by sample or beat.

const std = @import("std");
const handoff = @import("handoff.zig");

/// Ticks per quarter note for the sub-beat field of `BarPos` (standard
/// MIDI PPQN). A meter-beat of length `4/D` quarter-notes therefore holds
/// `(4/D) * PPQN` ticks.
pub const PPQN: u32 = 960;

/// Accent strength of a meter-beat: the bar downbeat, a secondary
/// (group-start) accent, or a weak beat.
pub const Accent = enum(u8) { weak = 0, group = 1, downbeat = 2 };

/// Max additive groups per bar (numerator ≤ 32, min group 2 → ≤ 16).
pub const MAX_GROUPS: usize = 16;

/// Default musical grouping for a meter with no explicit `groups`. Simple
/// meters (denominator ≤ 4) get one group — only the downbeat is accented.
/// Compound-feel meters (eighths/finer) split into 3s when divisible by 3,
/// else 2s with the leftover folded into a trailing 3 (5→2+3, 7→2+2+3).
fn defaultGroups(num: u8, den: u8, out: *[MAX_GROUPS]u8) []const u8 {
    if (num <= 1 or den < 8) {
        out[0] = num;
        return out[0..1];
    }
    var n: usize = 0;
    if (num % 3 == 0) {
        // All 3s: 6→3+3, 9→3+3+3, 12→3+3+3+3.
        while (n < num / 3) : (n += 1) out[n] = 3;
    } else if (num % 2 == 0) {
        // All 2s: 4→2+2, 8→2+2+2+2.
        while (n < num / 2) : (n += 1) out[n] = 2;
    } else {
        // Odd, not divisible by 3: 2s then a trailing 3. 5→2+3, 7→2+2+3.
        var rem: u8 = num;
        while (rem > 3) : (rem -= 2) {
            out[n] = 2;
            n += 1;
        }
        out[n] = 3;
        n += 1;
    }
    return out[0..n];
}

/// An explicit additive grouping stored inline, so a `MeterPoint` stays
/// plain data: it copies into the audio thread's map and serializes with
/// no storage behind it. `len` 0 means "use the default".
pub const Groups = struct {
    len: u8 = 0,
    v: [MAX_GROUPS]u8 = @splat(0),

    /// Groups from a slice; longer than MAX_GROUPS is truncated (and so
    /// won't sum to the numerator, falling back to the default).
    pub fn of(s: []const u8) Groups {
        var g: Groups = .{};
        const n = @min(s.len, MAX_GROUPS);
        for (s[0..n], 0..) |x, i| g.v[i] = x;
        g.len = @intCast(n);
        return g;
    }

    pub fn slice(self: *const Groups) []const u8 {
        return self.v[0..self.len];
    }

    pub fn eql(a: Groups, b: Groups) bool {
        return a.len == b.len and std.mem.eql(u8, a.v[0..a.len], b.v[0..b.len]);
    }
};

/// Most groupings `groupingChoices` offers for one numerator.
pub const MAX_CHOICES: usize = 12;

/// The additive groupings worth offering for a numerator: every way to
/// split it into 2s and 3s [7 -> 2+2+3, 2+3+2, 3+2+2], all-3s first,
/// then fewer groups before more, up to MAX_CHOICES. Numerators under 4
/// have none [a bar of 2 or 3 is one group].
pub fn groupingChoices(num: u8, out: *[MAX_CHOICES]Groups) usize {
    if (num < 4 or num > 32) return 0;
    var n: usize = 0;
    // Fewest groups first: k threes and j twos with 3k + 2j = num,
    // k from most to least.
    var k: i32 = @divFloor(@as(i32, num), 3);
    while (k >= 0 and n < MAX_CHOICES) : (k -= 1) {
        const rest = @as(i32, num) - 3 * k;
        if (@mod(rest, 2) != 0) continue;
        const j = @divExact(rest, 2);
        const total: usize = @intCast(k + j);
        if (total > MAX_GROUPS or total < 2) continue;
        // every placement of the k threes among `total` slots, 3s first
        var mask: u32 = 0;
        const limit: u32 = @as(u32, 1) << @intCast(total);
        var bits: u32 = limit;
        while (bits > 0 and n < MAX_CHOICES) {
            bits -= 1;
            mask = bits;
            if (@popCount(mask) != k) continue;
            var g: Groups = .{ .len = @intCast(total) };
            var i: usize = 0;
            while (i < total) : (i += 1) {
                const three = (mask >> @intCast(total - 1 - i)) & 1 == 1;
                g.v[i] = if (three) 3 else 2;
            }
            out[n] = g;
            n += 1;
        }
    }
    return n;
}

/// One entry in a meter map. Applies from `start_bar` until the next
/// point's `start_bar` (or forever, if it is the last point).
pub const MeterPoint = struct {
    start_bar: u32,
    numerator: u8,
    denominator: u8, // power of two: 2, 4, 8, 16
    /// Additive grouping (7/8 as {2,2,3}); empty means the musical
    /// default [defaultGroups]. Drives accents and in-bar grid emphasis
    /// only - it has no effect on bar length or any function in this
    /// module. Ignored unless it sums to the numerator.
    groups: Groups = .{},
    /// In a repeating /8 segment the numerator also selects the starting
    /// phase. This lets a cut or paste resume midway through the cycle.
    fibonacci: bool = false,
    const cycle = [_]u8{ 2, 3, 5, 8, 13 };
    const cycle_beats = 15.5;

    fn phase(self: MeterPoint) usize {
        return std.mem.indexOfScalar(u8, &cycle, self.numerator) orelse 0;
    }

    fn span(self: MeterPoint, bars: u32) f64 {
        if (!self.fibonacci) return @as(f64, @floatFromInt(bars)) * self.barLenBeats();
        var beats = @as(f64, @floatFromInt(bars / cycle.len)) * cycle_beats;
        const start = self.phase();
        for (0..bars % cycle.len) |i| beats += @as(f64, @floatFromInt(cycle[(start + i) % cycle.len])) * 0.5;
        return beats;
    }

    /// Quarter-beats spanned by one bar of this meter.
    pub fn barLenBeats(self: MeterPoint) f64 {
        const n: f64 = @floatFromInt(self.numerator);
        const d: f64 = @floatFromInt(self.denominator);
        return n * 4.0 / d;
    }

    /// Quarter-beats per meter-beat (one unit of the denominator).
    pub fn unitBeats(self: MeterPoint) f64 {
        const d: f64 = @floatFromInt(self.denominator);
        return 4.0 / d;
    }

    /// This meter's additive grouping — the explicit `groups` if set and
    /// summing to the numerator, otherwise a musical default (see
    /// `defaultGroups`). Written into `out`; the returned slice sums to
    /// the numerator.
    pub fn groupsInto(self: MeterPoint, out: *[MAX_GROUPS]u8) []const u8 {
        if (self.hasGroups()) {
            const gs = self.groups.slice();
            for (gs, 0..) |g, i| out[i] = g;
            return out[0..gs.len];
        }
        return defaultGroups(self.numerator, self.denominator, out);
    }

    /// True when explicit groups are set and valid (each >= 1, summing to
    /// the numerator).
    pub fn hasGroups(self: MeterPoint) bool {
        if (self.groups.len == 0) return false;
        var sum: u32 = 0;
        for (self.groups.slice()) |g| {
            if (g == 0) return false;
            sum += g;
        }
        return sum == self.numerator;
    }

    /// Accent strength of meter-beat `beat_index` (0-based) within a bar:
    /// downbeat at 0, secondary at each group start, weak otherwise.
    pub fn accentAt(self: MeterPoint, beat_index: u32) Accent {
        if (beat_index == 0) return .downbeat;
        var buf: [MAX_GROUPS]u8 = undefined;
        const g = self.groupsInto(&buf);
        var acc: u32 = 0;
        for (g) |x| {
            acc += x; // boundary after this group = start of the next
            if (acc == beat_index) return .group;
            if (acc > beat_index) break;
        }
        return .weak;
    }
};

/// Musical position derived from a quarter-beat. `beat` and `tick` are in
/// the meter's own units: `beat` counts denominator units within the bar
/// (0-based), `tick` is the PPQN-scaled offset into that meter-beat.
pub const BarPos = struct {
    bar: u32, // 0-based bar index
    beat: u32, // 0-based meter-beat within the bar (denominator units)
    tick: u32, // 0..(unitBeats * PPQN); sub-beat offset
};

/// A borrowed, sorted list of meter points. `points[0].start_bar` must be
/// 0 and the list must be strictly increasing in `start_bar`. The map
/// owns no memory; the caller keeps `points` alive.
pub const MeterMap = struct {
    points: []const MeterPoint,

    /// A constant meter over the whole timeline, backed by a one-element
    /// array the caller stores. Usage: `var p = MeterMap.singlePoint(4,4);
    /// const m = MeterMap{ .points = &p };`
    pub fn singlePoint(numerator: u8, denominator: u8) [1]MeterPoint {
        return .{.{ .start_bar = 0, .numerator = numerator, .denominator = denominator }};
    }

    /// The point governing `bar`: the last point with `start_bar <= bar`.
    pub fn segmentForBar(self: MeterMap, bar: u32) MeterPoint {
        std.debug.assert(self.points.len > 0);
        var seg = self.points[0];
        for (self.points) |p| {
            if (p.start_bar <= bar) seg = p else break;
        }
        if (seg.fibonacci) {
            const c = MeterPoint.cycle;
            seg.numerator = c[(seg.phase() + (bar - seg.start_bar) % c.len) % c.len];
        }
        return seg;
    }

    /// Metronome state at a quarter-beat: the current meter-beat's accent
    /// and the phase (0..1) into it. The UI pulses when phase is near 0.
    pub const MeterBeat = struct { accent: Accent, phase: f64 };
    pub fn meterBeat(self: MeterMap, beat_q: f64) MeterBeat {
        const info = self.barInfoAtBeat(beat_q);
        const seg = self.segmentForBar(info.bar);
        const unit = seg.unitBeats();
        const into = @max(0.0, beat_q - info.bar_start_beat);
        const bi = std.math.floor(into / unit);
        return .{
            .accent = seg.accentAt(@intFromFloat(bi)),
            .phase = (into - bi * unit) / unit,
        };
    }

    /// A meter-beat boundary: where it falls and how strong it is.
    pub const Tick = struct { beat: f64, accent: Accent };

    /// The first meter-beat boundary at or after `beat_q` (a metronome's
    /// next click): the bar's beats follow its meter, the bar after the
    /// last one is a downbeat of whatever meter governs it.
    pub fn tickAtOrAfter(self: MeterMap, beat_q: f64) Tick {
        const q = @max(beat_q, 0.0);
        const info = self.barInfoAtBeat(q);
        const seg = self.segmentForBar(info.bar);
        const unit = seg.unitBeats();
        const k = @ceil((q - info.bar_start_beat) / unit - 1e-9);
        if (k * unit < info.bar_len_beats - 1e-9)
            return .{ .beat = info.bar_start_beat + k * unit, .accent = seg.accentAt(@intFromFloat(k)) };
        return .{ .beat = info.bar_start_beat + info.bar_len_beats, .accent = .downbeat };
    }

    /// Quarter-beats in the given bar.
    pub fn barLenBeats(self: MeterMap, bar: u32) f64 {
        return self.segmentForBar(bar).barLenBeats();
    }

    /// Quarter-beat at which `bar` begins. O(points): accumulates the
    /// length of each segment that ends at or before `bar`.
    pub fn barStartBeat(self: MeterMap, bar: u32) f64 {
        std.debug.assert(self.points.len > 0);
        var acc: f64 = 0;
        var i: usize = 0;
        while (i < self.points.len) : (i += 1) {
            const p = self.points[i];
            const next_start: u32 = if (i + 1 < self.points.len)
                self.points[i + 1].start_bar
            else
                bar; // last segment is open-ended; clamp to target
            const hi = @min(next_start, bar);
            if (hi > p.start_bar) {
                acc += p.span(hi - p.start_bar);
            }
            if (next_start >= bar) break;
        }
        return acc;
    }

    /// Bar context for a quarter-beat, in one walk. This is what the
    /// engine fills into `MachineCtx` per block: the bar index, the
    /// quarter-beat where that bar starts, and the bar's length. A
    /// machine derives normalized bar phase as
    /// `(ppq_position - bar_start_beat) / bar_len_beats`.
    pub const BarInfo = struct {
        bar: u32,
        bar_start_beat: f64,
        bar_len_beats: f64,
    };

    pub fn barInfoAtBeat(self: MeterMap, beat_q_in: f64) BarInfo {
        std.debug.assert(self.points.len > 0);
        const beat_q = if (beat_q_in < 0) 0 else beat_q_in;

        var acc_beat: f64 = 0;
        var i: usize = 0;
        while (i < self.points.len) : (i += 1) {
            const p = self.points[i];
            const seg_len = p.barLenBeats();
            const is_last = i + 1 >= self.points.len;

            if (!is_last) {
                const seg_bars = self.points[i + 1].start_bar - p.start_bar;
                const seg_total = p.span(seg_bars);
                if (beat_q >= acc_beat + seg_total) {
                    acc_beat += seg_total;
                    continue;
                }
            }

            const into = beat_q - acc_beat;
            if (p.fibonacci) {
                const c = MeterPoint.cycle;
                const loops = @floor(into / MeterPoint.cycle_beats);
                var start = acc_beat + loops * MeterPoint.cycle_beats;
                const phase = p.phase();
                for (0..c.len) |j| {
                    const len = @as(f64, @floatFromInt(c[(phase + j) % c.len])) * 0.5;
                    if (beat_q < start + len) return .{
                        .bar = p.start_bar + @as(u32, @intFromFloat(loops)) * @as(u32, c.len) + @as(u32, @intCast(j)),
                        .bar_start_beat = start,
                        .bar_len_beats = len,
                    };
                    start += len;
                }
                unreachable;
            }
            const bars_into = std.math.floor(into / seg_len);
            return .{
                .bar = p.start_bar + @as(u32, @intFromFloat(bars_into)),
                .bar_start_beat = acc_beat + bars_into * seg_len,
                .bar_len_beats = seg_len,
            };
        }
        unreachable;
    }

    /// Map a quarter-beat (from project start) to a musical position.
    /// Negative input clamps to 0.
    pub fn beatToBarPos(self: MeterMap, beat_q_in: f64) BarPos {
        const q = @max(0, beat_q_in);
        const info = self.barInfoAtBeat(q);
        const unit = self.segmentForBar(info.bar).unitBeats();
        const into = q - info.bar_start_beat;
        const beat = @floor(into / unit);
        return .{ .bar = info.bar, .beat = @intFromFloat(beat), .tick = @intFromFloat(@round((into - beat * unit) * PPQN)) };
    }
};

/// Max meter-change points a document can hold. Hand-authored maps need
/// a handful; per-bar generators (a later slice) are the reason for the
/// headroom.
pub const MAX_POINTS: usize = 256;

/// Document-owned, bounded backing store for a meter map. Defaults to a
/// constant 4/4. The runtime owns one of these (serialized via
/// document.zig); the engine reads `map()` on the audio thread. Mutating
/// it while audio plays is not yet guarded — the next-bar-boundary swap
/// (docs/07 §runtime-change) is a separate slice.
pub const MeterStore = struct {
    buf: [MAX_POINTS]MeterPoint =
        @splat(.{ .start_bar = 0, .numerator = 4, .denominator = 4 }),
    len: usize = 1,

    pub fn map(self: *const MeterStore) MeterMap {
        return .{ .points = self.buf[0..self.len] };
    }

    /// Reset to a constant 4/4.
    pub fn reset(self: *MeterStore) void {
        self.buf[0] = .{ .start_bar = 0, .numerator = 4, .denominator = 4 };
        self.len = 1;
    }

    pub fn clear(self: *MeterStore) void {
        self.len = 0;
    }

    /// Append a point; ignored past capacity. Caller keeps points sorted
    /// and strictly increasing in start_bar.
    pub fn append(self: *MeterStore, p: MeterPoint) void {
        if (self.len >= MAX_POINTS) return;
        self.buf[self.len] = p;
        self.len += 1;
    }

    /// Insert (or, if a point already starts at `p.start_bar`, replace)
    /// keeping the list sorted by start_bar. Ignored past capacity.
    pub fn insertSorted(self: *MeterStore, p: MeterPoint) void {
        var i: usize = 0;
        while (i < self.len and self.buf[i].start_bar < p.start_bar) : (i += 1) {}
        if (i < self.len and self.buf[i].start_bar == p.start_bar) {
            self.buf[i] = p;
            return;
        }
        if (self.len >= MAX_POINTS) return;
        var j = self.len;
        while (j > i) : (j -= 1) self.buf[j] = self.buf[j - 1];
        self.buf[i] = p;
        self.len += 1;
    }

    /// Remove the point starting at `start_bar`. Bar 0 (the base meter) is
    /// never removed. No-op if no point starts exactly there.
    pub fn removeAt(self: *MeterStore, start_bar: u32) void {
        if (start_bar == 0) return;
        var i: usize = 0;
        while (i < self.len and self.buf[i].start_bar != start_bar) : (i += 1) {}
        if (i >= self.len) return;
        while (i + 1 < self.len) : (i += 1) self.buf[i] = self.buf[i + 1];
        self.len -= 1;
    }
};

/// Runtime meter state with a safe edit→play handoff. The UI/generator
/// thread edits `live`; the audio thread reads a private `audio_copy` and
/// only refreshes it at a bar boundary (docs/07 §runtime-change), so a
/// meter change never re-lays bars under a moving playhead mid-bar.
///
/// Concurrency: explicit slot ownership, no reads from the UI's live store.
/// `commitImmediate` requires no concurrent render.
pub const MeterState = struct {
    live: MeterStore = .{},
    audio_copy: MeterStore = .{},
    versions: handoff.Latest(MeterStore) = .init(.{}),

    fn publish(self: *MeterState) void {
        self.versions.write().* = self.live;
        self.versions.publish();
    }

    /// Audio thread: the map to use this block.
    pub fn map(self: *const MeterState) MeterMap {
        return self.audio_copy.map();
    }

    /// UI thread: the authoritative (possibly not-yet-adopted) map, for
    /// drawing and editing.
    pub fn liveMap(self: *const MeterState) MeterMap {
        return self.live.map();
    }

    /// UI thread: direct access to the live store for building a map
    /// in place (project load). Pair with `commitImmediate`.
    pub fn liveStore(self: *MeterState) *MeterStore {
        return &self.live;
    }

    /// UI/generator thread: replace the live map and mark it for adoption
    /// at the next bar boundary.
    pub fn stage(self: *MeterState, points: []const MeterPoint) void {
        self.live.clear();
        for (points) |p| self.live.append(p);
        if (self.live.len == 0) self.live.reset();
        self.publish();
    }

    /// Audio thread: adopt a pending edit, only safe to call at a bar
    /// boundary (or when not rendering). No-op when nothing is pending.
    pub fn adoptIfPending(self: *MeterState) void {
        if (self.versions.adopt()) self.audio_copy = self.versions.current().*;
    }

    /// UI thread: edit one live point's numerator/denominator in place
    /// (published as a complete version) and mark it pending for adoption at the next
    /// bar boundary. No-op if `index` is out of range.
    pub fn editMeterAt(self: *MeterState, index: usize, numerator: u8, denominator: u8) void {
        if (index < self.live.len) {
            const p = &self.live.buf[index];
            // a new numerator invalidates the grouping
            if (p.numerator != numerator) p.groups = .{};
            p.fibonacci = false;
            p.numerator = numerator;
            p.denominator = denominator;
        }
        self.publish();
    }

    /// UI thread: insert or replace a meter change at `start_bar`
    /// (start_bar 0 edits the base meter), pending adoption at the next
    /// bar boundary.
    pub fn insertChange(self: *MeterState, start_bar: u32, numerator: u8, denominator: u8) void {
        self.live.insertSorted(.{ .start_bar = start_bar, .numerator = numerator, .denominator = denominator });
        self.publish();
    }

    pub fn insertFibonacci(self: *MeterState, bar: u32) void {
        self.live.insertSorted(.{ .start_bar = bar, .numerator = 2, .denominator = 8, .fibonacci = true });
        self.publish();
    }

    /// UI thread: set the grouping of the meter segment that contains
    /// `bar` (empty = the default), pending adoption like any edit.
    pub fn setGroupsAtBar(self: *MeterState, bar: u32, groups: Groups) void {
        var i: usize = self.live.len;
        while (i > 0) {
            i -= 1;
            if (self.live.buf[i].start_bar <= bar) {
                self.live.buf[i].groups = groups;
                break;
            }
        }
        self.publish();
    }

    /// UI thread: remove the meter change at `start_bar` (bar 0 is kept).
    pub fn removeChange(self: *MeterState, start_bar: u32) void {
        self.live.removeAt(start_bar);
        self.publish();
    }

    /// Non-realtime: force the audio copy to match live immediately.
    /// Caller guarantees no concurrent render (load / stopped).
    pub fn commitImmediate(self: *MeterState) void {
        self.publish();
        self.adoptIfPending();
    }
};

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "4/4 bar length and bar starts" {
    var pts = MeterMap.singlePoint(4, 4);
    const m = MeterMap{ .points = &pts };
    try testing.expectEqual(@as(f64, 4.0), m.barLenBeats(0));
    try testing.expectEqual(@as(f64, 0.0), m.barStartBeat(0));
    try testing.expectEqual(@as(f64, 12.0), m.barStartBeat(3));
}

test "7/8 bar spans 3.5 quarter-beats" {
    var pts = MeterMap.singlePoint(7, 8);
    const m = MeterMap{ .points = &pts };
    try testing.expectEqual(@as(f64, 3.5), m.barLenBeats(0));
    try testing.expectEqual(@as(f64, 7.0), m.barStartBeat(2));
}

test "5/16 bar spans 1.25 quarter-beats" {
    var pts = MeterMap.singlePoint(5, 16);
    const m = MeterMap{ .points = &pts };
    try testing.expectEqual(@as(f64, 1.25), m.barLenBeats(0));
}

test "beatToBarPos in 4/4: bar, beat, tick" {
    var pts = MeterMap.singlePoint(4, 4);
    const m = MeterMap{ .points = &pts };

    try testing.expectEqual(BarPos{ .bar = 0, .beat = 0, .tick = 0 }, m.beatToBarPos(0.0));
    try testing.expectEqual(BarPos{ .bar = 3, .beat = 1, .tick = 0 }, m.beatToBarPos(13.0));
    // Quarter-beat 0.25 → quarter of the way into beat 0 → 240 ticks.
    try testing.expectEqual(BarPos{ .bar = 0, .beat = 0, .tick = 240 }, m.beatToBarPos(0.25));
    // Negative clamps to origin.
    try testing.expectEqual(BarPos{ .bar = 0, .beat = 0, .tick = 0 }, m.beatToBarPos(-5.0));
}

test "beatToBarPos in 7/8: eighth-note beats" {
    var pts = MeterMap.singlePoint(7, 8);
    const m = MeterMap{ .points = &pts };
    // One bar = 3.5 quarter-beats = 7 eighth-notes.
    try testing.expectEqual(BarPos{ .bar = 0, .beat = 0, .tick = 0 }, m.beatToBarPos(0.0));
    try testing.expectEqual(BarPos{ .bar = 0, .beat = 1, .tick = 0 }, m.beatToBarPos(0.5));
    try testing.expectEqual(BarPos{ .bar = 1, .beat = 0, .tick = 0 }, m.beatToBarPos(3.5));
    try testing.expectEqual(BarPos{ .bar = 1, .beat = 1, .tick = 0 }, m.beatToBarPos(4.0));
}

test "variable meter: 4/4 then 7/8 prefix-sum and seek" {
    const pts = [_]MeterPoint{
        .{ .start_bar = 0, .numerator = 4, .denominator = 4 },
        .{ .start_bar = 4, .numerator = 7, .denominator = 8 },
    };
    const m = MeterMap{ .points = &pts };

    // Bars 0..3 are 4 beats each → bar 4 starts at 16.0.
    try testing.expectEqual(@as(f64, 16.0), m.barStartBeat(4));
    // Bar 5 starts one 7/8 bar (3.5) later.
    try testing.expectEqual(@as(f64, 19.5), m.barStartBeat(5));

    // First beat of the first 7/8 bar.
    try testing.expectEqual(BarPos{ .bar = 4, .beat = 0, .tick = 0 }, m.beatToBarPos(16.0));
    // Last eighth of bar 4 (3.0 q into the bar = 6th eighth, 0-based 6).
    try testing.expectEqual(BarPos{ .bar = 4, .beat = 6, .tick = 0 }, m.beatToBarPos(19.0));
    // Downbeat of bar 5.
    try testing.expectEqual(BarPos{ .bar = 5, .beat = 0, .tick = 0 }, m.beatToBarPos(19.5));
}

test "barInfoAtBeat reports bar, start, and length" {
    const pts = [_]MeterPoint{
        .{ .start_bar = 0, .numerator = 4, .denominator = 4 },
        .{ .start_bar = 4, .numerator = 7, .denominator = 8 },
    };
    const m = MeterMap{ .points = &pts };

    // Mid bar 2 (4/4): starts at 8.0, length 4.0.
    const a = m.barInfoAtBeat(9.5);
    try testing.expectEqual(@as(u32, 2), a.bar);
    try testing.expectEqual(@as(f64, 8.0), a.bar_start_beat);
    try testing.expectEqual(@as(f64, 4.0), a.bar_len_beats);

    // Mid the first 7/8 bar: bar 4 starts at 16.0, length 3.5.
    const b = m.barInfoAtBeat(17.0);
    try testing.expectEqual(@as(u32, 4), b.bar);
    try testing.expectEqual(@as(f64, 16.0), b.bar_start_beat);
    try testing.expectEqual(@as(f64, 3.5), b.bar_len_beats);
}

test "MeterState: stage is not visible to audio until adopted" {
    var st: MeterState = .{};
    // Default audio map is 4/4.
    try testing.expectEqual(@as(f64, 4.0), st.map().barLenBeats(0));

    // Stage a 7/8 map. The audio map must NOT change yet.
    st.stage(&.{.{ .start_bar = 0, .numerator = 7, .denominator = 8 }});
    try testing.expectEqual(@as(f64, 4.0), st.map().barLenBeats(0));
    // The live (authoritative) map reflects the edit immediately.
    try testing.expectEqual(@as(f64, 3.5), st.liveMap().barLenBeats(0));

    // Adopt (as the engine does at a bar boundary) — now audio sees it.
    st.adoptIfPending();
    try testing.expectEqual(@as(f64, 3.5), st.map().barLenBeats(0));

    // Idempotent: a second adopt with nothing pending is a no-op.
    st.adoptIfPending();
    try testing.expectEqual(@as(f64, 3.5), st.map().barLenBeats(0));
}

test "MeterState: editMeterAt changes a point, visible after adopt" {
    var st: MeterState = .{};
    st.editMeterAt(0, 5, 8); // 5/8
    // Authoritative map reflects it; audio map waits for adopt.
    try testing.expectEqual(@as(f64, 2.5), st.liveMap().barLenBeats(0));
    try testing.expectEqual(@as(f64, 4.0), st.map().barLenBeats(0));
    st.adoptIfPending();
    try testing.expectEqual(@as(f64, 2.5), st.map().barLenBeats(0));
}

test "MeterStore: insertSorted keeps order and replaces duplicates" {
    var s: MeterStore = .{}; // [0:4/4]
    s.insertSorted(.{ .start_bar = 8, .numerator = 5, .denominator = 4 });
    s.insertSorted(.{ .start_bar = 4, .numerator = 7, .denominator = 8 });
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expectEqual(@as(u32, 0), s.buf[0].start_bar);
    try testing.expectEqual(@as(u32, 4), s.buf[1].start_bar);
    try testing.expectEqual(@as(u32, 8), s.buf[2].start_bar);
    // Replace the one at bar 4.
    s.insertSorted(.{ .start_bar = 4, .numerator = 3, .denominator = 4 });
    try testing.expectEqual(@as(usize, 3), s.len);
    try testing.expectEqual(@as(u8, 3), s.buf[1].numerator);
}

test "MeterStore: removeAt drops a change but never bar 0" {
    var s: MeterStore = .{};
    s.insertSorted(.{ .start_bar = 4, .numerator = 7, .denominator = 8 });
    s.insertSorted(.{ .start_bar = 8, .numerator = 5, .denominator = 4 });
    s.removeAt(4);
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqual(@as(u32, 8), s.buf[1].start_bar);
    s.removeAt(0); // ignored
    try testing.expectEqual(@as(usize, 2), s.len);
    s.removeAt(999); // no such bar
    try testing.expectEqual(@as(usize, 2), s.len);
}

test "MeterState: insert/remove change visible after adopt" {
    var st: MeterState = .{};
    st.insertChange(4, 7, 8);
    st.adoptIfPending();
    try testing.expectEqual(@as(f64, 4.0), st.map().barLenBeats(0));
    try testing.expectEqual(@as(f64, 3.5), st.map().barLenBeats(4));
    st.removeChange(4);
    st.adoptIfPending();
    try testing.expectEqual(@as(f64, 4.0), st.map().barLenBeats(4));
}

test "MeterState: commitImmediate adopts without a boundary" {
    var st: MeterState = .{};
    st.stage(&.{
        .{ .start_bar = 0, .numerator = 5, .denominator = 4 },
        .{ .start_bar = 2, .numerator = 3, .denominator = 4 },
    });
    st.commitImmediate();
    const m = st.map();
    try testing.expectEqual(@as(f64, 5.0), m.barLenBeats(0));
    try testing.expectEqual(@as(f64, 3.0), m.barLenBeats(2));
}

test "default grouping: simple vs compound meters" {
    var buf: [MAX_GROUPS]u8 = undefined;
    // Simple meters (/4) → one group; only the downbeat accents.
    try testing.expectEqualSlices(u8, &.{4}, defaultGroups(4, 4, &buf));
    try testing.expectEqualSlices(u8, &.{3}, defaultGroups(3, 4, &buf));
    // Compound-feel (/8): 3s when divisible, else 2s + trailing 3.
    try testing.expectEqualSlices(u8, &.{ 3, 3 }, defaultGroups(6, 8, &buf));
    try testing.expectEqualSlices(u8, &.{ 3, 3, 3 }, defaultGroups(9, 8, &buf));
    try testing.expectEqualSlices(u8, &.{ 2, 3 }, defaultGroups(5, 8, &buf));
    try testing.expectEqualSlices(u8, &.{ 2, 2, 3 }, defaultGroups(7, 8, &buf));
    try testing.expectEqualSlices(u8, &.{ 2, 2 }, defaultGroups(4, 8, &buf));
}

test "accentAt: 7/8 default groups to 2+2+3" {
    const p = MeterPoint{ .start_bar = 0, .numerator = 7, .denominator = 8 };
    // Downbeat at 0; secondary at group starts 2 and 4; rest weak.
    try testing.expectEqual(Accent.downbeat, p.accentAt(0));
    try testing.expectEqual(Accent.weak, p.accentAt(1));
    try testing.expectEqual(Accent.group, p.accentAt(2));
    try testing.expectEqual(Accent.weak, p.accentAt(3));
    try testing.expectEqual(Accent.group, p.accentAt(4));
    try testing.expectEqual(Accent.weak, p.accentAt(5));
    try testing.expectEqual(Accent.weak, p.accentAt(6));
}

test "groupingChoices: 7 -> 3+2+2, 2+3+2, 2+2+3; 9 all-3s first" {
    var out: [MAX_CHOICES]Groups = undefined;
    const n7 = groupingChoices(7, &out);
    try testing.expectEqual(@as(usize, 3), n7);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 2 }, out[0].slice());
    try testing.expectEqualSlices(u8, &.{ 2, 3, 2 }, out[1].slice());
    try testing.expectEqualSlices(u8, &.{ 2, 2, 3 }, out[2].slice());
    const n9 = groupingChoices(9, &out);
    try testing.expectEqualSlices(u8, &.{ 3, 3, 3 }, out[0].slice());
    try testing.expectEqual(@as(usize, 5), n9); // 3+3+3 and the four 2+2+2+3s
    try testing.expectEqual(@as(usize, 0), groupingChoices(3, &out));
    try testing.expectEqual(@as(usize, 1), groupingChoices(4, &out)); // 2+2
    try testing.expect(groupingChoices(31, &out) <= MAX_CHOICES);
}

test "explicit groups: inline, invalid ones fall back, a new numerator clears them" {
    var st: MeterState = .{};
    st.live.reset();
    st.editMeterAt(0, 7, 8);
    st.setGroupsAtBar(0, Groups.of(&.{ 3, 2, 2 }));
    st.commitImmediate();
    const p = st.map().segmentForBar(0);
    try testing.expect(p.hasGroups());
    try testing.expectEqual(Accent.group, p.accentAt(3));
    try testing.expectEqual(Accent.weak, p.accentAt(2));
    const bad = MeterPoint{ .start_bar = 0, .numerator = 7, .denominator = 8, .groups = Groups.of(&.{ 3, 3 }) };
    try testing.expect(!bad.hasGroups());
    st.editMeterAt(0, 5, 8);
    try testing.expect(!st.liveMap().points[0].hasGroups());
}

test "accentAt: explicit groups override the default (3+2+2)" {
    const p = MeterPoint{ .start_bar = 0, .numerator = 7, .denominator = 8, .groups = Groups.of(&.{ 3, 2, 2 }) };
    try testing.expectEqual(Accent.downbeat, p.accentAt(0));
    try testing.expectEqual(Accent.group, p.accentAt(3));
    try testing.expectEqual(Accent.group, p.accentAt(5));
    try testing.expectEqual(Accent.weak, p.accentAt(2));
}

test "accentAt: 4/4 has no secondary accents" {
    const p = MeterPoint{ .start_bar = 0, .numerator = 4, .denominator = 4 };
    try testing.expectEqual(Accent.downbeat, p.accentAt(0));
    try testing.expectEqual(Accent.weak, p.accentAt(1));
    try testing.expectEqual(Accent.weak, p.accentAt(2));
    try testing.expectEqual(Accent.weak, p.accentAt(3));
}

test "meterBeat: accent + phase" {
    var pts = MeterMap.singlePoint(7, 8);
    const m = MeterMap{ .points = &pts };
    // Start of the 3rd eighth (beat index 2) = group accent, phase 0.
    const a = m.meterBeat(1.0); // 1.0 quarter = 2 eighths in
    try testing.expectEqual(Accent.group, a.accent);
    try testing.expectApproxEqAbs(@as(f64, 0.0), a.phase, 1e-9);
    // Halfway into the downbeat eighth.
    const b = m.meterBeat(0.25); // 0.25 quarter = half an eighth
    try testing.expectEqual(Accent.downbeat, b.accent);
    try testing.expectApproxEqAbs(@as(f64, 0.5), b.phase, 1e-9);
}

test "segmentForBar picks the governing point" {
    const pts = [_]MeterPoint{
        .{ .start_bar = 0, .numerator = 4, .denominator = 4 },
        .{ .start_bar = 4, .numerator = 7, .denominator = 8 },
        .{ .start_bar = 8, .numerator = 5, .denominator = 4 },
    };
    const m = MeterMap{ .points = &pts };
    try testing.expectEqual(@as(u8, 4), m.segmentForBar(0).numerator);
    try testing.expectEqual(@as(u8, 4), m.segmentForBar(3).numerator);
    try testing.expectEqual(@as(u8, 7), m.segmentForBar(4).numerator);
    try testing.expectEqual(@as(u8, 7), m.segmentForBar(7).numerator);
    try testing.expectEqual(@as(u8, 5), m.segmentForBar(8).numerator);
    try testing.expectEqual(@as(u8, 5), m.segmentForBar(100).numerator);
}

test "ticks follow the meter: 7/8 groups, then 4/4 downbeat" {
    var pts = [_]MeterPoint{
        .{ .start_bar = 0, .numerator = 7, .denominator = 8 },
        .{ .start_bar = 1, .numerator = 4, .denominator = 4 },
    };
    const m = MeterMap{ .points = &pts };
    const t0 = m.tickAtOrAfter(0);
    try std.testing.expectEqual(Accent.downbeat, t0.accent);
    try std.testing.expectEqual(@as(f64, 0), t0.beat);
    // Just past the downbeat: the next eighth, a weak or group beat.
    const t1 = m.tickAtOrAfter(0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), t1.beat, 1e-9);
    // Past the 7th eighth: the next bar, 4/4, begins at 3.5.
    const t7 = m.tickAtOrAfter(3.2);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), t7.beat, 1e-9);
    try std.testing.expectEqual(Accent.downbeat, t7.accent);
    // Then quarter notes.
    const t8 = m.tickAtOrAfter(3.51);
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), t8.beat, 1e-9);
}

test "repeating Fibonacci meter follows edits, cycles and exact beat boundaries" {
    var st: MeterState = .{};
    st.insertChange(10002, 4, 4);
    st.insertFibonacci(2);
    st.adoptIfPending();
    const m = st.map();
    try std.testing.expectEqual(3, m.points.len);
    const expected = [_]u8{ 2, 3, 5, 8, 13 };
    for (0..10000) |i| {
        const bar: u32 = @intCast(i + 2);
        const q = m.barStartBeat(bar);
        try std.testing.expectEqual(expected[i % 5], m.segmentForBar(bar).numerator);
        try std.testing.expectEqual(bar, m.beatToBarPos(q).bar);
        try std.testing.expectEqual(bar - 1, m.barInfoAtBeat(q - 0.01).bar);
        try std.testing.expectEqual(Accent.downbeat, m.tickAtOrAfter(q).accent);
    }
    try std.testing.expectEqual(31008.0, m.barStartBeat(10002));
    try std.testing.expectEqual(4.0, m.barInfoAtBeat(31008).bar_len_beats);
    st.removeChange(10002);
    try std.testing.expectEqual(1.0, st.liveMap().barLenBeats(10002));
}

test "a section starting mid Fibonacci cycle retains its phase" {
    const points = [_]MeterPoint{.{ .start_bar = 0, .numerator = 8, .denominator = 8, .fibonacci = true }};
    const map = MeterMap{ .points = &points };
    try std.testing.expectEqual(10.5, map.barStartBeat(2));
    try std.testing.expectEqual(15.5, map.barStartBeat(5));
    try std.testing.expectEqual(13, map.segmentForBar(6).numerator);
    try std.testing.expectEqual(7, map.beatToBarPos(26).bar);
}
