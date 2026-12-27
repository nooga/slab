//! Warp (docs/29): an audio clip's map from its own beats to source
//! seconds, the edits on it, and the band-limited reader every audio clip
//! plays through. The map and the reader are plain functions over slices,
//! for the UI thread and the audio thread alike; nothing here allocates
//! except the clip edits, which run on the UI thread.

const std = @import("std");
const tempo_mod = @import("tempo.zig");
const clip_mod = @import("clip.zig");
const tempo_detect = @import("tempo_detect.zig");
const transients = @import("transients.zig");

/// A moment of the source pinned to a content beat.
pub const Marker = struct {
    sec: f64,
    beat: f64,
};

/// How a warped clip keeps time (docs/29 §The algorithms).
pub const Mode = enum(u8) {
    tape,
    beats,
    voice,
    mix,
    smear,

    pub fn label(m: Mode) []const u8 {
        return switch (m) {
            .tape => "TAPE",
            .beats => "BEATS",
            .voice => "VOICE",
            .mix => "MIX",
            .smear => "SMEAR",
        };
    }

    pub fn parse(s: []const u8) ?Mode {
        return std.meta.stringToEnum(Mode, s);
    }
};

/// Where BEATS cuts (docs/29 §BEATS): at the transients, or on a grid of
/// content beats.
pub const Preserve = enum(u8) {
    hits,
    d16,
    d8,
    d4,

    pub fn label(p: Preserve) []const u8 {
        return switch (p) {
            .hits => "HITS",
            .d16 => "1/16",
            .d8 => "1/8",
            .d4 => "1/4",
        };
    }

    /// The grid in beats, null for the transients.
    pub fn beats(p: Preserve) ?f64 {
        return switch (p) {
            .hits => null,
            .d16 => 0.25,
            .d8 => 0.5,
            .d4 => 1,
        };
    }
};

/// What fills a stretched slice after its own audio: silence, or its
/// tail looped back and forth.
pub const Gap = enum(u8) {
    cut,
    loop,

    pub fn label(g: Gap) []const u8 {
        return switch (g) {
            .cut => "CUT",
            .loop => "LOOP",
        };
    }
};

/// Whether a mode runs on a stretcher (state kept between blocks).
pub fn stretches(m: Mode) bool {
    return m == .mix or m == .voice or m == .smear;
}

pub fn parseEnum(comptime E: type, s: []const u8) ?E {
    return std.meta.stringToEnum(E, s);
}

// ── The map ──────────────────────────────────────────────────────────

/// Markers, strictly increasing in both `sec` and `beat`, at least two.
/// Between two the source plays linearly; past either end it continues
/// at the nearest segment's rate.
pub const Map = struct {
    m: []const Marker,

    pub fn init(m: []const Marker) Map {
        return .{ .m = m };
    }

    /// The segment (its first marker's index) holding content beat `b`,
    /// the first or last one past the ends.
    pub fn segAtBeat(self: Map, b: f64) usize {
        var lo: usize = 0;
        var hi: usize = self.m.len - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.m[mid].beat <= b) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn segAtSec(self: Map, s: f64) usize {
        var lo: usize = 0;
        var hi: usize = self.m.len - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.m[mid].sec <= s) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Source seconds per content beat over segment `i`.
    pub fn slope(self: Map, i: usize) f64 {
        const a = self.m[i];
        const b = self.m[i + 1];
        return (b.sec - a.sec) / (b.beat - a.beat);
    }

    pub fn secAt(self: Map, b: f64) f64 {
        const i = self.segAtBeat(b);
        return self.m[i].sec + (b - self.m[i].beat) * self.slope(i);
    }

    pub fn beatAt(self: Map, s: f64) f64 {
        const i = self.segAtSec(s);
        return self.m[i].beat + (s - self.m[i].sec) / self.slope(i);
    }

    /// The tempo the source plays in over the segment under `b` (its SEG
    /// BPM).
    pub fn bpmAt(self: Map, b: f64) f64 {
        return 60.0 / self.slope(self.segAtBeat(b));
    }

    /// A stretch of the content `[b0, b1)` that plays `[s0, s1)` of the
    /// source linearly.
    pub const Span = struct { b0: f64, b1: f64, s0: f64, s1: f64 };

    /// The linear spans covering content beats `[lo, hi)`, clipped to the
    /// source's `[0, len)`: what the waveform draws, segment by segment.
    pub fn spans(self: Map, lo: f64, hi: f64, len: f64, out: []Span) []Span {
        var n: usize = 0;
        const blo = @max(lo, self.beatAt(0));
        const bhi = @min(hi, self.beatAt(len));
        if (bhi <= blo) return out[0..0];
        var i = self.segAtBeat(blo);
        var b = blo;
        while (b < bhi and n < out.len) {
            const end = if (i + 2 < self.m.len) @min(bhi, self.m[i + 1].beat) else bhi;
            if (end > b) {
                out[n] = .{ .b0 = b, .b1 = end, .s0 = self.secAt(b), .s1 = self.secAt(end) };
                n += 1;
            }
            b = end;
            if (i + 2 < self.m.len) i += 1;
        }
        return out[0..n];
    }
};

