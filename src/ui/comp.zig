//! Chord suggestions for the piano roll. The lowest guide is a possible
//! bass, not a required root. Rank harmonies first, then choose inversions.
const std = @import("std");

pub const Voicing = struct {
    pitches: [4]u8 = @splat(0),
    count: usize = 0,

    pub fn mask(self: Voicing) u128 {
        var result: u128 = 0;
        for (self.pitches[0..self.count]) |p| result |= @as(u128, 1) << @intCast(p);
        return result;
    }
};

pub fn bit(p: u8) u12 {
    return @as(u12, 1) << @intCast(p % 12);
}

pub const Guide = struct {
    classes: u12 = 0,
    low: u8 = 127,
    high: u8 = 0,
    previous: u128 = 0,
    scale: u12 = 0xfff,

    pub fn add(self: *Guide, pitch: u8) void {
        self.classes |= bit(pitch);
        self.low = @min(self.low, pitch);
        self.high = @max(self.high, pitch);
    }
};

const Quality = struct { name: []const u8, steps: []const u8, cost: i32 };
const qualities = [_]Quality{
    .{ .name = "maj7", .steps = &.{ 0, 4, 7, 11 }, .cost = 0 },
    .{ .name = "m7", .steps = &.{ 0, 3, 7, 10 }, .cost = 0 },
    .{ .name = "7", .steps = &.{ 0, 4, 7, 10 }, .cost = 2 },
    .{ .name = "add9", .steps = &.{ 0, 4, 7, 14 }, .cost = 3 },
    .{ .name = "m9", .steps = &.{ 0, 3, 7, 10, 14 }, .cost = 3 },
    .{ .name = "maj9", .steps = &.{ 0, 4, 7, 11, 14 }, .cost = 4 },
    .{ .name = "9", .steps = &.{ 0, 4, 7, 10, 14 }, .cost = 5 },
    .{ .name = "6/9", .steps = &.{ 0, 4, 7, 9, 14 }, .cost = 4 },
    .{ .name = "", .steps = &.{ 0, 4, 7 }, .cost = 4 },
    .{ .name = "m", .steps = &.{ 0, 3, 7 }, .cost = 4 },
    .{ .name = "sus4", .steps = &.{ 0, 5, 7 }, .cost = 5 },
    .{ .name = "sus2", .steps = &.{ 0, 2, 7 }, .cost = 5 },
    .{ .name = "m7b5", .steps = &.{ 0, 3, 6, 10 }, .cost = 5 },
};

pub const Choice = struct {
    root: u8,
    quality: usize,
    cost: i32,

    pub fn label(self: Choice, buf: []u8, bass: u8) []const u8 {
        const names = [_][]const u8{ "C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B" };
        const inversion = bass % 12 != self.root;
        return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{ names[self.root], qualities[self.quality].name, if (inversion) "/" else "", if (inversion) names[bass % 12] else "" }) catch "";
    }

    pub fn voice(self: Choice, g: Guide, center: u8) Voicing {
        var pcs: u12 = 0;
        const steps = qualities[self.quality].steps;
        for (steps) |step| pcs |= bit(self.root + step);
        // A fifth voice is supplied by the bass, or omit the fifth.
        if (steps.len > 4) pcs &= ~(if (pcs & bit(g.low) != 0) bit(g.low) else bit(self.root + 7));
        const count = @popCount(pcs);
        var best = Voicing{};
        var best_cost: i32 = std.math.maxInt(i32);
        var bottom: u8 = @max(12, center -| 19);
        while (bottom <= @min(119, center + 12)) : (bottom += 1) {
            if (pcs & bit(bottom) == 0) continue;
            var v = Voicing{};
            var cost: i32 = 0;
            var p = bottom;
            while (v.count < count and p <= 119) : (p += 1) {
                if (pcs & bit(p) == 0) continue;
                if (v.count > 0 and p - v.pitches[v.count - 1] == 1) cost += 6;
                v.pitches[v.count] = p;
                v.count += 1;
                if (g.low < g.high and (p <= g.low or p >= g.high)) cost += 6;
                if (g.previous != 0) {
                    var dist: i32 = 6;
                    var prev = g.previous;
                    while (prev != 0) : (prev &= prev - 1) {
                        const q: i32 = @intCast(@ctz(prev));
                        dist = @min(dist, @abs(@as(i32, p) - q));
                    }
                    cost += dist;
                }
            }
            if (v.count != count) continue;
            cost += @intCast(@abs(@as(i32, bottom) + v.pitches[v.count - 1] - 2 * @as(i32, center)));
            if (cost < best_cost) {
                best = v;
                best_cost = cost;
            }
        }
        return best;
    }
};

pub const alternatives = 8;
pub fn suggest(g: Guide, index: usize) Choice {
    var best: [alternatives]Choice = @splat(.{ .root = 0, .quality = 0, .cost = std.math.maxInt(i32) });
    for (0..12) |r| {
        const root: u8 = @intCast(r);
        for (qualities, 0..) |q, i| {
            var pcs: u12 = 0;
            for (q.steps) |step| pcs |= bit(root + step);
            var cost = q.cost;
            cost += 80 * @as(i32, @popCount(g.classes & ~pcs));
            cost += 16 * @as(i32, @popCount(pcs & ~g.scale));
            if (root != g.low % 12) cost += 5;
            if (pcs & bit(g.low) == 0) cost += 24;
            for (&best, 0..) |choice, j| {
                if (cost >= choice.cost) continue;
                var k: usize = best.len - 1;
                while (k > j) : (k -= 1) best[k] = best[k - 1];
                best[j] = .{ .root = root, .quality = i, .cost = cost };
                break;
            }
        }
    }
    return best[index % alternatives];
}

test "COMP fits bass and melody, offers inversions and stays in range" {
    var g = Guide{ .scale = 0b101010110101 };
    g.add(36);
    g.add(76);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Cmaj7", suggest(g, 0).label(&buf, g.low));
    var inversion = false;
    for (0..alternatives) |i| {
        const choice = suggest(g, i);
        if (choice.root != 0) inversion = true;
        for ([_]u8{ 12, 60, 119 }) |center| {
            const v = choice.voice(g, center);
            try std.testing.expect(v.count >= 3 and v.count <= 4);
            var pcs = bit(g.low);
            for (v.pitches[0..v.count]) |p| {
                try std.testing.expect(p >= 12 and p <= 119);
                pcs |= bit(p);
            }
            try std.testing.expect(pcs & g.classes == g.classes);
        }
    }
    try std.testing.expect(inversion);
}
