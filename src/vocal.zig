//! Source-time vocal gains. Analysis stays on the pitch worker.
const std = @import("std");
const pitch = @import("pitch.zig");

pub const Settings = struct {
    on: bool = false,
    amount: u8 = 50,
    limit: u8 = 6,
};

pub const Frame = struct {
    db: f32 = 0,
    room: f32 = 0,

    fn correction(f: Frame, settings: Settings) f32 {
        const cap: f32 = @floatFromInt(settings.limit);
        return std.math.clamp(f.db * @as(f32, @floatFromInt(settings.amount)) * 0.01, -cap, @min(f.room, cap));
    }
};

pub fn gain(curve: []const Frame, sec: f64, settings: Settings) f32 {
    const x = sec / pitch.HOP_SEC;
    if (x < 0 or x >= @as(f64, @floatFromInt(curve.len))) return 1;
    const k: usize = @intFromFloat(x);
    const a = curve[k].correction(settings);
    const b = curve[@min(k + 1, curve.len - 1)].correction(settings);
    return @exp2((a + (b - a) * @as(f32, @floatCast(x - @floor(x)))) / 6.0206);
}

const Body = struct {
    start: usize,
    end: usize,
    db: f32,
};

pub fn analyze(alloc: std.mem.Allocator, tr: *const pitch.Track, l: []const f64, r: ?[]const f64, rate: f64) ![]Frame {
    if (tr.len() == 0) return &.{};
    var notes = try pitch.notes(alloc, tr, null, null, false);
    defer notes.deinit(alloc);
    const bodies = try alloc.alloc(Body, notes.notes.len);
    defer alloc.free(bodies);
    var count: usize = 0;
    var total: f32 = 0;
    for (notes.notes) |note| {
        const start: usize = @intFromFloat(@round(note.sec / pitch.HOP_SEC));
        const end: usize = @intFromFloat(@round(note.end / pitch.HOP_SEC));
        // Ignore tails and consonants when measuring the note's vowel.
        var peak: f32 = 0;
        for (start..end) |k| if (tr.f0[k] > 0) {
            peak = @max(peak, tr.rms[k]);
        };
        var power: f32 = 0;
        var n: usize = 0;
        for (start..end) |k| {
            const v = tr.rms[k];
            if (tr.f0[k] == 0 or v < @max(0.00316, peak * 0.25)) continue;
            power += v * v;
            n += 1;
        }
        if (n < 4) continue;
        const db = 10 * std.math.log10(power / @as(f32, @floatFromInt(n)));
        bodies[count] = .{ .start = start, .end = end, .db = db };
        total += db;
        count += 1;
    }
    if (count == 0) return &.{};
    const mean = total / @as(f32, @floatFromInt(count));
    const raw = try alloc.alloc(f32, tr.len());
    defer alloc.free(raw);
    @memset(raw, 0);
    for (bodies[0..count], 0..) |body, i| {
        var sum = body.db;
        var n: f32 = 1;
        for (bodies[i -| 4..@min(count, i + 5)], i -| 4..) |other, j| {
            if (i == j or other.start > body.end + 200 or body.start > other.end + 200) continue;
            sum += other.db;
            n += 1;
        }
        const target = 0.6 * sum / n + 0.4 * mean;
        for (body.start..body.end) |k| {
            if (tr.f0[k] > 0 and tr.rms[k] >= 0.00316) raw[k] = target - body.db;
        }
    }
    const curve = try alloc.alloc(Frame, tr.len());
    // Symmetric triangular ramps across boundaries. Both channels share
    // headroom over the whole transition, including adjacent samples.
    for (curve, 0..) |*f, k| {
        const lo = k -| 4;
        const hi = @min(curve.len, k + 5);
        var db: f32 = 0;
        for (lo..hi) |j| db += raw[j] * @as(f32, @floatFromInt(5 - (@max(k, j) - @min(k, j))));
        const a = @min(l.len, @as(usize, @intFromFloat(@as(f64, @floatFromInt(lo)) * pitch.HOP_SEC * rate)));
        const b = if (hi == curve.len) l.len else @min(l.len, @as(usize, @intFromFloat(@as(f64, @floatFromInt(hi)) * pitch.HOP_SEC * rate)));
        var peak: f64 = 0.001;
        for (a..b) |j| peak = @max(peak, @abs(l[j]), if (r) |rr| @abs(rr[j]) else 0);
        f.* = .{ .db = db / 25, .room = @floatCast(@max(0, -1 - 20 * std.math.log10(peak))) };
    }
    return curve;
}

test "vocal leveling lifts soft notes, ducks loud notes and leaves breaths alone" {
    var hz: [150]f32 = @splat(0);
    var rms: [150]f32 = @splat(0.01);
    @memset(hz[0..50], 220);
    @memset(hz[100..], 330);
    @memset(rms[0..50], 0.02);
    @memset(rms[100..], 0.2);
    const samples: [1500]f64 = @splat(0.2);
    const a = std.testing.allocator;
    const curve = try analyze(a, &.{ .f0 = &hz, .rms = &rms }, &samples, null, 1000);
    defer a.free(curve);
    try std.testing.expect(gain(curve, 0.2, .{ .on = true }) > 1.5);
    try std.testing.expectEqual(@as(f32, 1), gain(curve, 0.75, .{ .on = true }));
    try std.testing.expect(gain(curve, 1.25, .{ .on = true }) < 0.7);
    try std.testing.expectEqual(@as(f32, 1), gain(curve, 0.2, .{ .on = true, .amount = 0 }));
    try std.testing.expect(gain(curve, 0.2, .{ .on = true, .amount = 100 }) < 2);
}