/// Whether `m` is a valid map: two or more, strictly increasing.
pub fn valid(m: []const Marker) bool {
    if (m.len < 2) return false;
    for (m[1..], m[0 .. m.len - 1]) |b, a| if (!(b.sec > a.sec and b.beat > a.beat)) return false;
    return true;
}

// ── Clip edits (UI thread) ───────────────────────────────────────────

/// The mode a clip warps in first (docs/29 §The algorithms): BEATS for a
/// loop dense with hits, MIX for the rest (and while the hits aren't
/// found yet).
pub fn defaultMode(onsets: ?[]const f64, len: f64) Mode {
    const on = onsets orelse return .mix;
    if (len <= 0 or len > 30) return .mix;
    return if (@as(f64, @floatFromInt(on.len)) / len >= 2) .beats else .mix;
}

/// Warp an unwarped clip on, keeping its sound where it sits: the source
/// laid on beats at the tempo under its start, its window as the offset
/// and length, in `defaultMode`. `len` is the source's length in seconds.
pub fn warpOn(alloc: std.mem.Allocator, clip: *clip_mod.Clip, tmap: *const tempo_mod.TempoMap, len: f64, onsets: ?[]const f64) !void {
    if (clip.audio.warp) return;
    clip.audio.mode = defaultMode(onsets, len);
    const bps = tmap.bpmAt(clip.start_beat) / 60.0;
    const total = @max(len, clip.audio.start_sec + clip.audio.dur_sec, 0.001);
    clip.warp_markers.clearRetainingCapacity();
    try clip.warp_markers.appendSlice(alloc, &.{
        .{ .sec = 0, .beat = 0 },
        .{ .sec = total, .beat = total * bps },
    });
    // Reversed, the content is the mirrored source; the window's head
    // there is what the source's end leaves.
    const head = if (clip.audio.reversed) total - (clip.audio.start_sec + clip.audio.dur_sec) else clip.audio.start_sec;
    clip.audio.offset_beats = head * bps;
    clip.length_beats = @max(MIN_BEATS, clip.audio.dur_sec * bps);
    clip.audio.warp = true;
}

/// Back to a window: the source seconds its first and last beat map to.
/// The caller reflows its length through the tempo map.
pub fn warpOff(clip: *clip_mod.Clip, len: f64) void {
    if (!clip.audio.warp) return;
    const map = Map{ .m = clip.warp_markers.items };
    if (valid(map.m)) {
        const s0 = std.math.clamp(map.secAt(clip.audio.offset_beats), 0, len);
        const s1 = std.math.clamp(map.secAt(clip.audio.offset_beats + clip.length_beats), s0, len);
        clip.audio.start_sec = if (clip.audio.reversed) len - s1 else s0;
        clip.audio.dur_sec = s1 - s0;
    }
    clip.audio.warp = false;
}

/// Scale a warped clip's content by `k` about its start: every marker's
/// beat and the offset times `k`, so the same audio fills `k` times the
/// beats.
pub fn stretch(clip: *clip_mod.Clip, k: f64) void {
    for (clip.warp_markers.items) |*mk| mk.beat *= k;
    clip.audio.offset_beats *= k;
    clip.length_beats *= k;
}

/// Reverse a warped clip in place: the same region, backwards, over the
/// same beats (docs/29 §The model). `len` is the source's seconds.
pub fn mirror(clip: *clip_mod.Clip, len: f64) void {
    const m = clip.warp_markers.items;
    const pivot = 2 * clip.audio.offset_beats + clip.length_beats;
    for (m) |*mk| mk.* = .{ .sec = len - mk.sec, .beat = pivot - mk.beat };
    std.mem.reverse(Marker, m);
    clip.audio.reversed = !clip.audio.reversed;
}

