//! Tune (docs/30 §Tune): a voice put in key. What the audio thread needs
//! from a source's pitch track — each frame's pitch, its held pitch and
//! the pitch marks (one per period, each on the point of the cycle the
//! last one was on) — made once on the worker, and the correction at any
//! frame, computed from them with no state, so a seek or a loop costs
//! nothing.

const std = @import("std");
const pitch = @import("pitch.zig");

pub const Scale = enum(u8) {
    chromatic,
    major,
    minor,
    harmonic,
    dorian,
    mixolydian,
    penta_major,
    penta_minor,
    blues,

    /// Its pitch classes from the key, as bits.
    pub fn mask(s: Scale) u12 {
        const steps: []const u4 = switch (s) {
            .chromatic => &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
            .major => &.{ 0, 2, 4, 5, 7, 9, 11 },
            .minor => &.{ 0, 2, 3, 5, 7, 8, 10 },
            .harmonic => &.{ 0, 2, 3, 5, 7, 8, 11 },
            .dorian => &.{ 0, 2, 3, 5, 7, 9, 10 },
            .mixolydian => &.{ 0, 2, 4, 5, 7, 9, 10 },
            .penta_major => &.{ 0, 2, 4, 7, 9 },
            .penta_minor => &.{ 0, 3, 5, 7, 10 },
            .blues => &.{ 0, 3, 5, 6, 7, 10 },
        };
        var m: u12 = 0;
        for (steps) |st| m |= @as(u12, 1) << st;
        return m;
    }

    pub fn label(s: Scale) []const u8 {
        return switch (s) {
            .chromatic => "CHROM",
            .major => "MAJOR",
            .minor => "MINOR",
            .harmonic => "HARM",
            .dorian => "DOR",
            .mixolydian => "MIXO",
            .penta_major => "PENT+",
            .penta_minor => "PENT-",
            .blues => "BLUES",
        };
    }
};

pub const KEYS = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };

/// A clip's tune (saved with it).
pub const Settings = struct {
    on: bool = false,
    /// Pitch class of the key, C = 0.
    key: u8 = 0,
    scale: Scale = .chromatic,
    /// How long a correction takes (0: at once, the effect).
    speed_ms: u16 = 20,
    /// How much of the singer's own movement is kept (0..100).
    humanize: u8 = 0,
    /// Formant shift in semitones (±MAX_FORMANT); the pitch stays.
    formant: i8 = 0,

    /// The formant shift as a frequency ratio.
    pub fn formantRatio(self: Settings) f64 {
        return std.math.pow(f64, 2, @as(f64, @floatFromInt(self.formant)) / 12);
    }
};

pub const MAX_SPEED_MS = 400;
pub const MAX_FORMANT = 12;

/// A source's pitch as the audio thread reads it: per 10 ms frame its
/// MIDI pitch and held pitch (0: unvoiced), and the pitch marks in
/// source samples, increasing. Read-only once made.
pub const Tuning = struct {
    regions: pitch.Notes = .{},
    midi: []f32 = &.{},
    held: []f32 = &.{},
    levels: []@import("vocal.zig").Frame = &.{},
    marks: []f64 = &.{},

    pub fn deinit(self: *Tuning, alloc: std.mem.Allocator) void {
        self.regions.deinit(alloc);
        alloc.free(self.midi);
        alloc.free(self.held);
        alloc.free(self.levels);
        alloc.free(self.marks);
        self.* = .{};
    }
};

/// Frames under this level don't count as sung (−50 dBFS).
const GATE: f32 = 0.00316;

