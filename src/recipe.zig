//! A bounce you can thaw (docs/27 §Provenance). A bounced clip keeps the
//! ids of the clips it was rendered from, how (tap, tail), and a
//! fingerprint of everything the render heard: each source track's
//! instrument, settings, inserts and lanes (fader, pan and sends when the
//! tap printed them), the code its machines run, the source clips
//! themselves, the buses +SENDS printed, and the tempo. Renders are
//! deterministic, so a matching fingerprint means a re-bounce would make
//! the same clip; a changed one marks the clip stale.

const routing = @import("routing.zig");
const std = @import("std");
const clip_mod = @import("clip.zig");
const track_mod = @import("track.zig");
const transport_mod = @import("transport.zig");
const document = @import("document.zig");
const build_options = @import("build_options");

pub const Tap = enum(u8) { instr = 0, fx = 1, fader = 2, sends = 3 };

pub const Found = struct { track: usize, clip: usize };

/// The clip with id `uid`.
pub fn find(tracks: []const track_mod.Track, uid: u32) ?Found {
    for (tracks, 0..) |*t, ti| for (t.clips.items, 0..) |*cl, ci| {
        if (cl.uid == uid) return .{ .track = ti, .clip = ci };
    };
    return null;
}

/// The tracks holding the recipe's sources; null when one is gone.
pub fn sourceTracks(tracks: []const track_mod.Track, r: *const clip_mod.Recipe) ?routing.Mask {
    var set: routing.Mask = 0;
    for (r.ids()) |id| {
        const f = find(tracks, id) orelse return null;
        set |= routing.bit(@intCast(f.track));
    }
    return set;
}

/// The recipe's fingerprint as the project stands; null when a source
/// clip is gone.
pub fn fingerprint(alloc: std.mem.Allocator, tracks: []const track_mod.Track, transport: *const transport_mod.Transport, r: *const clip_mod.Recipe) !?u64 {
    const set = sourceTracks(tracks, r) orelse return null;
    const tap: Tap = @enumFromInt(@min(r.tap, 3));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var h = std.hash.Wyhash.init(0);
    var head: [96]u8 = undefined;
    h.update(std.fmt.bufPrint(&head, "slab {s} tap {d} tail {d} bpm {d}", .{
        build_options.version, r.tap, if (r.tail_auto) -1 else r.tail_sec, transport.baseBpm(),
    }) catch "");
    // Tempo changes after the first (a constant tempo hashes as it always did).
    for (transport.map().slice()[1..]) |p| h.update(std.mem.asBytes(&[_]f64{ p.beat, p.bpm, @floatFromInt(@intFromBool(p.ramp)) }));
    // The song's and the sections' grooves (a track's own is in the track).
    // Only when set, so bounces made without them keep their hash.
    if (@import("groove.zig").active) |cx| {
        const groove_mod = @import("groove.zig");
        if (cx.song != groove_mod.PICK_NONE or cx.seed != (groove_mod.Context{ .pool = cx.pool }).seed) {
            h.update(&.{cx.song});
            h.update(std.mem.asBytes(&cx.seed));
        }
        if (cx.markers) |mk| for (mk.sectionSlice()) |sec| if (sec.groove != 0) {
            h.update(std.mem.asBytes(&sec.beat));
            h.update(&.{sec.groove});
        };
    }
    var buses: routing.Mask = 0;
    for (tracks, 0..) |*t, ti| if (set & routing.bit(@intCast(ti)) != 0) {
        try hashTrack(alloc, &out, &h, t, tap != .instr and tap != .fx, tap == .sends);
        if (tap == .sends) for (t.sends[0..t.send_count]) |s| {
            buses |= routing.bit(@intCast(s.bus));
        };
    };
    for (tracks, 0..) |*t, ti| if (buses & routing.bit(@intCast(ti)) != 0) {
        try hashTrack(alloc, &out, &h, t, true, false);
    };
    for (r.ids()) |id| {
        const f = find(tracks, id).?;
        out.clearRetainingCapacity();
        var c = tracks[f.track].clips.items[f.clip];
        // Where it sits counts; whether it's muted or selected doesn't.
        c.muted = false;
        try document.appendClip(alloc, &out, &tracks[f.track], &c, .{ .identity = false });
        h.update(out.items);
    }
    return h.final();
}