/// Lay a clip on a detected tempo (docs/29 §Transients): the downbeat
/// `first` on content beat 0, `bpm` from there, the pickup before it
/// trimmed off unless the window starts later. Warps it on.
pub fn fitTempo(alloc: std.mem.Allocator, clip: *clip_mod.Clip, bpm: f64, first: f64, len: f64) !void {
    const p = 60 / bpm;
    const n = @max(1, @floor((len - first) / p));
    clip.warp_markers.clearRetainingCapacity();
    try clip.warp_markers.appendSlice(alloc, &.{
        .{ .sec = first, .beat = 0 },
        .{ .sec = first + n * p, .beat = n },
    });
    const map = Map{ .m = clip.warp_markers.items };
    const s0 = if (clip.audio.warp) map.secAt(clip.audio.offset_beats) else clip.audio.start_sec;
    const s1 = if (clip.audio.warp) map.secAt(clip.audio.offset_beats + clip.length_beats) else clip.audio.start_sec + clip.audio.dur_sec;
    clip.audio.offset_beats = @max(0, map.beatAt(s0));
    clip.length_beats = @max(MIN_BEATS, map.beatAt(@min(s1, len)) - clip.audio.offset_beats);
    clip.audio.warp = true;
}

/// Warp a clip onto the tempo its hits say, when the guess is sure (and
/// it isn't reversed): true if it did. Off or on, the clip ends up warped
/// only if so.
pub fn detectAndFit(alloc: std.mem.Allocator, clip: *clip_mod.Clip, hits: *const transients.Onsets, len: f64) !bool {
    if (clip.audio.reversed) return false;
    const g = (try tempo_detect.detect(alloc, hits.sec, hits.strength, hits.low, len)) orelse return false;
    if (!g.sure()) return false;
    const was = clip.audio.warp;
    if (!was) clip.audio.mode = defaultMode(hits.sec, len);
    try fitTempo(alloc, clip, g.bpm, g.first, len);
    return true;
}

/// Lay a clip on beats tracked through it (`beats`, source seconds, the
/// first a downbeat): a marker on every bar's first beat and the last
/// one, so a take that drifts stays on the grid. The window keeps its
/// seconds. Warps it on.
pub fn followBeats(alloc: std.mem.Allocator, clip: *clip_mod.Clip, beats: []const f64, len: f64) !void {
    if (beats.len < 2) return;
    const s0 = if (clip.audio.warp and valid(clip.warp_markers.items)) Map.init(clip.warp_markers.items).secAt(clip.audio.offset_beats) else clip.audio.start_sec;
    const s1 = if (clip.audio.warp and valid(clip.warp_markers.items)) Map.init(clip.warp_markers.items).secAt(clip.audio.offset_beats + clip.length_beats) else clip.audio.start_sec + clip.audio.dur_sec;
    clip.warp_markers.clearRetainingCapacity();
    for (beats, 0..) |t, k| if (k % 4 == 0 or k + 1 == beats.len) {
        try clip.warp_markers.append(alloc, .{ .sec = t, .beat = @floatFromInt(k) });
    };
    if (!valid(clip.warp_markers.items)) return;
    const map = Map.init(clip.warp_markers.items);
    clip.audio.offset_beats = @max(0, map.beatAt(s0));
    clip.length_beats = @max(MIN_BEATS, map.beatAt(@min(s1, len)) - clip.audio.offset_beats);
    clip.audio.warp = true;
}

/// Warp a take onto its beats as they drift: detect, then follow them. True
/// if it did.
pub fn detectAndFollow(alloc: std.mem.Allocator, clip: *clip_mod.Clip, hits: *const transients.Onsets, len: f64) !bool {
    if (clip.audio.reversed) return false;
    const g = (try tempo_detect.detect(alloc, hits.sec, hits.strength, hits.low, len)) orelse return false;
    const beats = try tempo_detect.trackBeats(alloc, hits.sec, hits.strength, len, g);
    defer alloc.free(beats);
    if (!clip.audio.warp) clip.audio.mode = defaultMode(hits.sec, len);
    try followBeats(alloc, clip, beats, len);
    return clip.audio.warp;
}