pub fn prepare(alloc: std.mem.Allocator, tr: *const pitch.Track, l: []const f64, r: ?[]const f64, rate: f64) !Tuning {
    const n = tr.len();
    var t = Tuning{};
    errdefer t.deinit(alloc);
    t.midi = try alloc.alloc(f32, n);
    t.held = try alloc.alloc(f32, n);
    for (t.midi, 0..) |*m, k| m.* = if (tr.f0[k] > 0 and tr.rms[k] >= GATE) @floatCast(69 + 12 * std.math.log2(@as(f64, tr.f0[k]) / 440)) else 0;
    // The held pitch: a median over five frames, voiced ones only.
    for (t.held, 0..) |*h, k| {
        if (t.midi[k] == 0) {
            h.* = 0;
            continue;
        }
        var w: [5]f32 = undefined;
        var c: usize = 0;
        for ((k -| 2)..@min(n, k + 3)) |j| if (t.midi[j] != 0) {
            w[c] = t.midi[j];
            c += 1;
        };
        std.mem.sort(f32, w[0..c], {}, std.sort.asc(f32));
        h.* = w[c / 2];
    }
    t.marks = try marks(alloc, tr, t.midi, l, r, rate);
    return t;
}

fn mid(l: []const f64, r: ?[]const f64, i: usize) f64 {
    return if (r) |rr| (l[i] + rr[i]) * 0.5 else l[i];
}