fn hashTrack(alloc: std.mem.Allocator, out: *std.ArrayList(u8), h: *std.hash.Wyhash, t: *const track_mod.Track, fader: bool, sends: bool) !void {
    out.clearRetainingCapacity();
    try document.appendRenderSettings(alloc, out, t, fader, sends);
    h.update(out.items);
    var codes: [17]u64 = undefined;
    var n: usize = 0;
    if (t.machine.code_hash) |f| {
        codes[n] = f(t.machine.state);
        n += 1;
    }
    for (t.effects.items) |*fx| if (fx.mach.code_hash) |f| {
        if (n == codes.len) break;
        codes[n] = f(fx.mach.state);
        n += 1;
    };
    h.update(std.mem.sliceAsBytes(codes[0..n]));
    // Its own time (docs/28 §Polymeter and polytempo), only when set.
    if (!t.time.isDefault()) h.update(&.{ t.time.num, t.time.den, t.time.p, t.time.q });
    // How it plays its notes (docs/28 §Groove), only when set.
    if (!t.groove.isDefault()) {
        h.update(&.{t.groove.pick});
        h.update(std.mem.asBytes(&t.groove.amount));
        h.update(std.mem.asBytes(&t.groove.shift_ms));
    }
}

/// Mark each recipe clip stale or fresh. UI thread.
pub fn checkAll(alloc: std.mem.Allocator, tracks: []track_mod.Track, transport: *const transport_mod.Transport) void {
    for (tracks) |*t| for (t.clips.items) |*cl| {
        if (cl.recipe == null) continue;
        const r = &cl.recipe.?;
        const now = fingerprint(alloc, tracks, transport, r) catch continue;
        r.stale = if (now) |fp| fp != r.hash else false;
    };
}

/// What a frozen track was rendered from (docs/28 §Freeze): the
/// instrument, settings, inserts, lanes and code, every clip that plays,
/// its groove, and the tempo, meter and song grooves around it. A match
/// means a refreeze would render the same audio.
pub fn freezeFingerprint(alloc: std.mem.Allocator, tracks: []const track_mod.Track, transport: *const transport_mod.Transport, ti: usize) !u64 {
    const t = &tracks[ti];
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var h = std.hash.Wyhash.init(0);
    var head: [64]u8 = undefined;
    h.update(std.fmt.bufPrint(&head, "slab {s} freeze", .{build_options.version}) catch "");
    for (transport.map().slice()) |p| h.update(std.mem.asBytes(&[_]f64{ p.beat, p.bpm, @floatFromInt(@intFromBool(p.ramp)) }));
    if (document.meterState()) |ms| for (ms.liveMap().points) |p| {
        h.update(std.mem.asBytes(&p.start_bar));
        h.update(&.{ p.numerator, p.denominator });
        if (p.fibonacci) h.update("fib");
        h.update(p.groups.slice());
    };
    if (@import("groove.zig").active) |cx| {
        h.update(&.{cx.song});
        h.update(std.mem.asBytes(&cx.seed));
        if (cx.markers) |mk| for (mk.sectionSlice()) |sec| if (sec.groove != 0) {
            h.update(std.mem.asBytes(&sec.beat));
            h.update(&.{sec.groove});
        };
    }
    try hashTrack(alloc, &out, &h, t, false, false);
    for (t.clips.items) |*cl| if (!cl.muted) {
        out.clearRetainingCapacity();
        var c = cl.*;
        c.selected = false;
        try document.appendClip(alloc, &out, t, &c, .{ .identity = false });
        h.update(out.items);
    };
    return h.final();
}

/// Mark each frozen track stale or fresh. UI thread.
pub fn checkFrozen(alloc: std.mem.Allocator, tracks: []track_mod.Track, transport: *const transport_mod.Transport) void {
    for (tracks, 0..) |*t, ti| if (t.freeze) |*f| {
        const now = freezeFingerprint(alloc, tracks, transport, ti) catch continue;
        f.stale = now != f.hash;
    };
}