/// The song's tempo that plays a warped clip at its own speed (docs/29
/// §Audio on the time axis): a step at each marker inside it, at that
/// segment's SEG BPM over the track's ratio `rate` (the clip's song beats
/// hold `length_beats · rate` content beats). Song beats and tempos into
/// `out`; how many.
pub fn songTempo(clip: *const clip_mod.Clip, rate: f64, out: []tempo_mod.TempoPoint) usize {
    const m = clip.warp_markers.items;
    if (!valid(m)) return 0;
    const map = Map.init(m);
    const o = clip.audio.offset_beats;
    const end = o + clip.length_beats * rate;
    var n: usize = 0;
    var b = o;
    while (b < end - 1e-9 and n < out.len) {
        const i = map.segAtBeat(b);
        out[n] = .{ .beat = clip.start_beat + (b - o) / rate, .bpm = std.math.clamp(map.bpmAt(b) / rate, 20, 400), .ramp = false };
        n += 1;
        if (i + 2 >= m.len or m[i + 1].beat >= end) break;
        b = m[i + 1].beat;
    }
    return n;
}

/// A slice of a clip for the sampler (docs/29 §Slice to drum machine):
/// the source seconds it holds, the content beat it starts on, and how
/// hard its hit is (0..1).
pub const Slice = struct { s0: f64, s1: f64, beat: f64, strength: f32 };

/// The clip's played region cut as BEATS cuts it (its PRESERVE): at the
/// hits inside it, or on its grid of content beats, the first slice from
/// the clip's start. `rate` is its track's tempo ratio: the clip's song
/// beats hold `length_beats · rate` content beats. At most `out.len`;
/// none shorter than 30 ms.
pub fn slices(clip: *const clip_mod.Clip, rate: f64, hits: ?*const transients.Onsets, out: []Slice) usize {
    const m = clip.warp_markers.items;
    if (!valid(m) or out.len == 0) return 0;
    const map = Map.init(m);
    const lo = clip.audio.offset_beats;
    const hi = lo + clip.length_beats * rate;
    var n: usize = 0;
    out[0] = .{ .s0 = map.secAt(lo), .s1 = 0, .beat = lo, .strength = 0.8 };
    n = 1;
    const Add = struct {
        fn one(o: []Slice, k: *usize, mp: Map, b: f64, st: f32) void {
            if (k.* == o.len) return;
            const sec = mp.secAt(b);
            if (sec - o[k.* - 1].s0 < 0.03) {
                // Too close: it's the same hit (a stronger one wins).
                if (k.* > 1 or b - o[0].beat < 1e-9) o[k.* - 1].strength = @max(o[k.* - 1].strength, st);
                return;
            }
            o[k.*] = .{ .s0 = sec, .s1 = 0, .beat = b, .strength = st };
            k.* += 1;
        }
    };
    if (clip.audio.preserve.beats()) |div| {
        var b = (@floor(lo / div) + 1) * div;
        while (b < hi - 1e-9) : (b += div) Add.one(out, &n, map, b, 0.8);
    } else if (hits) |h| {
        for (h.sec, h.strength) |t, st| {
            const b = map.beatAt(t);
            if (b <= lo + 1e-9) {
                if (b > lo - 0.01) out[0].strength = @max(out[0].strength, st);
                continue;
            }
            if (b >= hi - 1e-9) break;
            Add.one(out, &n, map, b, st);
        }
    }
    for (out[0..n], 0..) |*sl, k| sl.s1 = if (k + 1 < n) out[k + 1].s0 else map.secAt(hi);
    return n;
}

/// Back to straight at the tempo where the clip starts: two markers.
pub fn clearMarkers(alloc: std.mem.Allocator, clip: *clip_mod.Clip) !void {
    const map = Map{ .m = clip.warp_markers.items };
    if (!valid(map.m)) return;
    const o = clip.audio.offset_beats;
    const s = map.secAt(o);
    const bps = map.bpmAt(o) / 60;
    clip.warp_markers.clearRetainingCapacity();
    try clip.warp_markers.appendSlice(alloc, &.{ .{ .sec = s, .beat = o }, .{ .sec = s + 1, .beat = o + bps } });
}