/// One mark per period through each voiced run: the first on the run's
/// highest peak in its first period, each next within a quarter period of
/// where the last one's period puts it, where the waveform best matches the
/// period just marked. A voice often has two peaks of about the same height
/// a cycle; marking the highest one flips between them, and grains a few
/// percent of a period off put the upper harmonics out of phase from one
/// grain to the next (heard as grit). Matching keeps each mark on the same
/// point of the cycle.
fn marks(alloc: std.mem.Allocator, tr: *const pitch.Track, midi: []const f32, l: []const f64, r: ?[]const f64, rate: f64) ![]f64 {
    var out: std.ArrayList(f64) = .empty;
    errdefer out.deinit(alloc);
    const per_frame = pitch.HOP_SEC * rate;
    const len = l.len;
    const Peak = struct {
        fn at(ll: []const f64, rr: ?[]const f64, a: usize, b: usize) usize {
            var best = a;
            var v = -std.math.inf(f64);
            for (a..b) |i| {
                const x = mid(ll, rr, i);
                if (x > v) {
                    v = x;
                    best = i;
                }
            }
            return best;
        }
    };
    const Match = struct {
        /// The period starting half a period before `c`, against the one
        /// around `p`: their correlation over the candidate's norm.
        fn score(ll: []const f64, rr: ?[]const f64, p: usize, c: usize, n: usize) f64 {
            const h = n / 2;
            var d: f64 = 0;
            var e: f64 = 0;
            for (0..n) |j| {
                const x = mid(ll, rr, c - h + j);
                d += mid(ll, rr, p - h + j) * x;
                e += x * x;
            }
            return d / @sqrt(e + 1e-30);
        }

        /// The best match in [a, b), and its offset between samples from a
        /// parabola through its neighbours' scores. Null near the file's
        /// edges, where a whole period can't be read either side.
        fn at(ll: []const f64, rr: ?[]const f64, p: usize, a: usize, b: usize, n: usize) ?struct { i: usize, frac: f64 } {
            const h = n / 2;
            if (n < 4 or p < h or a < h + 1 or b + n - h + 1 >= ll.len) return null;
            // Every fourth candidate, then each one around the three best.
            // A voice's low harmonics make the match broad, but a strong
            // formant adds lobes a few samples apart, and the coarse pass
            // can land on a neighbouring lobe; the true one is among the
            // three, at well under half the cost of trying every candidate.
            const Cand = struct { c: usize, s: f64 };
            var top: [3]Cand = @splat(.{ .c = a, .s = -std.math.inf(f64) });
            var c = a;
            while (c < b) : (c += 4) {
                var cur = Cand{ .c = c, .s = score(ll, rr, p, c, n) };
                for (&top) |*t| if (cur.s > t.s) std.mem.swap(Cand, t, &cur);
            }
            var best = top[0].c;
            var v = top[0].s;
            for (top) |t| {
                if (t.s == -std.math.inf(f64)) continue;
                for (@max(a, t.c -| 3)..@min(b, t.c + 4)) |f| {
                    if (f == t.c) continue;
                    const s = score(ll, rr, p, f, n);
                    if (s > v) {
                        v = s;
                        best = f;
                    }
                }
            }
            const sm = score(ll, rr, p, best - 1, n);
            const sp = score(ll, rr, p, best + 1, n);
            const den = sm - 2 * v + sp;
            const frac = if (den < 0) std.math.clamp(0.5 * (sm - sp) / den, -0.5, 0.5) else 0;
            return .{ .i = best, .frac = frac };
        }
    };
    var k: usize = 0;
    while (k < midi.len) {
        if (midi[k] == 0) {
            k += 1;
            continue;
        }
        const start: usize = @intFromFloat(@as(f64, @floatFromInt(k)) * per_frame);
        if (start >= len) break;
        var period = rate / tr.f0[k];
        var p = Peak.at(l, r, start, @min(len, start + @as(usize, @intFromFloat(@ceil(period)))));
        // Where a matched mark falls between samples (null: a peak's).
        var frac: ?f64 = null;
        while (true) {
            var at: f64 = @floatFromInt(p);
            if (frac) |f| {
                at += f;
            } else if (p > 0 and p + 1 < len) {
                // On the peak between samples: a parabola through it.
                const a0 = mid(l, r, p - 1);
                const b0 = mid(l, r, p);
                const c0 = mid(l, r, p + 1);
                const den = a0 - 2 * b0 + c0;
                if (den < 0) at += std.math.clamp(0.5 * (a0 - c0) / den, -0.5, 0.5);
            }
            try out.append(alloc, at);
            const pred = @as(f64, @floatFromInt(p)) + period;
            const fk: usize = @intFromFloat(pred / per_frame);
            if (fk >= midi.len or midi[fk] == 0) {
                k = fk + 1;
                break;
            }
            period = rate / tr.f0[fk];
            const q = period / 4;
            const a: usize = @intFromFloat(@max(@as(f64, @floatFromInt(p + 1)), pred - q));
            // The file ends inside the next period: no mark there.
            if (pred + q + 1 >= @as(f64, @floatFromInt(len))) {
                k = midi.len;
                break;
            }
            const b: usize = @as(usize, @intFromFloat(pred + q)) + 1;
            if (a >= b) {
                k = fk + 1;
                break;
            }
            if (Match.at(l, r, p, a, b, @intFromFloat(@round(period)))) |m| {
                // The match lines up with the period around sample p, and
                // this mark sits (at - p) from it. Carried, so the marks
                // don't drift by the dropped fraction a period: a 218.3
                // sample period rounded to 218 each time put a tuned tone
                // 2 cents flat.
                const next = @as(f64, @floatFromInt(m.i)) + m.frac + (at - @as(f64, @floatFromInt(p)));
                const whole = @round(next);
                p = @intFromFloat(@max(0, whole));
                frac = next - whole;
            } else {
                p = Peak.at(l, r, a, b);
                frac = null;
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The nearest pitch of the scale to `m` (MIDI, fractional).
pub fn snap(m: f32, key: u8, scale_mask: u12) f32 {
    var best: f32 = m;
    var dist: f32 = std.math.inf(f32);
    const base = @floor(m);
    var d: i32 = -6;
    while (d <= 6) : (d += 1) {
        const p = base + @as(f32, @floatFromInt(d));
        const pc: u4 = @intCast(@mod(@as(i32, @intFromFloat(p)) - @as(i32, key), 12));
        if (scale_mask & (@as(u12, 1) << pc) == 0) continue;
        const e = @abs(p - m);
        if (e < dist) {
            dist = e;
            best = p;
        }
    }
    return best;
}

/// What frame `k` is moved by, in semitones: each sung frame's distance
/// from the scale note its held pitch is nearest, smoothed over the last
/// SPEED (an exponential look back, sung frames only), and with HUMANIZE
/// mixed toward the same over 300 ms of this note only, which keeps
/// vibrato and slides and moves only where the note sits.
pub fn correction(t: *const Tuning, k: usize, set: Settings) f32 {
    if (k >= t.midi.len or t.midi[k] == 0) return 0;
    const mask = set.scale.mask();
    const fast = smooth(t, k, @as(f32, @floatFromInt(@min(set.speed_ms, MAX_SPEED_MS))) / 10, set.key, mask, false);
    if (set.humanize == 0) return fast;
    const h = @as(f32, @floatFromInt(@min(set.humanize, 100))) / 100;
    return (1 - h) * fast + h * smooth(t, k, 30, set.key, mask, true);
}

/// `one_note`: look back only while the frames go to the same note.
fn smooth(t: *const Tuning, k: usize, tau: f32, key: u8, mask: u12, one_note: bool) f32 {
    const off = struct {
        fn at(tt: *const Tuning, j: usize, ky: u8, mk: u12) f32 {
            return snap(tt.held[j], ky, mk) - tt.midi[j];
        }
    }.at;
    if (tau < 0.5) return off(t, k, key, mask);
    const target = snap(t.held[k], key, mask);
    const reach: usize = @intFromFloat(@ceil(tau * 3));
    var sum: f32 = 0;
    var wsum: f32 = 0;
    var j = k + 1;
    while (j > 0 and k + 1 - j <= reach) {
        j -= 1;
        if (t.midi[j] == 0) {
            // A breath ends the look back: a new phrase starts in tune.
            break;
        }
        if (one_note and snap(t.held[j], key, mask) != target) break;
        const w = @exp(-@as(f32, @floatFromInt(k - j)) / tau);
        sum += w * off(t, j, key, mask);
        wsum += w;
    }
    return if (wsum > 0) sum / wsum else 0;
}

/// The key a take is sung in, from how long each pitch class is held
/// (docs/30 §Tune).
pub fn detectKey(t: *const Tuning) struct { key: u8, scale: Scale } {
    var hist: [12]f32 = @splat(0);
    for (t.held) |h| if (h != 0) {
        hist[@intCast(@mod(@as(i32, @intFromFloat(@round(h))), 12))] += 1;
    };
    const k = keyOf(hist);
    return .{ .key = k.key, .scale = k.scale };
}

/// The key of a pitch-class profile, C first: the best correlation with
/// the Krumhansl–Kessler major and minor profiles over the twelve roots.
pub fn keyOf(hist: [12]f32) struct { key: u8, scale: Scale } {
    const major = [12]f32{ 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 };
    const minor = [12]f32{ 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 };
    var best: struct { key: u8, scale: Scale } = .{ .key = 0, .scale = .chromatic };
    var best_r: f32 = -2;
    for (0..12) |key| for ([_]Scale{ .major, .minor }) |sc| {
        const prof = if (sc == .major) major else minor;
        var mx: f32 = 0;
        var my: f32 = 0;
        for (0..12) |i| {
            mx += hist[(i + key) % 12];
            my += prof[i];
        }
        mx /= 12;
        my /= 12;
        var sxy: f32 = 0;
        var sxx: f32 = 0;
        var syy: f32 = 0;
        for (0..12) |i| {
            const x = hist[(i + key) % 12] - mx;
            const y = prof[i] - my;
            sxy += x * y;
            sxx += x * x;
            syy += y * y;
        }
        if (sxx == 0) continue;
        const rr = sxy / @sqrt(sxx * syy);
        if (rr > best_r) {
            best_r = rr;
            best = .{ .key = @intCast(key), .scale = sc };
        }
    };
    return .{ .key = best.key, .scale = best.scale };
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn fake(alloc: std.mem.Allocator, ms: []const f32) !Tuning {
    const midi = try alloc.dupe(f32, ms);
    return .{ .midi = midi, .held = try alloc.dupe(f32, ms), .marks = try alloc.alloc(f64, 0) };
}

test "snap: to the nearest note of the scale" {
    const maj = Scale.major.mask();
    try testing.expectEqual(@as(f32, 60), snap(60.3, 0, maj));
    try testing.expectEqual(@as(f32, 62), snap(61.6, 0, maj));
    // C#, between C and D in C major: whichever is nearer.
    try testing.expectEqual(@as(f32, 62), snap(61.2, 0, maj));
    // A minor's G#, in harmonic minor.
    try testing.expectEqual(@as(f32, 68), snap(67.8, 9, Scale.harmonic.mask()));
    try testing.expectEqual(@as(f32, 61), snap(61.4, 0, Scale.chromatic.mask()));
}

test "correction: hard at speed 0, gradual at a slower one, none in a breath" {
    const alloc = testing.allocator;
    var ms: [40]f32 = undefined;
    for (&ms, 0..) |*m, k| m.* = if (k < 5) 0 else 60.4;
    var t = try fake(alloc, &ms);
    defer t.deinit(alloc);
    try testing.expectEqual(@as(f32, 0), correction(&t, 2, .{ .speed_ms = 0 }));
    try testing.expectApproxEqAbs(@as(f32, -0.4), correction(&t, 10, .{ .speed_ms = 0 }), 1e-5);
    // A steady offset is corrected at any speed: the look back stops at
    // the breath before the note.
    try testing.expectApproxEqAbs(@as(f32, -0.4), correction(&t, 30, .{ .speed_ms = 200 }), 1e-5);
}

test "correction: humanize keeps vibrato, fixes where the note sits" {
    const alloc = testing.allocator;
    var ms: [200]f32 = undefined;
    var held: [200]f32 = undefined;
    for (&ms, &held, 0..) |*m, *h, k| {
        m.* = 60.3 + 0.4 * @sin(2 * std.math.pi * 5.5 * @as(f32, @floatFromInt(k)) * 0.01);
        h.* = 60.3;
    }
    var t = try fake(alloc, &ms);
    defer t.deinit(alloc);
    @memcpy(t.held, &held);
    var hard_dev: f32 = 0;
    var human_dev: f32 = 0;
    for (100..200) |k| {
        hard_dev = @max(hard_dev, @abs(ms[k] + correction(&t, k, .{ .speed_ms = 0 }) - 60));
        human_dev = @max(human_dev, @abs(ms[k] + correction(&t, k, .{ .speed_ms = 0, .humanize = 100 }) - 60));
    }
    try testing.expect(hard_dev < 1e-4);
    // The vibrato stays (±0.4 less what the 300 ms look back catches), centered on C.
    try testing.expect(human_dev > 0.3 and human_dev < 0.5);
}

test "detectKey: a line in A minor" {
    const alloc = testing.allocator;
    const line = [_]f32{ 69, 72, 76, 74, 72, 71, 69, 64, 69, 76, 77, 76, 74, 72, 71, 69 };
    var ms: [line.len * 10]f32 = undefined;
    for (&ms, 0..) |*m, k| m.* = line[k / 10];
    var t = try fake(alloc, &ms);
    defer t.deinit(alloc);
    const k = detectKey(&t);
    try testing.expectEqual(@as(u8, 9), k.key);
    try testing.expectEqual(Scale.minor, k.scale);
}

test "marks: one a period, on the peaks" {
    const alloc = testing.allocator;
    const sr: f64 = 48_000;
    const x = try alloc.alloc(f64, @intFromFloat(sr * 0.5));
    defer alloc.free(x);
    for (x, 0..) |*v, i| {
        const ph = @as(f64, @floatFromInt(i)) * 200 / sr;
        v.* = 0.3 * (@sin(2 * std.math.pi * ph) + 0.5 * @sin(4 * std.math.pi * ph + 1));
    }
    var tr = try pitch.track(alloc, x, null, sr, .voice);
    defer tr.deinit(alloc);
    var t = try prepare(alloc, &tr, x, null, sr);
    defer t.deinit(alloc);
    try testing.expect(t.marks.len > 80);
    for (t.marks[1..], t.marks[0 .. t.marks.len - 1]) |b, a| try testing.expectApproxEqAbs(@as(f64, 240), b - a, 2);
}

test "marks: no drift on a period between samples, no flips between near-equal peaks" {
    const alloc = testing.allocator;
    const sr: f64 = 48_000;
    const x = try alloc.alloc(f64, @intFromFloat(sr * 2));
    defer alloc.free(x);
    // 218.3 samples a period, with a formant's ripple locked to the pulse
    // (two neighbouring harmonics) whose balance sways, so the highest
    // ripple on the crest moves now and then, as a voice's does. Peak
    // marks jump with it.
    const f0 = sr / 218.3;
    for (x, 0..) |*v, i| {
        const t = @as(f64, @floatFromInt(i)) / sr;
        const ph = 2 * std.math.pi * f0 * t;
        const sway = 0.8 * @sin(2 * std.math.pi * 3 * t);
        v.* = 0.3 * (@sin(ph) + 0.3 * (1 + sway) * @sin(8 * ph) + 0.3 * (1 - sway) * @sin(9 * ph));
    }
    var tr = try pitch.track(alloc, x, null, sr, .voice);
    defer tr.deinit(alloc);
    var t = try prepare(alloc, &tr, x, null, sr);
    defer t.deinit(alloc);
    try testing.expect(t.marks.len > 300);
    // Each a period apart, and on average exactly one.
    for (t.marks[1..], t.marks[0 .. t.marks.len - 1]) |b, a| try testing.expectApproxEqAbs(@as(f64, 218.3), b - a, 1);
    const mean = (t.marks[t.marks.len - 1] - t.marks[0]) / @as(f64, @floatFromInt(t.marks.len - 1));
    try testing.expectApproxEqAbs(@as(f64, 218.3), mean, 0.02);
    // And on the same point of the cycle all the way: chained matches
    // don't wander off the pulse the run started on.
    var worst: f64 = 0;
    for (t.marks) |m| {
        var off = @mod(m - t.marks[0], 218.3);
        if (off > 109.15) off -= 218.3;
        worst = @max(worst, @abs(off));
    }
    try testing.expect(worst < 1);
}

test "marks: a formant stronger than the fundamental doesn't pull them a lobe off" {
    const alloc = testing.allocator;
    const sr: f64 = 48_000;
    const x = try alloc.alloc(f64, @intFromFloat(sr * 1));
    defer alloc.free(x);
    // A bright vowel, 218.3 samples a period: F2 near 2.4 kHz (lobes about
    // 20 samples apart) carrying more than the fundamental.
    const Formants = struct { fund: f64, h: [2]f64, a: [2]f64 };
    for ([_]Formants{
        .{ .fund = 0.6, .h = .{ 11, 12 }, .a = .{ 0.8, 0.7 } },
    }) |fm| {
        const f0 = sr / 218.3;
        for (x, 0..) |*v, i| {
            const ph = 2 * std.math.pi * f0 * @as(f64, @floatFromInt(i)) / sr;
            v.* = 0.2 * (fm.fund * @sin(ph) + 0.3 * @sin(2 * ph + 0.5) + fm.a[0] * @sin(fm.h[0] * ph + 0.3) + fm.a[1] * @sin(fm.h[1] * ph + 1.1));
        }
        var tr = try pitch.track(alloc, x, null, sr, .voice);
        defer tr.deinit(alloc);
        var t = try prepare(alloc, &tr, x, null, sr);
        defer t.deinit(alloc);
        try testing.expect(t.marks.len > 150);
        for (t.marks) |m| {
            var off = @mod(m - t.marks[0], 218.3);
            if (off > 109.15) off -= 218.3;
            try testing.expect(@abs(off) < 1);
        }
    }
}

/// Sparse per-clip edits on the source's 10 ms pitch clock. Pitch 0 follows Tune.
pub const Edit = struct {
    start: u32,
    end: u32,
    target: u8 = 0,
    db: i8 = 0,
    pub fn fromNote(n: pitch.Note) Edit {
        return .{ .start = @intFromFloat(@round(n.sec / pitch.HOP_SEC)), .end = @intFromFloat(@round(n.end / pitch.HOP_SEC)) };
    }
};
pub fn lowerBound(edits: []const Edit, k: usize) usize {
    var a: usize = 0;
    var b = edits.len;
    while (a < b) {
        const pivot = (a + b) / 2;
        if (edits[pivot].end <= k) a = pivot + 1 else b = pivot;
    }
    return a;
}
pub fn editAt(edits: []const Edit, k: usize) ?Edit {
    const i = lowerBound(edits, k);
    return if (i < edits.len and edits[i].start <= k) edits[i] else null;
}
pub fn put(alloc: std.mem.Allocator, edits: *std.ArrayList(Edit), e: Edit) !void {
    if (e.end <= e.start) return;
    const i = lowerBound(edits.items, e.start);
    if (i < edits.items.len and edits.items[i].start < e.end) {
        if (edits.items[i].start != e.start or edits.items[i].end != e.end) return;
        if (e.target == 0 and e.db == 0) {
            _ = edits.orderedRemove(i);
        } else edits.items[i] = e;
    } else if (e.db != 0 or e.target != 0) try edits.insert(alloc, i, e);
}
pub fn editedCorrection(t: *const Tuning, k: usize, set: Settings, edits: []const Edit) f32 {
    if (k >= t.midi.len or t.midi[k] == 0) return 0;
    if (editAt(edits, k)) |e| if (e.target != 0) {
        const off = @as(f32, @floatFromInt(e.target)) - t.midi[k];
        return off;
    };
    return correction(t, k, set);
}
pub fn editGain(edits: []const Edit, sec: f64) f32 {
    if (edits.len == 0 or sec < 0) return 1;
    const x = sec / pitch.HOP_SEC;
    const e = editAt(edits, @intFromFloat(x)) orelse return 1;
    if (e.db == 0) return 1;
    const fade = @min(1.0, 2 * (x - @as(f64, @floatFromInt(e.start))), 2 * (@as(f64, @floatFromInt(e.end)) - x));
    return @exp2(@as(f32, @floatCast(fade)) * @as(f32, @floatFromInt(e.db)) / 6.0206);
}

test "audio roll: sparse edits, boundaries, reset and gain ramps" {
    const a = std.testing.allocator;
    var list: std.ArrayList(Edit) = .empty;
    defer list.deinit(a);
    try put(a, &list, .{ .start = 20, .end = 30, .target = 65 });
    try put(a, &list, .{ .start = 0, .end = 20, .db = 6, .target = 60 });
    try std.testing.expectEqual(@as(u8, 65), editAt(list.items, 20).?.target);
    try std.testing.expect(editAt(list.items, 30) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 1.995), editGain(list.items, 0.1), 0.002);
    try std.testing.expectEqual(@as(f32, 1), editGain(list.items, 0));
    var hz = [_]f32{ 58.5, 0 };
    const t = Tuning{ .midi = &hz, .held = &hz };
    try std.testing.expectEqual(@as(f32, 1.5), editedCorrection(&t, 0, .{}, list.items));
    try std.testing.expectEqual(@as(f32, 0), editedCorrection(&t, 1, .{}, list.items));
    try put(a, &list, .{ .start = 0, .end = 20 });
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
}