/// Set the SEG BPM of the whole map: every beat scaled, so the same audio
/// fills more or fewer of them (×2, ÷2, a typed tempo).
pub fn setTempo(clip: *clip_mod.Clip, bpm: f64) void {
    const map = Map{ .m = clip.warp_markers.items };
    if (!valid(map.m) or bpm <= 0) return;
    stretch(clip, bpm / map.bpmAt(clip.audio.offset_beats));
}

const EPS = 1e-4;

/// A marker at content beat `beat`, on the audio that plays there now.
/// Its index, or null when one is already there.
pub fn addMarker(alloc: std.mem.Allocator, clip: *clip_mod.Clip, beat: f64) !?usize {
    const m = clip.warp_markers.items;
    const map = Map{ .m = m };
    var i: usize = 0;
    while (i < m.len and m[i].beat < beat) : (i += 1) {}
    if ((i < m.len and m[i].beat - beat < EPS) or (i > 0 and beat - m[i - 1].beat < EPS)) return null;
    try clip.warp_markers.insert(alloc, i, .{ .sec = map.secAt(beat), .beat = beat });
    return i;
}

/// A marker on the moment at `sec` (a transient), where it plays now.
pub fn addMarkerAt(alloc: std.mem.Allocator, clip: *clip_mod.Clip, sec: f64) !?usize {
    const map = Map{ .m = clip.warp_markers.items };
    for (clip.warp_markers.items, 0..) |mk, i| if (@abs(mk.sec - sec) < EPS) return i;
    return addMarker(alloc, clip, map.beatAt(sec));
}

/// Hold the other edge and the neighboring note steady while a Tune edge moves.
pub fn pinNoteEdge(alloc: std.mem.Allocator, clip: *clip_mod.Clip, sec: f64, other: f64, anchor: f64) !?usize {
    if (!valid(clip.warp_markers.items)) return null;
    try clip.warp_markers.ensureUnusedCapacity(alloc, 3);
    _ = try addMarkerAt(alloc, clip, anchor);
    _ = try addMarkerAt(alloc, clip, other);
    return addMarkerAt(alloc, clip, sec);
}

test "audio roll: moving a shared edge leaves surrounding beats fixed" {
    const alloc = std.testing.allocator;
    var c = try testClip(alloc);
    defer c.deinit(alloc);
    const i = (try pinNoteEdge(alloc, &c, 2, 3, 1)).?;
    moveMarker(&c, i, 4.5);
    const map = Map.init(c.warp_markers.items);
    try std.testing.expectEqual(@as(f64, 4.5), map.beatAt(2));
    try std.testing.expectEqual(@as(f64, 2), map.beatAt(1));
    try std.testing.expectEqual(@as(f64, 6), map.beatAt(3));
    try std.testing.expectEqual(i, (try pinNoteEdge(alloc, &c, 2, 3, 1)).?);
    try std.testing.expectEqual(@as(usize, 5), c.warp_markers.items.len);
}

/// Move marker `i` to content beat `beat`, its audio with it: the
/// segments on either side stretch. Kept between its neighbors.
pub fn moveMarker(clip: *clip_mod.Clip, i: usize, beat: f64) void {
    const m = clip.warp_markers.items;
    const lo = if (i > 0) m[i - 1].beat + EPS else -std.math.inf(f64);
    const hi = if (i + 1 < m.len) m[i + 1].beat - EPS else std.math.inf(f64);
    m[i].beat = std.math.clamp(beat, lo, hi);
}

/// Slide the audio under marker `i`: it stays on its beat and pins the
/// source at `sec` instead. Kept between its neighbors.
pub fn slideMarker(clip: *clip_mod.Clip, i: usize, sec: f64) void {
    const m = clip.warp_markers.items;
    const lo = if (i > 0) m[i - 1].sec + EPS else -std.math.inf(f64);
    const hi = if (i + 1 < m.len) m[i + 1].sec - EPS else std.math.inf(f64);
    m[i].sec = std.math.clamp(sec, lo, hi);
}

/// Remove marker `i`, keeping two.
pub fn removeMarker(clip: *clip_mod.Clip, i: usize) void {
    if (clip.warp_markers.items.len <= 2) return;
    _ = clip.warp_markers.orderedRemove(i);
}

/// Warp straight from marker `i` on: the markers after it go, and the
/// audio carries on at the tempo it came in with.
pub fn straightFrom(clip: *clip_mod.Clip, i: usize) void {
    const m = clip.warp_markers.items;
    if (i + 1 >= m.len) return;
    const map = Map{ .m = m };
    const slope = map.slope(if (i > 0) i - 1 else 0);
    const at = m[i];
    clip.warp_markers.items.len = i + 1;
    if (i == 0) {
        clip.warp_markers.appendAssumeCapacity(.{ .sec = at.sec + 1, .beat = at.beat + 1 / slope });
    }
}

/// Quantize to the grid (docs/29 §Editing): a marker on every transient
/// (stronger than `min_strength`) that plays inside the clip, moved by
/// `amount` (0..1) toward the nearest `div` of the song's grid. `song0`
/// is the song beat the clip's content beat 0 plays on.
pub fn quantize(alloc: std.mem.Allocator, clip: *clip_mod.Clip, onsets: []const f64, strength: []const f32, min_strength: f32, div: f64, song0: f64, amount: f64) !void {
    const old = try alloc.dupe(Marker, clip.warp_markers.items);
    defer alloc.free(old);
    const map = Map{ .m = old };
    const lo = clip.audio.offset_beats;
    const hi = lo + clip.length_beats;
    var out: std.ArrayList(Marker) = .empty;
    defer out.deinit(alloc);
    // The clip's edges stay where they play.
    try out.append(alloc, .{ .sec = map.secAt(lo), .beat = lo });
    for (onsets, strength) |t, st| {
        if (st < min_strength) continue;
        const b = map.beatAt(t);
        if (b <= lo + EPS or b >= hi - EPS) continue;
        const q = @round((song0 + b) / div) * div - song0;
        const nb = b + (q - b) * amount;
        const last = out.items[out.items.len - 1];
        if (nb <= last.beat + EPS or t <= last.sec + EPS or nb >= hi - EPS) continue;
        try out.append(alloc, .{ .sec = t, .beat = nb });
    }
    const end = Marker{ .sec = map.secAt(hi), .beat = hi };
    if (end.sec > out.items[out.items.len - 1].sec + EPS) try out.append(alloc, end);
    if (!valid(out.items)) return;
    clip.warp_markers.clearRetainingCapacity();
    try clip.warp_markers.appendSlice(alloc, out.items);
}

// ── The band-limited reader (docs/29 §The band-limited reader) ──────

/// Zero crossings each side, and table points per crossing.
const ZC = 8;
const RES = 512;
/// The widest the kernel gets when reading fast: past 4× it aliases
/// rather than cost more.
const MAX_SQUEEZE = 4.0;
const MIN_BEATS = 1.0 / 16.0;

fn bessel0(x: f64) f64 {
    var sum: f64 = 1;
    var term: f64 = 1;
    var k: f64 = 1;
    while (k < 40) : (k += 1) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
    }
    return sum;
}

const KERNEL: [ZC * RES + 2]f32 = blk: {
    @setEvalBranchQuota(10_000_000);
    const beta = 9.0;
    var t: [ZC * RES + 2]f32 = undefined;
    const bessel_beta = bessel0(beta);
    for (&t, 0..) |*v, i| {
        if (i >= ZC * RES) {
            v.* = 0;
            continue;
        }
        const x = @as(f64, @floatFromInt(i)) / RES;
        // Exactly zero on the crossings, so an integer read is the sample.
        if (i % RES == 0) {
            v.* = if (i == 0) 1 else 0;
            continue;
        }
        const sinc = @sin(std.math.pi * x) / (std.math.pi * x);
        const r = x / ZC;
        v.* = @floatCast(sinc * bessel0(beta * @sqrt(1 - r * r)) / bessel_beta);
    }
    break :blk t;
};

fn kernel(x: f64) f32 {
    const p = @abs(x) * RES;
    if (p >= ZC * RES) return 0;
    const i: usize = @intFromFloat(p);
    const f: f32 = @floatCast(p - @as(f64, @floatFromInt(i)));
    return KERNEL[i] + (KERNEL[i + 1] - KERNEL[i]) * f;
}

/// One stereo frame of `l`/`r` (r null: mono) at fractional position
/// `pos`, reading `ratio` source samples per output sample: the cutoff
/// falls to 1/ratio when reading fast. Outside `[0, len)` is silence.
pub fn read(l: [*]const f64, r: ?[*]const f64, len: usize, pos: f64, ratio: f64) [2]f32 {
    const fc: f64 = if (ratio > 1) 1.0 / @min(ratio, MAX_SQUEEZE) else 1.0;
    const reach = @as(f64, ZC) / fc;
    const flen: f64 = @floatFromInt(len);
    if (pos <= -reach or pos >= flen + reach) return .{ 0, 0 };
    const j0f = @max(0, @floor(pos - reach) + 1);
    const j1f = @min(flen - 1, @floor(pos + reach));
    if (j1f < j0f) return .{ 0, 0 };
    var sl: f64 = 0;
    var sr: f64 = 0;
    var j: usize = @intFromFloat(j0f);
    const j1: usize = @intFromFloat(j1f);
    const rr = r orelse l;
    while (j <= j1) : (j += 1) {
        const w: f64 = kernel((pos - @as(f64, @floatFromInt(j))) * fc);
        sl += l[j] * w;
        sr += rr[j] * w;
    }
    return .{ @floatCast(sl * fc), @floatCast(sr * fc) };
}

// ── Tests ────────────────────────────────────────────────────────────

test "map: linear between markers, extrapolated past them" {
    const m = [_]Marker{ .{ .sec = 0, .beat = 0 }, .{ .sec = 2, .beat = 4 }, .{ .sec = 3, .beat = 8 } };
    const map = Map{ .m = &m };
    try std.testing.expectApproxEqAbs(@as(f64, 1), map.secAt(2), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), map.secAt(6), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 3.25), map.secAt(9), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -0.5), map.secAt(-1), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 6), map.beatAt(2.5), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 120), map.bpmAt(1), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 240), map.bpmAt(5), 1e-9);
    var buf: [8]Map.Span = undefined;
    const sp = map.spans(-4, 20, 3.5, &buf);
    try std.testing.expectEqual(@as(usize, 2), sp.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0), sp[0].b0, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 4), sp[0].b1, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 10), sp[1].b1, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), sp[1].s1, 1e-12);
}

fn testClip(alloc: std.mem.Allocator) !clip_mod.Clip {
    var c = clip_mod.Clip.initAudio("t", 0, 8, 0);
    c.audio.warp = true;
    try c.warp_markers.appendSlice(alloc, &.{ .{ .sec = 0, .beat = 0 }, .{ .sec = 4, .beat = 8 } });
    return c;
}

test "edits: add, move, slide, remove, straight" {
    const alloc = std.testing.allocator;
    var c = try testClip(alloc);
    defer c.deinit(alloc);
    const i = (try addMarker(alloc, &c, 4)).?;
    try std.testing.expectEqual(@as(usize, 1), i);
    try std.testing.expectApproxEqAbs(@as(f64, 2), c.warp_markers.items[1].sec, 1e-12);
    try std.testing.expect((try addMarker(alloc, &c, 4)) == null);
    moveMarker(&c, 1, 5); // 5 beats in the first 2 s, 3 in the next
    const map = Map{ .m = c.warp_markers.items };
    try std.testing.expectApproxEqAbs(@as(f64, 150), map.bpmAt(1), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 90), map.bpmAt(6), 1e-9);
    moveMarker(&c, 1, 20); // kept before its neighbor
    try std.testing.expect(c.warp_markers.items[1].beat < 8);
    slideMarker(&c, 1, 1);
    try std.testing.expectApproxEqAbs(@as(f64, 1), c.warp_markers.items[1].sec, 1e-12);
    straightFrom(&c, 1);
    try std.testing.expectEqual(@as(usize, 2), c.warp_markers.items.len);
    removeMarker(&c, 0); // two stay
    try std.testing.expectEqual(@as(usize, 2), c.warp_markers.items.len);
}

test "edits: tempo, fit, quantize" {
    const alloc = std.testing.allocator;
    var c = try testClip(alloc);
    defer c.deinit(alloc);
    setTempo(&c, 60); // 120 → 60: the same audio on half the beats
    try std.testing.expectApproxEqAbs(@as(f64, 4), c.length_beats, 1e-9);
    try fitTempo(alloc, &c, 100, 0.3, 4);
    const map = Map{ .m = c.warp_markers.items };
    try std.testing.expectApproxEqAbs(@as(f64, 0), map.beatAt(0.3), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 100), map.bpmAt(1), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), c.audio.offset_beats, 1e-9); // the pickup trimmed

    var q = try testClip(alloc);
    defer q.deinit(alloc);
    // Hits a little off the eighths (0.25 s at 120): pulled onto them.
    const on = [_]f64{ 0.27, 0.49, 0.77, 1.02 };
    const st = [_]f32{ 1, 1, 1, 0.01 };
    try quantize(alloc, &q, &on, &st, 0.05, 0.5, 0, 1);
    const qm = Map{ .m = q.warp_markers.items };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), qm.beatAt(0.27), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), qm.beatAt(0.49), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), qm.beatAt(0.77), 1e-9);
    try std.testing.expectEqual(@as(usize, 5), q.warp_markers.items.len); // the weak one left be
}

test "songTempo: a step per marker inside the clip, at its own speed" {
    const alloc = std.testing.allocator;
    var c = clip_mod.Clip.initAudio("t", 4, 10, 0);
    defer c.deinit(alloc);
    c.audio.warp = true;
    c.audio.offset_beats = 1;
    // 120 BPM for 4 beats, then 240.
    try c.warp_markers.appendSlice(alloc, &.{ .{ .sec = 0, .beat = 0 }, .{ .sec = 2, .beat = 4 }, .{ .sec = 3, .beat = 8 } });
    var pts: [8]tempo_mod.TempoPoint = undefined;
    const n = songTempo(&c, 1, &pts);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectApproxEqAbs(@as(f64, 4), pts[0].beat, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 120), pts[0].bpm, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 7), pts[1].beat, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 240), pts[1].bpm, 1e-9);
    // On a track at 3:2 the song runs at 2/3 of that.
    _ = songTempo(&c, 1.5, &pts);
    try std.testing.expectApproxEqAbs(@as(f64, 80), pts[0].bpm, 1e-9);
}

test "slices: at the hits inside the clip, or on its grid" {
    const alloc = std.testing.allocator;
    var c = try testClip(alloc); // 120 BPM, 8 beats over 4 s
    defer c.deinit(alloc);
    c.audio.offset_beats = 1;
    c.length_beats = 4; // 0.5 s .. 2.5 s
    var on_sec = [_]f64{ 0.2, 0.5, 1.0, 1.01, 1.75, 2.6 };
    var on_st = [_]f32{ 1, 0.5, 0.9, 0.3, 0.7, 1 };
    var on_low = [_]f32{ 0, 0, 0, 0, 0, 0 };
    const h = transients.Onsets{ .sec = &on_sec, .strength = &on_st, .low = &on_low };
    var out: [16]Slice = undefined;
    const n = slices(&c, 1, &h, &out);
    // From the clip's start (the hit right on it), 1.0 (1.01 merged), 1.75.
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), out[0].s0, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), out[0].strength, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), out[1].s0, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.75), out[1].s1, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), out[2].s1, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), out[2].beat, 1e-9);
    c.audio.preserve = .d4;
    try std.testing.expectEqual(@as(usize, 4), slices(&c, 1, null, &out));
    try std.testing.expectApproxEqAbs(@as(f64, 2), out[1].beat, 1e-9);
}

test "reader: integer positions are the samples, between them it interpolates" {
    var x: [64]f64 = undefined;
    for (&x, 0..) |*v, i| v.* = @sin(@as(f64, @floatFromInt(i)) * 0.3);
    for (0..64) |i| {
        const got = read(&x, null, x.len, @floatFromInt(i), 1);
        try std.testing.expectEqual(@as(f32, @floatCast(x[i])), got[0]);
    }
    // A slow sine between samples, away from the edges.
    const mid = read(&x, null, x.len, 30.5, 1)[0];
    try std.testing.expectApproxEqAbs(@sin(30.5 * 0.3), mid, 2e-3);
    try std.testing.expectEqual(@as(f32, 0), read(&x, null, x.len, -20, 1)[0]);
}

test "reader: reading fast lowers the cutoff" {
    // Nyquist-rate alternation read at 2×: filtered nearly away.
    var x: [256]f64 = undefined;
    for (&x, 0..) |*v, i| v.* = if (i % 2 == 0) 1 else -1;
    try std.testing.expect(@abs(read(&x, null, x.len, 128.25, 2)[0]) < 0.05);
    try std.testing.expect(@abs(read(&x, null, x.len, 128, 1)[0] - 1) < 1e-6);
}
