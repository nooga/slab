//! Project save/load.
//!
//! The format is deliberately line-oriented text while the document
//! model is still changing.  It is also the undo snapshot format.

const std = @import("std");
const storage = @import("storage.zig");
const package = @import("package.zig");
const c = @import("c.zig");
const track_mod = @import("track.zig");
const arp_mod = @import("arp.zig");
const routing = @import("routing.zig");
const clip_mod = @import("clip.zig");
const warp_mod = @import("warp.zig");
const tune_mod = @import("tune.zig");
const registry_mod = @import("machine_registry.zig");
const rack_mod = @import("machines/rack.zig");
const transport_mod = @import("transport.zig");
const machine_mod = @import("machine.zig");
const audio_pool_mod = @import("audio_pool.zig");
const meter_mod = @import("meter.zig");
const tempo_mod = @import("tempo.zig");
const markers_mod = @import("markers.zig");
const groove_mod = @import("groove.zig");
const automation = @import("automation.zig");
const export_settings = @import("export_settings.zig");

extern fn close(fd: c_int) c_int;
const open = @import("platform.zig").open;
const lseek = @import("platform.zig").lseek;
const O_RDONLY: c_int = 0;

pub const SAVE_PATH = "slab-project.slab";

/// The project format's tag and version (docs/25 §Formats).
pub const KIND = "project";
pub const SCHEMA = 1;
/// Set by apply(): the document came from a newer slab.
pub var newer_schema: bool = false;

/// The process-wide audio pool, registered once at startup. serialize()
/// resolves an audio clip's source index → file path through it; apply()
/// resolves a saved path → pool index (loading on demand). It is a host
/// singleton (one per process), so it is registered here rather than
/// threaded through every serialize/apply call site. Tests set it directly.
var active_pool: ?*audio_pool_mod.AudioPool = null;

/// The app's audio pool, once registered.
pub fn audioPool() ?*audio_pool_mod.AudioPool {
    return active_pool;
}

pub fn setPool(pool: *audio_pool_mod.AudioPool) void {
    active_pool = pool;
}

pub fn activePool() ?*audio_pool_mod.AudioPool {
    return active_pool;
}

/// Process-wide registry, registered once at startup (like `active_pool`).
/// serialize() maps a track's machine index → stable machine id through it.
/// Threading it through every serialize call site (undo snapshots fire from
/// many edit handlers) would be noise, so it's a host singleton.
var active_reg: ?*const registry_mod.Registry = null;

pub fn setRegistry(reg: *const registry_mod.Registry) void {
    active_reg = reg;
}

/// Process-wide master bus, registered once at startup. It lives outside the
/// audio-track array, so (like the pool/registry) it's a host singleton that
/// serialize/apply read rather than a threaded parameter.
var active_master: ?*track_mod.Track = null;

pub fn setMaster(m: *track_mod.Track) void {
    active_master = m;
}

/// Process-wide meter store, registered once at startup (like the master
/// bus). serialize()/apply() read and repopulate it rather than threading
/// it through every call site. See docs/07 §meter-map.
var active_meter: ?*meter_mod.MeterState = null;

pub fn setMeterState(m: *meter_mod.MeterState) void {
    active_meter = m;
}

/// Process-wide locators and sections (docs/28 §Locators and sections),
/// registered at startup like the meter.
var active_markers: ?*markers_mod.Markers = null;

pub fn setMarkers(m: *markers_mod.Markers) void {
    active_markers = m;
}

pub fn markers() ?*markers_mod.Markers {
    return active_markers;
}

pub fn meterState() ?*meter_mod.MeterState {
    return active_meter;
}

/// Process-wide export settings (docs/27 §Export), saved with the project
/// like the master bus; a project without them gets the defaults.
var active_export: ?*export_settings.Settings = null;

pub fn setExportSettings(s: *export_settings.Settings) void {
    active_export = s;
}

fn machineId(idx: u8) []const u8 {
    const reg = active_reg orelse return "";
    if (idx >= reg.count) return "";
    return reg.entries[idx].idSlice();
}

/// A project's document: a package's project.json, or a bare .slab file
/// (docs/25 §The project package).
pub fn readFile(alloc: std.mem.Allocator, given: []const u8) ![]u8 {
    var db: [storage.MAX_PATH]u8 = undefined;
    const path = package.docPath(&db, given);
    const z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(z);
    const fd = open(z, O_RDONLY);
    if (fd < 0) return error.FileOpenFailed;
    defer _ = close(fd);

    const end = lseek(fd, 0, 2);
    if (end < 0 or lseek(fd, 0, 0) != 0) return error.StatFailed;
    const sz: usize = @intCast(end);
    const buf = try alloc.alloc(u8, sz);
    errdefer alloc.free(buf);

    var done: usize = 0;
    while (done < sz) {
        const n = @import("platform.zig").readSome(fd, buf[done..]) catch return error.ReadFailed;
        if (n == 0) break;
        done += n;
    }
    if (done != sz) return error.ReadFailed;
    return buf;
}

pub fn writeFile(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(z);
    const fd = open(z, @import("platform.zig").output_flags, @as(c_int, 0o644));
    if (fd < 0) return error.FileOpenFailed;
    defer _ = close(fd);

    var done: usize = 0;
    while (done < data.len) {
        const n = @import("platform.zig").write(fd, data[done..].ptr, data.len - done);
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

/// Serialize the document (and undo snapshots) to JSON. Machine indices map
/// to stable machine ids via the registered registry (`setRegistry`) so
/// projects survive registry reordering; settings embed inline via
/// `write_params_json`.
pub fn serialize(
    alloc: std.mem.Allocator,
    tracks: []const track_mod.Track,
    transport: *const transport_mod.Transport,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.appendSlice(alloc, "{\"slab\":\"" ++ KIND ++ "\",\"schema\":" ++ std.fmt.comptimePrint("{d}", .{SCHEMA}) ++ ",\"transport\":{\"bpm\":");
    try appendFmt(alloc, &out, "{d}", .{transport.map().base()});
    // Tempo changes after the first point (docs/28 §Tempo map).
    const tempo_points = transport.map().slice();
    if (tempo_points.len > 1) {
        try out.appendSlice(alloc, ",\"tempo\":[");
        for (tempo_points[1..], 0..) |p, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendFmt(alloc, &out, "{{\"beat\":{d},\"bpm\":{d}", .{ p.beat, p.bpm });
            if (p.ramp) try out.appendSlice(alloc, ",\"ramp\":true");
            try out.append(alloc, '}');
        }
        try out.append(alloc, ']');
    }
    // The first point's ramp glides to the second.
    if (tempo_points.len > 1 and tempo_points[0].ramp) try out.appendSlice(alloc, ",\"ramp\":true");
    try appendFmt(alloc, &out, ",\"loop\":{{\"on\":{s},\"start\":{d},\"end\":{d}}}}}", .{
        boolStr(transport.loopEnabled()), transport.loopStartBeats(), transport.loopEndBeats(),
    });

    // Meter map (docs/07 §meter-map); `groups` only when set explicitly.
    if (active_meter) |st| {
        try out.appendSlice(alloc, ",\"meter\":[");
        for (st.liveMap().points, 0..) |p, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendFmt(alloc, &out, "{{\"bar\":{d},\"num\":{d},\"den\":{d}", .{
                p.start_bar, p.numerator, p.denominator,
            });
            if (p.fibonacci) try out.appendSlice(alloc, ",\"fibonacci\":true");
            if (p.hasGroups()) {
                try out.appendSlice(alloc, ",\"groups\":[");
                for (p.groups.slice(), 0..) |g, gi| {
                    if (gi > 0) try out.append(alloc, ',');
                    try appendFmt(alloc, &out, "{d}", .{g});
                }
                try out.append(alloc, ']');
            }
            try out.append(alloc, '}');
        }
        try out.append(alloc, ']');
    }

    if (groove_mod.active) |cx| try appendGrooves(alloc, &out, cx);
    if (active_markers) |mk| try appendMarkers(alloc, &out, mk);

    try out.appendSlice(alloc, ",\"tracks\":[");
    for (tracks, 0..) |*t, ti| {
        if (ti > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"name\":");
        try appendJsonString(alloc, &out, t.name());
        try appendFmt(alloc, &out, ",\"color\":[{d},{d},{d}]", .{ t.color.r, t.color.g, t.color.b });
        try appendFmt(alloc, &out, ",\"volume\":{d},\"pan\":{d},\"mute\":{s},\"solo\":{s}", .{
            t.volume(), t.pan(), boolStr(t.mute.load(.monotonic)), boolStr(t.solo.load(.monotonic)),
        });
        try appendRouting(alloc, &out, t);
        if (!t.isBus() and !std.meta.eql(t.rec_input, @TypeOf(t.rec_input){})) {
            var ib: [8]u8 = undefined;
            try appendFmt(alloc, &out, ",\"input\":\"{s}\"", .{t.rec_input.label(&ib)});
        }
        if (!t.isBus() and t.midiSource().len != 0) {
            try out.appendSlice(alloc, ",\"midi_in\":");
            try appendJsonString(alloc, &out, t.midiSource());
        }

        // Instrument: stable id + inline settings, or null.
        try out.appendSlice(alloc, ",\"instrument\":");
        if (t.machine_idx) |idx| {
            try out.appendSlice(alloc, "{\"machine\":");
            try appendJsonString(alloc, &out, machineId(idx));
            try out.appendSlice(alloc, ",\"params\":");
            try appendParams(alloc, &out, t.machine);
            try appendPreset(alloc, &out, t.machine);
            try appendAssets(alloc, &out, t.machine);
            try appendZones(alloc, &out, t.machine);
            try appendUnison(alloc, &out, t.machine);
            if (t.machine.write_state_json) |f| {
                try out.appendSlice(alloc, ",\"state\":");
                try f(t.machine.state, &out, alloc);
            }
            try out.append(alloc, '}');
        } else try out.appendSlice(alloc, "null");

        // Effect chain.
        try out.appendSlice(alloc, ",\"effects\":");
        try appendEffects(alloc, &out, t);
        try appendNoteFx(alloc, &out, t);

        // Automation lanes (docs/22 §Project format).
        try appendLanes(alloc, &out, t);
        if (t.lanes_shown) try out.appendSlice(alloc, ",\"show_automation\":true");
        if (!t.stem.isDefault()) try appendStem(alloc, &out, t.stem);
        // Its own time (docs/28 §Polymeter and polytempo), the parts set.
        if (!t.time.isDefault()) {
            try out.appendSlice(alloc, ",\"time\":{");
            if (t.time.hasMeter()) try appendFmt(alloc, &out, "\"meter\":[{d},{d}]", .{ t.time.num, t.time.den });
            if (t.time.p != t.time.q) try appendFmt(alloc, &out, "{s}\"ratio\":[{d},{d}]", .{ if (t.time.hasMeter()) "," else "", t.time.p, t.time.q });
            try out.append(alloc, '}');
        }
        // Frozen (docs/28 §Freeze): an audio reference, so a package
        // collects the file like a clip's.
        if (t.freeze) |f| if (active_pool) |p| if (p.get(f.source)) |src| {
            var rb: [storage.MAX_PATH]u8 = undefined;
            try out.appendSlice(alloc, ",\"freeze\":{\"type\":\"audio\",\"source\":");
            try appendJsonString(alloc, &out, storage.ref(&rb, src.path()));
            try appendFmt(alloc, &out, ",\"hash\":\"{x:0>16}\"}}", .{f.hash});
        };
        if (!t.groove.isDefault()) if (groove_mod.active) |cx| {
            try out.appendSlice(alloc, ",\"groove\":{\"name\":");
            try appendJsonString(alloc, &out, cx.pool.pickName(t.groove.pick));
            try appendFmt(alloc, &out, ",\"amount\":{d},\"shift_ms\":{d}}}", .{ t.groove.amount, t.groove.shift_ms });
        };
        if (t.folded and t.isBus()) try out.appendSlice(alloc, ",\"folded\":true");

        // Clips.
        try out.appendSlice(alloc, ",\"clips\":[");
        for (t.clips.items, 0..) |*clip, ci| {
            if (ci > 0) try out.append(alloc, ',');
            try appendClip(alloc, &out, t, clip, .{});
        }
        try out.appendSlice(alloc, "]}");
    }
    try out.append(alloc, ']');

    // Master bus — volume + effect chain (no instrument, no clips).
    if (active_master) |m| {
        try appendFmt(alloc, &out, ",\"master\":{{\"volume\":{d},\"pan\":{d},\"subsonic\":{s},\"effects\":", .{ m.volume(), m.pan(), boolStr(m.subsonic.load(.monotonic)) });
        try appendEffects(alloc, &out, m);
        try out.append(alloc, '}');
    }
    if (active_export) |st| try export_settings.append(alloc, &out, st);
    try out.append(alloc, '}');

    return try out.toOwnedSlice(alloc);
}

/// A track's stem choices (docs/27 §Export): `"stem":{"on":…,"signal":…,
/// "channels":…}`, each only when set.
fn appendStem(alloc: std.mem.Allocator, out: *std.ArrayList(u8), p: track_mod.StemPlan) !void {
    try out.appendSlice(alloc, ",\"stem\":{");
    var sep: []const u8 = "";
    if (p.on) |on| {
        try appendFmt(alloc, out, "\"on\":{s}", .{boolStr(on)});
        sep = ",";
    }
    if (p.signal > 0) {
        try appendFmt(alloc, out, "{s}\"signal\":\"{s}\"", .{ sep, @tagName(@as(export_settings.Signal, @enumFromInt(p.signal - 1))) });
        sep = ",";
    }
    if (p.channels > 0) try appendFmt(alloc, out, "{s}\"channels\":\"{s}\"", .{ sep, @tagName(@as(@import("exporter.zig").Channels, @enumFromInt(p.channels - 1))) });
    try out.append(alloc, '}');
}

fn parseStem(v: std.json.Value) track_mod.StemPlan {
    var p = track_mod.StemPlan{};
    if (v != .object) return p;
    if (objGet(v.object, "on")) |x| p.on = asBool(x);
    if (strOf(objGet(v.object, "signal"))) |x| if (std.meta.stringToEnum(export_settings.Signal, x)) |e| {
        p.signal = @intFromEnum(e) + 1;
    };
    if (strOf(objGet(v.object, "channels"))) |x| if (std.meta.stringToEnum(@import("exporter.zig").Channels, x)) |e| {
        p.channels = @intFromEnum(e) + 1;
    };
    return p;
}

/// One clip as the project writes it. `source` overrides an audio clip's
/// file reference (a library clip names its own copy).
pub const ClipOut = struct {
    /// Overrides an audio clip's file reference.
    source: ?[]const u8 = null,
    /// Write its id, mute and recipe; off for what a render hears
    /// (recipe.zig's fingerprint).
    identity: bool = true,
};

pub fn appendClip(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track, clip: *const clip_mod.Clip, o: ClipOut) !void {
    const source = o.source;
    if (clip.isAudio()) {
        var rb: [storage.MAX_PATH]u8 = undefined;
        const src_path = source orelse storage.ref(&rb, if (active_pool) |p|
            (if (p.get(clip.audio.source)) |s| s.path() else "")
        else
            "");
        try out.appendSlice(alloc, "{\"type\":\"audio\",\"name\":");
        try appendJsonString(alloc, out, clip.name());
        try appendFmt(alloc, out, ",\"start\":{d},\"len\":{d},\"gain\":{d},\"start_sec\":{d},\"dur_sec\":{d},\"fade_in\":{d},\"fade_out\":{d},", .{
            clip.start_beat,         clip.length_beats,  clip.audio.gain,
            clip.audio.start_sec,    clip.audio.dur_sec, clip.audio.fade_in_sec,
            clip.audio.fade_out_sec,
        });
        if (clip.audio.reversed) try out.appendSlice(alloc, "\"reversed\":true,");
        if (clip.audio.warp) {
            try appendFmt(alloc, out, "\"warp\":{{\"mode\":\"{s}\",\"offset\":{d},", .{ @tagName(clip.audio.mode), clip.audio.offset_beats });
            if (clip.audio.transpose != 0 or clip.audio.fine != 0) try appendFmt(alloc, out, "\"transpose\":{d},\"fine\":{d},", .{ clip.audio.transpose, clip.audio.fine });
            if (clip.audio.mode == .voice) try appendFmt(alloc, out, "\"grain\":{d},", .{clip.audio.grain_ms});
            if (clip.audio.mode == .smear) try appendFmt(alloc, out, "\"size\":{d},", .{clip.audio.smear_size});
            if (clip.audio.mode == .beats) try appendFmt(alloc, out, "\"preserve\":\"{s}\",\"gap\":\"{s}\",\"decay\":{d},", .{ @tagName(clip.audio.preserve), @tagName(clip.audio.gap), clip.audio.decay });
            try out.appendSlice(alloc, "\"markers\":[");
            for (clip.warp_markers.items, 0..) |mk, i| {
                if (i > 0) try out.append(alloc, ',');
                try appendFmt(alloc, out, "[{d},{d}]", .{ mk.sec, mk.beat });
            }
            try out.appendSlice(alloc, "]},");
        }
        if (clip.tune_edits.items.len > 0) {
            try out.appendSlice(alloc, "\"tune_edits\":[");
            for (clip.tune_edits.items, 0..) |e, i| {
                if (i != 0) try out.append(alloc, ',');
                try appendFmt(alloc, out, "[{d},{d},{d},{d}]", .{ e.start, e.end, e.target, e.db });
            }
            try out.appendSlice(alloc, "],");
        }
        if (clip.audio.level.on) {
            const level = clip.audio.level;
            try appendFmt(alloc, out, "\"vocal_level\":{{\"amount\":{d},\"limit\":{d}}},", .{ level.amount, level.limit });
        }
        if (clip.audio.tune.on) {
            const tn = clip.audio.tune;
            try appendFmt(alloc, out, "\"tune\":{{\"key\":\"{s}\",\"scale\":\"{s}\",\"speed\":{d},\"humanize\":{d}", .{ tune_mod.KEYS[tn.key % 12], @tagName(tn.scale), tn.speed_ms, tn.humanize });
            // Omitted at 0, so files that don't use it read as they did.
            if (tn.formant != 0) try appendFmt(alloc, out, ",\"formant\":{d}", .{tn.formant});
            try out.appendSlice(alloc, "},");
        }
        if (o.identity) try appendIdentity(alloc, out, clip);
        try out.appendSlice(alloc, "\"source\":");
        try appendJsonString(alloc, out, src_path);
        try out.append(alloc, '}');
        return;
    }
    try out.appendSlice(alloc, "{\"type\":\"note\",\"name\":");
    try appendJsonString(alloc, out, clip.name());
    try appendFmt(alloc, out, ",\"start\":{d},\"len\":{d},", .{ clip.start_beat, clip.length_beats });
    if (o.identity) try appendIdentity(alloc, out, clip);
    try out.appendSlice(alloc, "\"notes\":[");
    for (clip.notes(), 0..) |note, ni| {
        if (ni > 0) try out.append(alloc, ',');
        try appendFmt(alloc, out, "{{\"pitch\":{d},\"start\":{d},\"len\":{d},\"vel\":{d}", .{
            note.pitch, note.start_beat, note.length_beats, note.velocity,
        });
        if (note.chance != 100) try appendFmt(alloc, out, ",\"chance\":{d}", .{note.chance});
        if (note.chance_link) try out.appendSlice(alloc, ",\"chance_link\":true");
        if (note.hasExpression()) {
            try out.appendSlice(alloc, ",\"expr\":{");
            var first_dim = true;
            if (note.bend_n > 0) {
                try out.appendSlice(alloc, "\"pitch\":");
                try appendPoints(alloc, out, note.bendPoints());
                first_dim = false;
            }
            for (note.dims, 0..) |cv, d| {
                if (cv.n == 0) continue;
                if (!first_dim) try out.append(alloc, ',');
                first_dim = false;
                try appendFmt(alloc, out, "\"{s}\":", .{@tagName(@as(clip_mod.ExprDim, @enumFromInt(d)))});
                try appendPoints(alloc, out, cv.points());
            }
            try out.append(alloc, '}');
        }
        try out.append(alloc, '}');
    }
    try out.append(alloc, ']');
    try appendLaneList(alloc, out, t, clip.lanes.items);
    try out.append(alloc, '}');
}

// ── clip files (docs/25 §Items) ────────────────────────────────────────

pub const CLIP_KIND = "clip";
pub const CLIP_EXT = ".slabclip";

/// What a render hears of track `t` (docs/27 §Provenance): its instrument
/// and settings, inserts and lanes; its fader and pan with `fader`, its
/// sends with `sends`. Not its name, color, mute or solo.
pub fn appendRenderSettings(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track, fader: bool, sends: bool) !void {
    try out.appendSlice(alloc, "{\"instrument\":");
    if (t.machine_idx) |idx| {
        try out.appendSlice(alloc, "{\"machine\":");
        try appendJsonString(alloc, out, machineId(idx));
        try out.appendSlice(alloc, ",\"params\":");
        try appendParams(alloc, out, t.machine);
        try appendAssets(alloc, out, t.machine);
        try appendZones(alloc, out, t.machine);
        try appendUnison(alloc, out, t.machine);
        if (t.machine.write_state_json) |f| {
            try out.appendSlice(alloc, ",\"state\":");
            try f(t.machine.state, out, alloc);
        }
        try out.append(alloc, '}');
    } else try out.appendSlice(alloc, "null");
    try out.appendSlice(alloc, ",\"effects\":");
    try appendEffects(alloc, out, t);
    try appendNoteFx(alloc, out, t);
    try appendLanes(alloc, out, t);
    if (fader) try appendFmt(alloc, out, ",\"volume\":{d},\"pan\":{d}", .{ t.volume(), t.pan() });
    if (sends) try appendRouting(alloc, out, t);
    try out.append(alloc, '}');
}

/// A clip's id, mute and recipe, each followed by a comma.
fn appendIdentity(alloc: std.mem.Allocator, out: *std.ArrayList(u8), clip: *const clip_mod.Clip) !void {
    try appendFmt(alloc, out, "\"id\":{d},", .{clip.uid});
    if (clip.muted) try out.appendSlice(alloc, "\"muted\":true,");
    if (clip.recipe) |r| {
        try out.appendSlice(alloc, "\"recipe\":{\"clips\":[");
        for (r.ids(), 0..) |id, i| try appendFmt(alloc, out, "{s}{d}", .{ if (i > 0) "," else "", id });
        try appendFmt(alloc, out, "],\"tap\":{d},", .{r.tap});
        if (r.tail_auto) try out.appendSlice(alloc, "\"tail\":\"auto\",") else try appendFmt(alloc, out, "\"tail\":{d},", .{r.tail_sec});
        try appendFmt(alloc, out, "\"hash\":\"{x:0>16}\"}},", .{r.hash});
    }
}

/// A clip's id and recipe as `applyClip` reads them.
fn readIdentity(clip: *clip_mod.Clip, co: std.json.ObjectMap) void {
    if (objGet(co, "id")) |v| if (v == .integer and v.integer > 0 and v.integer <= std.math.maxInt(u32)) {
        clip.uid = @intCast(v.integer);
        clip_mod.claimUid(clip.uid);
    };
    const rv = objGet(co, "recipe") orelse return;
    if (rv != .object) return;
    var r = clip_mod.Recipe{};
    if (objGet(rv.object, "clips")) |cv| if (cv == .array) for (cv.array.items) |x| {
        if (x != .integer or r.source_count == clip_mod.Recipe.MAX_SOURCES) continue;
        r.sources[r.source_count] = @intCast(std.math.clamp(x.integer, 0, std.math.maxInt(u32)));
        r.source_count += 1;
    };
    if (objGet(rv.object, "tap")) |x| r.tap = asU8(x);
    if (objGet(rv.object, "tail")) |x| {
        r.tail_auto = x == .string;
        if (!r.tail_auto) r.tail_sec = @floatCast(asF64(x));
    }
    if (strOf(objGet(rv.object, "hash"))) |h| r.hash = std.fmt.parseInt(u64, h, 16) catch 0;
    clip.recipe = r;
}

/// One clip of track `t` as a `.slabclip`: {"slab":"clip","schema":1,
/// "clip":{…}}, the clip as a project writes it, at beat 0. An audio
/// clip's file that only the project has is copied into the home folder's
/// Samples, so the clip works from the library.
pub fn clipFile(alloc: std.mem.Allocator, t: *const track_mod.Track, clip: *const clip_mod.Clip) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"slab\":\"" ++ CLIP_KIND ++ "\",\"schema\":1,\"clip\":");
    var at_zero = clip.*;
    at_zero.start_beat = 0;
    var rb: [storage.MAX_PATH]u8 = undefined;
    var cb: [storage.MAX_PATH]u8 = undefined;
    var source: ?[]const u8 = null;
    if (clip.isAudio()) if (active_pool) |p| if (p.get(clip.audio.source)) |src| {
        const file = src.path();
        const pd = storage.projectDir();
        const in_package = std.mem.endsWith(u8, pd, ".slab") and file.len > pd.len + 1 and
            std.mem.startsWith(u8, file, pd) and file[pd.len] == '/';
        const lib_file = if (in_package) blk: {
            var hb: [storage.MAX_PATH]u8 = undefined;
            break :blk try package.copyInto(alloc, &cb, storage.home(&hb), "Samples", file);
        } else file;
        source = storage.ref(&rb, lib_file);
    };
    try appendClip(alloc, &out, t, &at_zero, .{ .source = source });
    try out.appendSlice(alloc, "}\n");
    return out.toOwnedSlice(alloc);
}

/// Put the clip a `.slabclip` holds on track `t` at `start` beats.
pub fn insertClipFile(alloc: std.mem.Allocator, t: *track_mod.Track, data: []const u8, start: f64) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return error.InvalidClip;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidClip;
    const root = parsed.value.object;
    if (objGet(root, "slab")) |k| if (k != .string or !std.mem.eql(u8, k.string, CLIP_KIND)) return error.NotAClip;
    const cv = objGet(root, "clip") orelse return error.InvalidClip;
    if (cv != .object) return error.InvalidClip;
    const before = t.clips.items.len;
    try applyClip(alloc, t, cv.object);
    if (t.clips.items.len == before) return error.InvalidClip;
    // A clip from a file is a new clip here: its own id, no recipe.
    const placed = &t.clips.items[t.clips.items.len - 1];
    placed.start_beat = start;
    placed.uid = clip_mod.next_uid;
    clip_mod.next_uid += 1;
    placed.recipe = null;
}

fn boolStr(b: bool) []const u8 {
    return if (b) "true" else "false";
}

// `,"kind":"bus"`, `,"output":N`, `,"sends":[…]` (docs/23 §Project format),
// each only when it isn't the default.
fn appendRouting(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track) !void {
    if (t.kind == .bus) try out.appendSlice(alloc, ",\"kind\":\"bus\"");
    if (t.output != routing.NONE) try appendFmt(alloc, out, ",\"output\":{d}", .{t.output});
    if (t.send_count == 0) return;
    try out.appendSlice(alloc, ",\"sends\":[");
    for (t.sends[0..t.send_count], 0..) |*snd, i| {
        if (i > 0) try out.append(alloc, ',');
        try appendFmt(alloc, out, "{{\"to\":{d},\"level\":{d},\"pre\":{s}}}", .{ snd.bus, snd.level(), boolStr(snd.pre) });
    }
    try out.append(alloc, ']');
}

/// The note slot (docs/45), when the track has one.
fn appendNoteFx(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track) !void {
    const a = t.note_fx;
    if (a.present.load(.monotonic) == 0) return;
    try appendFmt(alloc, out, ",\"note_fx\":{{\"kind\":\"arp\",\"on\":{d},\"mode\":{d},\"rate\":{d},\"octaves\":{d},\"gate\":{d},\"swing\":{d},\"vel_mode\":{d},\"vel\":{d},\"accent\":{d},\"human\":{d},\"latch\":{d},\"steps\":{d},\"pattern\":{d}}}", .{
        a.on.load(.monotonic),
        a.mode.load(.monotonic),
        a.rate.load(.monotonic),
        a.octaves.load(.monotonic),
        arp_mod.Arp.getF(&a.gate_bits),
        arp_mod.Arp.getF(&a.swing_bits),
        a.vel_mode.load(.monotonic),
        a.vel_fixed.load(.monotonic),
        arp_mod.Arp.getF(&a.accent_bits),
        arp_mod.Arp.getF(&a.human_bits),
        a.latch.load(.monotonic),
        a.steps.load(.monotonic),
        a.pattern.load(.monotonic),
    });
}

fn applyNoteFx(t: *track_mod.Track, v: std.json.Value) void {
    if (v != .object) return;
    const o = v.object;
    if (!std.mem.eql(u8, strOf(objGet(o, "kind")) orelse "arp", "arp")) return;
    const a = t.note_fx;
    const U = struct {
        fn set(dst: *std.atomic.Value(u32), x: ?std.json.Value, hi: u32) void {
            const val = x orelse return;
            dst.store(@intCast(std.math.clamp(@as(i64, @intFromFloat(@max(asF64(val), 0))), 0, hi)), .monotonic);
        }
        fn setF(dst: *std.atomic.Value(u32), x: ?std.json.Value) void {
            const val = x orelse return;
            arp_mod.Arp.setF(dst, @floatCast(asF64(val)));
        }
    };
    U.set(&a.on, objGet(o, "on"), 1);
    U.set(&a.mode, objGet(o, "mode"), @intFromEnum(arp_mod.Mode.chord));
    U.set(&a.rate, objGet(o, "rate"), arp_mod.RATE_BEATS.len - 1);
    U.set(&a.octaves, objGet(o, "octaves"), arp_mod.OCTAVES_MAX);
    U.setF(&a.gate_bits, objGet(o, "gate"));
    U.setF(&a.swing_bits, objGet(o, "swing"));
    U.set(&a.vel_mode, objGet(o, "vel_mode"), 1);
    U.set(&a.vel_fixed, objGet(o, "vel"), 127);
    U.setF(&a.accent_bits, objGet(o, "accent"));
    U.setF(&a.human_bits, objGet(o, "human"));
    U.set(&a.latch, objGet(o, "latch"), 1);
    U.set(&a.steps, objGet(o, "steps"), arp_mod.MAX_STEPS);
    U.set(&a.pattern, objGet(o, "pattern"), std.math.maxInt(u32));
    a.present.store(1, .monotonic);
}

fn appendEffects(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track) !void {
    try out.append(alloc, '[');
    for (t.effects.items, 0..) |*fx, ei| {
        if (ei > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"machine\":");
        try appendJsonString(alloc, out, if (fx.idx) |fi| machineId(fi) else "");
        try appendFmt(alloc, out, ",\"bypass\":{s},\"params\":", .{boolStr(t.effectBypassed(ei))});
        try appendParams(alloc, out, fx.mach);
        try appendPreset(alloc, out, fx.mach);
        try appendAssets(alloc, out, fx.mach);
        if (fx.mach.write_state_json) |f| {
            try out.appendSlice(alloc, ",\"state\":");
            try f(fx.mach.state, out, alloc);
        }
        if (fx.key != routing.NONE) try appendFmt(alloc, out, ",\"key\":{d}", .{fx.key});
        try out.append(alloc, '}');
    }
    try out.append(alloc, ']');
}

/// A lane's target as the file names it: `volume`, `pan`, `inst:<id>`,
/// `fx<N>:<id>` (N = the effect's chain position now). A control inside a
/// rack adds a `/L.P` per step down (L its lane from 1, P its place in the
/// lane: 0 the instrument, n the n-th insert), as `inst/2.1:amp-gain`
/// (docs/42 §Automation inside a rack). Null when the target no longer
/// resolves.
fn laneTargetName(buf: []u8, t: *const track_mod.Track, target: automation.Target) ?[]const u8 {
    var w = std.Io.Writer.fixed(buf);
    var m: *const machine_mod.Machine = switch (target.kind) {
        .volume => return "volume",
        .pan => return "pan",
        .inst => blk: {
            w.writeAll("inst") catch return null;
            break :blk &t.machine;
        },
        .fx => blk: {
            for (t.effects.items, 0..) |*fx, i| if (fx.uid == target.fx_uid) {
                w.print("fx{d}", .{i}) catch return null;
                break :blk &fx.mach;
            };
            return null;
        },
    };
    for (target.path.slice()) |st| {
        const ch = m.childAt(st) orelse return null;
        w.print("/{d}.{d}", .{ @as(usize, ch.lane) + 1, ch.pos }) catch return null;
        m = ch.mach;
    }
    w.print(":{s}", .{target.param()}) catch return null;
    return w.buffered();
}

/// Knob-space lane value → real units (fader gain, pan, control value).
fn laneValueOut(t: *const track_mod.Track, target: automation.Target, knob: f32) ?f64 {
    return switch (target.kind) {
        .volume => @as(f64, knob) * 1.25,
        .pan => @as(f64, knob) * 2 - 1,
        .inst, .fx => blk: {
            const m = t.targetMachine(target) orelse break :blk null;
            const i = m.controlIndex(target.param()) orelse break :blk null;
            const f = m.control_value orelse break :blk null;
            break :blk f(m.state, i, knob);
        },
    };
}

/// `,"automation":[…]` for `lanes` (a track's or a clip's), converting
/// values through the track's machines. Nothing when no lane is written.
fn appendLanes(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track) !void {
    try appendLaneList(alloc, out, t, t.lanes.items);
}

fn appendLaneList(alloc: std.mem.Allocator, out: *std.ArrayList(u8), t: *const track_mod.Track, lanes: []const automation.Lane) !void {
    var first = true;
    for (lanes) |*lane| {
        if (lane.points.items.len == 0) continue;
        var nb: [64]u8 = undefined;
        const name = laneTargetName(&nb, t, lane.target) orelse continue;
        // Unconvertible (the control is gone): nothing honest to write.
        if (laneValueOut(t, lane.target, lane.points.items[0].value) == null) continue;
        try out.appendSlice(alloc, if (first) ",\"automation\":[" else ",");
        first = false;
        try out.appendSlice(alloc, "{\"target\":");
        try appendJsonString(alloc, out, name);
        try out.appendSlice(alloc, ",\"points\":[");
        for (lane.points.items, 0..) |pt, pi| {
            if (pi > 0) try out.append(alloc, ',');
            const v = laneValueOut(t, lane.target, pt.value).?;
            if (pt.shape == .linear and pt.tension == 0) {
                try appendFmt(alloc, out, "[{d},{d}]", .{ pt.beat, v });
            } else {
                try appendFmt(alloc, out, "[{d},{d},\"{s}\",{d}]", .{ pt.beat, v, @tagName(pt.shape), pt.tension });
            }
        }
        try out.appendSlice(alloc, "]}");
    }
    if (!first) try out.append(alloc, ']');
}

/// Parse a file target name into a Target on `t` (effects must already be
/// restored). Null for unknown forms or effect positions.
fn parseLaneTarget(t: *const track_mod.Track, name: []const u8) ?automation.Target {
    if (std.mem.eql(u8, name, "volume")) return automation.Target.volume();
    if (std.mem.eql(u8, name, "pan")) return automation.Target.pan();
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return null;
    var steps = std.mem.splitScalar(u8, name[0..colon], '/');
    const head = steps.first();
    const id = name[colon + 1 ..];
    var target: automation.Target = undefined;
    var m: *const machine_mod.Machine = undefined;
    if (std.mem.eql(u8, head, "inst")) {
        target = automation.Target.control(.inst, 0, id);
        m = &t.machine;
    } else if (head.len > 2 and std.mem.startsWith(u8, head, "fx")) {
        const n = std.fmt.parseInt(usize, head[2..], 10) catch return null;
        if (n >= t.effects.items.len) return null;
        target = automation.Target.control(.fx, t.effects.items[n].uid, id);
        m = &t.effects.items[n].mach;
    } else return null;
    // Down through racks: lane L, place P (the rack's machines must be in).
    while (steps.next()) |sv| {
        const dot = std.mem.indexOfScalar(u8, sv, '.') orelse return null;
        const lane = std.fmt.parseInt(usize, sv[0..dot], 10) catch return null;
        const pos = std.fmt.parseInt(usize, sv[dot + 1 ..], 10) catch return null;
        if (lane < 1 or target.path.len >= automation.MAX_PATH) return null;
        const f = m.child orelse return null;
        var i: usize = 0;
        const ch = while (f(m.state, i)) |ch| : (i += 1) {
            if (ch.lane == lane - 1 and ch.pos == pos) break ch;
        } else return null;
        target.path = target.path.plus(ch.step);
        m = ch.mach;
    }
    return target;
}

fn applyLanes(alloc: std.mem.Allocator, t: *track_mod.Track, av: std.json.Value) !void {
    try applyLaneList(alloc, t, &t.lanes, av);
}

/// Parse lanes into `into` (a track's or a clip's list), converting values
/// through `t`'s machines.
fn applyLaneList(alloc: std.mem.Allocator, t: *track_mod.Track, into: *std.ArrayList(automation.Lane), av: std.json.Value) !void {
    if (av != .array) return;
    for (av.array.items) |lv| {
        if (lv != .object) continue;
        const name = strOf(objGet(lv.object, "target")) orelse continue;
        const target = parseLaneTarget(t, name) orelse continue;
        var dup = false;
        for (into.items) |*l| if (l.target.eql(target)) {
            dup = true;
        };
        if (dup) continue;
        // Machine lanes convert through the control; unknown ids drop.
        var ci: ?usize = null;
        var stepped = false;
        const mach = t.targetMachine(target);
        if (mach) |m| {
            ci = m.controlIndex(target.param()) orelse continue;
            if (m.control_knob == null) continue;
            if (m.control_info) |f| stepped = f(m.state, ci.?).stepped;
        } else if (target.kind == .inst or target.kind == .fx) continue;
        const pv = objGet(lv.object, "points") orelse continue;
        if (pv != .array) continue;
        var lane = automation.Lane{ .target = target, .stepped = stepped };
        errdefer lane.deinit(alloc);
        for (pv.array.items) |ptv| {
            if (ptv != .array or ptv.array.items.len < 2) continue;
            const a = ptv.array.items;
            const value = asF64(a[1]);
            const knob: f32 = switch (target.kind) {
                .volume => @floatCast(std.math.clamp(value / 1.25, 0, 1)),
                .pan => @floatCast(std.math.clamp((value + 1) / 2, 0, 1)),
                .inst, .fx => mach.?.control_knob.?(mach.?.state, ci.?, value),
            };
            var pt = automation.Point{ .beat = @max(0, asF64(a[0])), .value = knob };
            if (a.len >= 3) if (strOf(a[2])) |sh| {
                pt.shape = std.meta.stringToEnum(automation.Shape, sh) orelse .linear;
            };
            if (a.len >= 4) pt.tension = @floatCast(std.math.clamp(asF64(a[3]), -1, 1));
            _ = try lane.insert(alloc, pt);
        }
        if (lane.points.items.len == 0) {
            lane.deinit(alloc);
            continue;
        }
        try into.append(alloc, lane);
    }
}

/// A point list as the file writes it, values as they are (note
/// expression is already in its units: semitones).
fn appendPoints(alloc: std.mem.Allocator, out: *std.ArrayList(u8), pts: []const automation.Point) !void {
    try out.append(alloc, '[');
    for (pts, 0..) |pt, pi| {
        if (pi > 0) try out.append(alloc, ',');
        if (pt.shape == .linear and pt.tension == 0) {
            try appendFmt(alloc, out, "[{d},{d}]", .{ pt.beat, pt.value });
        } else {
            try appendFmt(alloc, out, "[{d},{d},\"{s}\",{d}]", .{ pt.beat, pt.value, @tagName(pt.shape), pt.tension });
        }
    }
    try out.append(alloc, ']');
}

/// One file point `[beat, value(, shape, tension)]`, value as written.
fn parsePoint(v: std.json.Value) ?automation.Point {
    if (v != .array or v.array.items.len < 2) return null;
    const a = v.array.items;
    var pt = automation.Point{ .beat = @max(0, asF64(a[0])), .value = @floatCast(asF64(a[1])) };
    if (a.len >= 3) if (strOf(a[2])) |sh| {
        pt.shape = std.meta.stringToEnum(automation.Shape, sh) orelse .linear;
    };
    if (a.len >= 4) pt.tension = @floatCast(std.math.clamp(asF64(a[3]), -1, 1));
    return pt;
}

/// `,"preset":"name"` — the preset the settings started from, for the
/// label; the params stay authoritative.
fn appendPreset(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mach: machine_mod.Machine) !void {
    const cur = if (mach.current_preset) |f| f(mach.state) else -1;
    const name_of = mach.preset_name orelse return;
    if (cur < 0) return;
    try out.appendSlice(alloc, ",\"preset\":");
    try appendJsonString(alloc, out, std.mem.span(name_of(mach.state, @intCast(cur))));
}

/// Mark the named preset current without applying it (the label only).
fn markPreset(mach: machine_mod.Machine, v: ?std.json.Value) void {
    const name = strOf(v) orelse return;
    const mark = mach.mark_preset orelse return;
    const count = if (mach.preset_count) |f| f(mach.state) else return;
    const name_of = mach.preset_name orelse return;
    for (0..count) |i| {
        if (std.mem.eql(u8, std.mem.span(name_of(mach.state, @intCast(i))), name)) return mark(mach.state, @intCast(i));
    }
}

fn appendParams(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mach: machine_mod.Machine) !void {
    if (mach.write_params_json) |f| {
        try f(mach.state, out, alloc);
    } else try out.appendSlice(alloc, "{}");
}

/// The song's groove and seed, and the project's own grooves (docs/28
/// §Groove), when they aren't the defaults.
fn appendGrooves(alloc: std.mem.Allocator, out: *std.ArrayList(u8), cx: *const groove_mod.Context) !void {
    if (cx.song != groove_mod.PICK_NONE or cx.seed != (groove_mod.Context{ .pool = cx.pool }).seed) {
        try out.appendSlice(alloc, ",\"groove\":{\"song\":");
        try appendJsonString(alloc, out, cx.pool.pickName(cx.song));
        try appendFmt(alloc, out, ",\"seed\":{d}}}", .{cx.seed});
    }
    if (cx.pool.count <= groove_mod.BUILTIN.len) return;
    try out.appendSlice(alloc, ",\"grooves\":[");
    for (cx.pool.slice()[groove_mod.BUILTIN.len..], 0..) |*g, i| {
        if (i > 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, "{\"name\":");
        try appendJsonString(alloc, out, g.name.get());
        try appendFmt(alloc, out, ",\"cycle\":{d},\"sub\":{d},\"cells\":[", .{ g.cycle, g.sub });
        const ncells: usize = if (g.isGroup()) 2 else 1;
        for (g.cells[0..ncells], 0..) |*cl, ci| {
            if (ci > 0) try out.append(alloc, ',');
            try appendFmt(alloc, out, "{{\"steps\":{d}", .{cl.steps});
            for ([_][]const u8{ "shift", "vel", "rand" }, [_]*const [groove_mod.MAX_STEPS]f32{ &cl.shift, &cl.vel, &cl.rand }) |key, arr| {
                try appendFmt(alloc, out, ",\"{s}\":[", .{key});
                for (arr[0..cl.steps], 0..) |v, k| {
                    if (k > 0) try out.append(alloc, ',');
                    try appendFmt(alloc, out, "{d}", .{v});
                }
                try out.append(alloc, ']');
            }
            try out.append(alloc, '}');
        }
        try out.appendSlice(alloc, "]}");
    }
    try out.append(alloc, ']');
}

fn applyGrooves(root: std.json.ObjectMap, cx: *groove_mod.Context) void {
    const pool = cx.pool;
    pool.reset();
    if (objGet(root, "grooves")) |v| if (v == .array) for (v.array.items) |gv| {
        if (gv != .object) continue;
        var g = groove_mod.Groove{ .name = groove_mod.Name.init(strOf(objGet(gv.object, "name")) orelse continue) };
        g.cycle = @floatCast(std.math.clamp(asF64(objGet(gv.object, "cycle") orelse .{ .float = 1 }), 0, 16));
        g.sub = @intFromFloat(std.math.clamp(asF64(objGet(gv.object, "sub") orelse .{ .float = 1 }), 1, 8));
        if (objGet(gv.object, "cells")) |cs| if (cs == .array) for (cs.array.items[0..@min(2, cs.array.items.len)], 0..) |cv, ci| {
            if (cv != .object) continue;
            const cl = &g.cells[ci];
            cl.steps = @intFromFloat(std.math.clamp(asF64(objGet(cv.object, "steps") orelse .{ .float = 2 }), 1, @as(f64, groove_mod.MAX_STEPS)));
            for ([_][]const u8{ "shift", "vel", "rand" }, [_]*[groove_mod.MAX_STEPS]f32{ &cl.shift, &cl.vel, &cl.rand }) |key, arr| {
                if (objGet(cv.object, key)) |av| if (av == .array) for (av.array.items[0..@min(cl.steps, av.array.items.len)], 0..) |x, k| {
                    arr[k] = @floatCast(asF64(x));
                };
            }
        };
        _ = pool.put(g) orelse break;
    };
    cx.song = groove_mod.PICK_NONE;
    cx.seed = (groove_mod.Context{ .pool = cx.pool }).seed;
    if (objGet(root, "groove")) |v| if (v == .object) {
        const p = pool.pickOf(strOf(objGet(v.object, "song")) orelse "");
        cx.song = if (p == groove_mod.PICK_FOLLOW) groove_mod.PICK_NONE else p;
        if (objGet(v.object, "seed")) |x| cx.seed = @intFromFloat(@max(0, asF64(x)));
    };
}

/// Locators, sections and END, each only when there are any.
fn appendMarkers(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mk: *const markers_mod.Markers) !void {
    if (mk.locator_n > 0) {
        try out.appendSlice(alloc, ",\"locators\":[");
        for (mk.locatorSlice(), 0..) |l, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendFmt(alloc, out, "{{\"beat\":{d},\"name\":", .{l.beat});
            try appendJsonString(alloc, out, l.name.get());
            try out.append(alloc, '}');
        }
        try out.append(alloc, ']');
    }
    if (mk.section_n > 0) {
        try out.appendSlice(alloc, ",\"sections\":[");
        for (mk.sectionSlice(), 0..) |sec, i| {
            if (i > 0) try out.append(alloc, ',');
            try appendFmt(alloc, out, "{{\"beat\":{d},\"name\":", .{sec.beat});
            try appendJsonString(alloc, out, sec.name.get());
            try appendFmt(alloc, out, ",\"color\":{d}", .{sec.color});
            if (sec.groove != groove_mod.PICK_FOLLOW) if (groove_mod.active) |cx| {
                try out.appendSlice(alloc, ",\"groove\":");
                try appendJsonString(alloc, out, cx.pool.pickName(sec.groove));
            };
            try out.append(alloc, '}');
        }
        try out.append(alloc, ']');
    }
    if (mk.end) |e| try appendFmt(alloc, out, ",\"end\":{d}", .{e});
}

fn applyMarkers(root: std.json.ObjectMap, mk: *markers_mod.Markers) void {
    mk.clear();
    if (objGet(root, "locators")) |v| if (v == .array) for (v.array.items) |lv| {
        if (lv != .object) continue;
        const beat = asF64(objGet(lv.object, "beat") orelse continue);
        _ = mk.addLocator(beat, strOf(objGet(lv.object, "name")) orelse "") orelse break;
    };
    if (objGet(root, "sections")) |v| if (v == .array) for (v.array.items) |sv| {
        if (sv != .object) continue;
        const beat = asF64(objGet(sv.object, "beat") orelse continue);
        const i = mk.addSection(beat, strOf(objGet(sv.object, "name")) orelse "") orelse break;
        if (objGet(sv.object, "color")) |cv| mk.sections[i].color = @intFromFloat(std.math.clamp(asF64(cv), 0, markers_mod.COLORS - 1));
        if (groove_mod.active) |cx| mk.sections[i].groove = cx.pool.pickOf(strOf(objGet(sv.object, "groove")) orelse "");
    };
    if (objGet(root, "end")) |e| if (asF64(e) > 0) {
        mk.end = asF64(e);
    };
}

pub fn appendJsonString(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(alloc, "\\\""),
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        else => if (ch < 0x20) {
            var b: [8]u8 = undefined;
            try out.appendSlice(alloc, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{ch}) catch "");
        } else try out.append(alloc, ch),
    };
    try out.append(alloc, '"');
}

/// Called before each track is built while `apply` runs, for a loading
/// display: `done` of `total` tracks built, `name` the next one's. Set
/// only around a project open (undo applies snapshots without it).
pub const Progress = struct {
    ctx: *anyopaque,
    step: *const fn (ctx: *anyopaque, done: usize, total: usize, name: []const u8) void,
};
pub var progress: ?Progress = null;

pub fn apply(
    alloc: std.mem.Allocator,
    data: []const u8,
    reg: *registry_mod.Registry,
    tracks_buf: []track_mod.Track,
    track_count: *usize,
    transport: *transport_mod.Transport,
    silent_machine: machine_mod.Machine,
) !void {
    return applyReusing(alloc, data, reg, tracks_buf, track_count, transport, silent_machine, null);
}

/// The live project that `applyReusing` may take unchanged tracks from
/// (undo and redo, which differ from the live project by one edit: the
/// machines of every other track needn't be built again, and building
/// them is what takes the time).
pub const Reuse = struct {
    /// The live tracks, and their project as parsed from `serialize`.
    old: []track_mod.Track,
    doc: std.json.Value,
    /// Set for each live track moved into the new project; the caller
    /// frees the rest.
    taken: [routing.MAX_TRACKS]bool = @splat(false),

    fn trackJson(self: *const Reuse, i: usize) ?std.json.Value {
        const tv = objGet(self.doc.object, "tracks") orelse return null;
        if (tv != .array or i >= tv.array.items.len) return null;
        return tv.array.items[i];
    }
};

/// Deep equality of two parsed documents written by `serialize`.
fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| {
            if (x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!jsonEql(p, q)) return false;
            return true;
        },
        .object => |x| {
            if (x.count() != b.object.count()) return false;
            var it = x.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse return false;
                if (!jsonEql(e.value_ptr.*, other)) return false;
            }
            return true;
        },
    };
}

pub fn applyReusing(
    alloc: std.mem.Allocator,
    data: []const u8,
    reg: *registry_mod.Registry,
    tracks_buf: []track_mod.Track,
    track_count: *usize,
    transport: *transport_mod.Transport,
    silent_machine: machine_mod.Machine,
    reuse: ?*Reuse,
) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return error.InvalidProject;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidProject;
    const root = parsed.value.object;
    // The format tag (docs/25 §Formats): another kind of slab file isn't a
    // project; a newer schema loads what this slab knows of it.
    if (objGet(root, "slab")) |k| if (k != .string or !std.mem.eql(u8, k.string, KIND)) return error.NotAProject;
    newer_schema = if (objGet(root, "schema")) |v| asF64(v) > SCHEMA else false;
    if (newer_schema) std.log.warn("project schema {d} is newer than this slab's {d}", .{ asF64(objGet(root, "schema").?), SCHEMA });

    if (objGet(root, "transport")) |tv| if (tv == .object) {
        const to = tv.object;
        var m = tempo_mod.TempoMap.constant(if (objGet(to, "bpm")) |b| asF64(b) else 120);
        m.points[0].ramp = if (objGet(to, "ramp")) |x| asBool(x) else false;
        if (objGet(to, "tempo")) |tv2| if (tv2 == .array) for (tv2.array.items) |pv| {
            if (pv != .object) continue;
            const beat = asF64(objGet(pv.object, "beat") orelse continue);
            if (!(beat > 0)) continue;
            const i = m.put(beat, asF64(objGet(pv.object, "bpm") orelse continue)) orelse break;
            m.points[i].ramp = if (objGet(pv.object, "ramp")) |x| asBool(x) else false;
        };
        m.rebuild();
        // Adopted at the next block (an undo may land while playing).
        transport.tempo.set(&m);
        if (objGet(to, "loop")) |lv| if (lv == .object) {
            const lo = lv.object;
            const st = if (objGet(lo, "start")) |x| asF64(x) else 0;
            const en = if (objGet(lo, "end")) |x| asF64(x) else 0;
            transport.setLoopBeats(st, en);
            transport.setLoopEnabled(if (objGet(lo, "on")) |x| asBool(x) else false);
        };
    };

    // Meter map: repopulate the store, or fall back to 4/4 for projects
    // saved before meter support. First point is forced to start_bar 0.
    if (active_meter) |st| {
        const ms = st.liveStore();
        ms.clear();
        if (objGet(root, "meter")) |mv| if (mv == .array) {
            for (mv.array.items) |pv| {
                if (pv != .object) continue;
                const po = pv.object;
                var groups: meter_mod.Groups = .{};
                if (objGet(po, "groups")) |gv| if (gv == .array) {
                    for (gv.array.items) |x| {
                        if (groups.len >= meter_mod.MAX_GROUPS) break;
                        const g = asF64(x);
                        if (!(g >= 1 and g <= 32)) break;
                        groups.v[groups.len] = @intFromFloat(g);
                        groups.len += 1;
                    }
                };
                const num: u8 = @intFromFloat(asF64(objGet(po, "num") orelse continue));
                const den: u8 = @intFromFloat(asF64(objGet(po, "den") orelse continue));
                const fib = if (objGet(po, "fibonacci")) |v| asBool(v) else false;
                ms.append(.{
                    .start_bar = if (ms.len == 0) 0 else @intFromFloat(asF64(objGet(po, "bar") orelse continue)),
                    .numerator = num,
                    .denominator = den,
                    .fibonacci = fib and den == 8 and switch (num) {
                        2, 3, 5, 8, 13 => true,
                        else => false,
                    },
                    .groups = groups,
                });
            }
        };
        if (ms.len == 0) ms.reset();
        st.commitImmediate();
    }
    // The grooves before the sections and tracks that name them.
    if (groove_mod.active) |cx| applyGrooves(root, cx);
    if (active_markers) |mk| applyMarkers(root, mk);

    for (tracks_buf[0..track_count.*]) |*t| t.deinit(alloc);
    track_count.* = 0;
    // Which new tracks were moved in from `reuse` (the caller still owns
    // those if this fails).
    var moved: [routing.MAX_TRACKS]bool = @splat(false);
    errdefer {
        for (tracks_buf[0..track_count.*], 0..) |*t, i| if (!moved[i]) t.deinit(alloc);
        track_count.* = 0;
    }

    const tracks_v = objGet(root, "tracks") orelse return;
    if (tracks_v != .array) return error.InvalidProject;
    if (tracks_v.array.items.len > tracks_buf.len) return error.TooManyTracks;

    for (tracks_v.array.items, 0..) |trk_v, i| {
        if (trk_v != .object) return error.InvalidProject;
        if (progress) |p| p.step(p.ctx, i, tracks_v.array.items.len, strOf(objGet(trk_v.object, "name")) orelse "");
        if (reuse) |r| if (i < r.old.len and i < moved.len and !r.taken[i]) if (r.trackJson(i)) |ov| if (jsonEql(ov, trk_v)) {
            tracks_buf[track_count.*] = r.old[i];
            r.taken[i] = true;
            moved[track_count.*] = true;
            track_count.* += 1;
            continue;
        };
        tracks_buf[track_count.*] = try parseTrack(alloc, reg, trk_v.object, silent_machine);
        track_count.* += 1;
    }
    sanitizeRouting(tracks_buf[0..track_count.*]);

    if (active_export) |st| {
        st.* = .{};
        if (objGet(root, "export")) |ev| if (ev == .object) export_settings.read(st, ev.object);
    }

    // Master bus — volume + effect chain into the registered master.
    if (active_master) |m| if (objGet(root, "master")) |mv| if (mv == .object) {
        const mo = mv.object;
        if (objGet(mo, "volume")) |x| m.setVolume(@floatCast(asF64(x)));
        if (objGet(mo, "pan")) |x| m.setPan(@floatCast(asF64(x)));
        m.subsonic.store(if (objGet(mo, "subsonic")) |x| asBool(x) else false, .monotonic);
        // The master outlives the load and the audio thread may still be
        // rendering its old chain (a fading switch plays one more chunk):
        // retire the effects, freed once audio adopts the new chain.
        const same = if (reuse) |r| if (objGet(r.doc.object, "master")) |old_mv| jsonEql(old_mv, mv) else false else false;
        if (!same) {
            while (m.effects.items.len > 0) try m.removeEffect(alloc, m.effects.items.len - 1);
            if (objGet(mo, "effects")) |ev| try applyEffects(alloc, reg, m, ev);
            m.publishMachines();
        }
    };
}

/// One track from its project object: machines instantiated, settings,
/// routing (unchecked: `sanitizeRouting` runs over the whole project),
/// automation and clips restored.
fn parseTrack(alloc: std.mem.Allocator, reg: *registry_mod.Registry, to: std.json.ObjectMap, silent_machine: machine_mod.Machine) !track_mod.Track {
    const name = strOf(objGet(to, "name")) orelse "";
    var color = c.rl.Color{ .r = 0, .g = 0, .b = 0, .a = 255 };
    if (objGet(to, "color")) |cv| if (cv == .array and cv.array.items.len >= 3) {
        color.r = asU8(cv.array.items[0]);
        color.g = asU8(cv.array.items[1]);
        color.b = asU8(cv.array.items[2]);
    };
    const volume: f32 = @floatCast(if (objGet(to, "volume")) |x| asF64(x) else 0.8);
    const pan_v: f32 = @floatCast(if (objGet(to, "pan")) |x| asF64(x) else 0.0);
    const mute = if (objGet(to, "mute")) |x| asBool(x) else false;
    const solo = if (objGet(to, "solo")) |x| asBool(x) else false;

    // Instrument — resolve by stable id, instantiate, restore settings.
    var mach = silent_machine;
    var machine_idx: ?u8 = null;
    if (objGet(to, "instrument")) |iv| if (iv == .object) {
        if (strOf(objGet(iv.object, "machine"))) |mid| {
            if (reg.findById(mid)) |idx| {
                mach = try reg.instantiate(idx);
                machine_idx = @intCast(idx);
                mach.restoreLegacySwitches(iv.object);
                if (objGet(iv.object, "params")) |pv| applyParams(mach, pv);
                if (objGet(iv.object, "assets")) |av| applyAssets(mach, av);
                if (objGet(iv.object, "zones")) |zv| if (mach.apply_zones_json) |f| f(mach.state, zv);
                if (objGet(iv.object, "unison")) |uv| if (mach.unison) |u| u.applyJson(uv);
                if (objGet(iv.object, "state")) |sv| if (mach.apply_state_json) |f| f(mach.state, sv);
                markPreset(mach, objGet(iv.object, "preset"));
            }
        }
    };

    var t = try track_mod.Track.init(alloc, name, color, mach);
    errdefer t.deinit(alloc);
    t.machine_idx = machine_idx;
    t.setVolume(volume);
    t.setPan(pan_v);
    t.mute.store(mute, .monotonic);
    t.solo.store(solo, .monotonic);
    if (strOf(objGet(to, "input"))) |txt| if (@TypeOf(t.rec_input).parse(txt)) |in| {
        t.rec_input = in;
    };
    // A device by name: one not connected now is kept, and plays again
    // when it's plugged in.
    if (strOf(objGet(to, "midi_in"))) |src_name| t.setMidiSource(src_name);
    if (strOf(objGet(to, "kind"))) |k| if (std.mem.eql(u8, k, "bus")) {
        t.kind = .bus;
    };
    if (objGet(to, "output")) |x| t.output = asTrackRef(x);
    if (objGet(to, "sends")) |sv| if (sv == .array) for (sv.array.items) |snd| {
        if (snd != .object) continue;
        const bus = asTrackRef(objGet(snd.object, "to") orelse continue);
        const lvl: f32 = @floatCast(if (objGet(snd.object, "level")) |x| asF64(x) else 1.0);
        const pre = if (objGet(snd.object, "pre")) |x| asBool(x) else false;
        t.addSend(bus, pre, lvl) catch break;
    };

    // Effect chain — instantiate by id, restore params + bypass.
    if (objGet(to, "effects")) |ev| try applyEffects(alloc, reg, &t, ev);
    if (objGet(to, "note_fx")) |nv| applyNoteFx(&t, nv);

    if (objGet(to, "automation")) |av| try applyLanes(alloc, &t, av);
    if (objGet(to, "show_automation")) |x| t.lanes_shown = asBool(x);
    if (objGet(to, "stem")) |x| t.stem = parseStem(x);
    t.time = .{};
    if (objGet(to, "time")) |tv| if (tv == .object) {
        if (objGet(tv.object, "meter")) |m| if (m == .array and m.array.items.len == 2) {
            t.time.num = @intFromFloat(std.math.clamp(asF64(m.array.items[0]), 1, 32));
            t.time.den = @intFromFloat(std.math.clamp(asF64(m.array.items[1]), 1, 32));
        };
        if (objGet(tv.object, "ratio")) |m| if (m == .array and m.array.items.len == 2) {
            t.time.p = @intFromFloat(std.math.clamp(asF64(m.array.items[0]), 1, 16));
            t.time.q = @intFromFloat(std.math.clamp(asF64(m.array.items[1]), 1, 16));
        };
    };
    t.freeze = null;
    if (objGet(to, "freeze")) |fv| if (fv == .object) if (active_pool) |p| {
        var rb: [storage.MAX_PATH]u8 = undefined;
        const path = storage.resolve(&rb, strOf(objGet(fv.object, "source")) orelse "");
        // A missing file thaws the track: its machines play.
        if (path.len > 0) if (p.loadFile(path)) |src| {
            const hash = std.fmt.parseInt(u64, strOf(objGet(fv.object, "hash")) orelse "0", 16) catch 0;
            t.freeze = .{ .source = src, .hash = hash };
        } else |_| {};
    };
    t.groove = .{};
    if (objGet(to, "groove")) |gv| if (gv == .object) if (groove_mod.active) |cx| {
        t.groove.pick = cx.pool.pickOf(strOf(objGet(gv.object, "name")) orelse "");
        if (objGet(gv.object, "amount")) |x| t.groove.amount = @floatCast(std.math.clamp(asF64(x), 0, 1));
        if (objGet(gv.object, "shift_ms")) |x| t.groove.shift_ms = @floatCast(std.math.clamp(asF64(x), -50, 50));
    };

    // Clips.
    if (objGet(to, "clips")) |cv| if (cv == .array) {
        for (cv.array.items) |clv| {
            if (clv != .object) continue;
            try applyClip(alloc, &t, clv.object);
        }
    };
    if (objGet(to, "folded")) |x| t.folded = asBool(x);
    return t;
}

/// A copy of `tracks[ti]` with fresh machines, made by writing the
/// project out and reading that one track back. Its routing references
/// are the original's, unchecked.
pub fn cloneTrack(
    alloc: std.mem.Allocator,
    tracks: []track_mod.Track,
    ti: usize,
    transport: *const transport_mod.Transport,
    reg: *registry_mod.Registry,
    silent_machine: machine_mod.Machine,
) !track_mod.Track {
    const data = try serialize(alloc, tracks, transport);
    defer alloc.free(data);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return error.InvalidProject;
    defer parsed.deinit();
    const tracks_v = objGet(parsed.value.object, "tracks") orelse return error.InvalidProject;
    if (tracks_v != .array or ti >= tracks_v.array.items.len or tracks_v.array.items[ti] != .object) return error.InvalidProject;
    return parseTrack(alloc, reg, tracks_v.array.items[ti].object, silent_machine);
}

// Restore an effect chain (instantiate by id, restore params + bypass) onto a
// track. Shared by audio tracks and the master bus.
fn applyEffects(alloc: std.mem.Allocator, reg: *registry_mod.Registry, t: *track_mod.Track, ev: std.json.Value) !void {
    if (ev != .array) return;
    for (ev.array.items) |fxv| {
        if (fxv != .object) continue;
        const fo = fxv.object;
        const mid = strOf(objGet(fo, "machine")) orelse continue;
        const idx = reg.findById(mid) orelse continue;
        const fxmach = reg.instantiate(idx) catch continue;
        fxmach.reset(fxmach.state);
        try t.addEffect(alloc, fxmach, @intCast(idx));
        fxmach.restoreLegacySwitches(fo);
        if (objGet(fo, "params")) |pv| applyParams(fxmach, pv);
        if (objGet(fo, "assets")) |av| applyAssets(fxmach, av);
        if (objGet(fo, "state")) |sv| if (fxmach.apply_state_json) |f| f(fxmach.state, sv);
        markPreset(fxmach, objGet(fo, "preset"));
        if (objGet(fo, "bypass")) |bv| if (asBool(bv)) t.toggleEffectBypass(t.effects.items.len - 1);
        if (objGet(fo, "key")) |kv| t.effects.items[t.effects.items.len - 1].key = asTrackRef(kv);
    }
}

/// A track index from the file, or routing.NONE when it isn't one.
fn asTrackRef(v: std.json.Value) u8 {
    const f = asF64(v);
    if (!(f >= 0 and f < routing.MAX_TRACKS)) return routing.NONE;
    return @intFromFloat(f);
}

/// Drop routing a file can't mean (docs/23 §Project format): outputs and
/// sends to anything but another bus, duplicate sends, keys from a missing
/// track or the track itself, and anything closing a cycle. Edges are added
/// back in track order, so the first of two conflicting ones wins.
fn sanitizeRouting(tracks: []track_mod.Track) void {
    var nodes: [routing.MAX_TRACKS]routing.Node = undefined;
    const n = tracks.len;
    for (tracks, 0..) |*t, i| nodes[i] = .{ .is_bus = t.isBus() };
    for (tracks, 0..) |*t, i| {
        const self_idx: u8 = @intCast(i);
        if (t.output != routing.NONE) {
            if (isBusRef(tracks, t.output, i) and !routing.Routing.build(nodes[0..n]).wouldCycle(self_idx, t.output)) {
                nodes[i].output = t.output;
            } else {
                std.log.warn("project: track {d} output {d} dropped", .{ i, t.output });
                t.output = routing.NONE;
            }
        }
        var k: usize = 0;
        while (k < t.send_count) {
            const bus = t.sends[k].bus;
            const dup = for (t.sends[0..k]) |s| {
                if (s.bus == bus) break true;
            } else false;
            if (!dup and isBusRef(tracks, bus, i) and !routing.Routing.build(nodes[0..n]).wouldCycle(self_idx, bus)) {
                nodes[i].sends[nodes[i].send_count] = .{ .bus = bus, .pre = t.sends[k].pre };
                nodes[i].send_count += 1;
                k += 1;
            } else {
                std.log.warn("project: track {d} send to {d} dropped", .{ i, bus });
                t.removeSend(k);
            }
        }
        for (t.effects.items) |*fx| {
            if (fx.key == routing.NONE) continue;
            if (fx.key < n and fx.key != i and nodes[i].key_count < routing.MAX_KEYS and
                !routing.Routing.build(nodes[0..n]).wouldCycle(fx.key, self_idx))
            {
                nodes[i].keys[nodes[i].key_count] = .{ .fx_uid = fx.uid, .src = fx.key };
                nodes[i].key_count += 1;
            } else {
                std.log.warn("project: track {d} key from {d} dropped", .{ i, fx.key });
                fx.key = routing.NONE;
            }
        }
    }
}

fn isBusRef(tracks: []const track_mod.Track, target: u8, self_idx: usize) bool {
    return target < tracks.len and target != self_idx and tracks[target].isBus();
}

// ── JSON value helpers ───────────────────────────────────────────────

fn objGet(obj: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    return obj.get(key);
}

fn asF64(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        .bool => |b| if (b) 1 else 0,
        else => 0,
    };
}

fn asU8(v: std.json.Value) u8 {
    const f = asF64(v);
    if (f <= 0) return 0;
    if (f >= 255) return 255;
    return @intFromFloat(f);
}

fn asBool(v: std.json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        else => false,
    };
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

// `,"assets":{...}` when the machine has loaded files (a sampler's keymap).
fn appendAssets(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mach: machine_mod.Machine) !void {
    const f = mach.write_assets_json orelse return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try f(mach.state, &body, alloc);
    if (body.items.len == 0) return;
    try out.appendSlice(alloc, ",\"assets\":");
    try out.appendSlice(alloc, body.items);
}

// `,"zones":{...}` when a sampler has per-zone edits.
fn appendZones(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mach: machine_mod.Machine) !void {
    const f = mach.write_zones_json orelse return;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try f(mach.state, &body, alloc);
    if (body.items.len == 0) return;
    try out.appendSlice(alloc, ",\"zones\":");
    try out.appendSlice(alloc, body.items);
}

// `,"unison":{...}` when the instrument stacks voices (docs/08 §Unison).
fn appendUnison(alloc: std.mem.Allocator, out: *std.ArrayList(u8), mach: machine_mod.Machine) !void {
    const u = mach.unison orelse return;
    if (u.isDefault()) return;
    try out.appendSlice(alloc, ",\"unison\":");
    try u.writeJson(out, alloc);
}

// A missing file keeps the machine's default, like a missing clip source.
fn applyAssets(mach: machine_mod.Machine, assets: std.json.Value) void {
    if (assets != .object) return;
    const load = mach.load_asset orelse return;
    var it = assets.object.iterator();
    while (it.next()) |kv| if (strOf(kv.value_ptr.*)) |path| {
        _ = load(mach.state, kv.key_ptr.*, path);
    };
}

fn applyParams(mach: machine_mod.Machine, params: std.json.Value) void {
    if (params != .object) return;
    const set = mach.set_param orelse return;
    var it = params.object.iterator();
    while (it.next()) |kv| set(mach.state, kv.key_ptr.*, asF64(kv.value_ptr.*));
}

fn applyClip(alloc: std.mem.Allocator, t: *track_mod.Track, co: std.json.ObjectMap) !void {
    const ctype = strOf(objGet(co, "type")) orelse "note";
    const name = strOf(objGet(co, "name")) orelse "";
    const start = if (objGet(co, "start")) |x| asF64(x) else 0;
    const len = if (objGet(co, "len")) |x| asF64(x) else 0;

    if (std.mem.eql(u8, ctype, "audio")) {
        var rb: [storage.MAX_PATH]u8 = undefined;
        const src_path = storage.resolve(&rb, strOf(objGet(co, "source")) orelse "");
        // A missing/failed source still keeps the clip (plays silent) so the
        // document round-trips losslessly.
        const source: u32 = if (src_path.len > 0)
            (if (active_pool) |p| (p.loadFile(src_path) catch 0) else 0)
        else
            0;
        var aclip = clip_mod.Clip.initAudio(name, start, len, source);
        errdefer aclip.deinit(alloc);
        aclip.audio.gain = @floatCast(if (objGet(co, "gain")) |x| asF64(x) else 1.0);
        aclip.audio.start_sec = if (objGet(co, "start_sec")) |x| asF64(x) else 0;
        aclip.audio.dur_sec = if (objGet(co, "dur_sec")) |x| asF64(x) else 0;
        aclip.audio.fade_in_sec = if (objGet(co, "fade_in")) |x| asF64(x) else 0;
        aclip.audio.fade_out_sec = if (objGet(co, "fade_out")) |x| asF64(x) else 0;
        aclip.audio.reversed = if (objGet(co, "reversed")) |x| x == .bool and x.bool else false;
        aclip.muted = if (objGet(co, "muted")) |x| x == .bool and x.bool else false;
        readIdentity(&aclip, co);
        if (objGet(co, "warp")) |wv| if (wv == .object) {
            const wo = wv.object;
            aclip.audio.mode = warp_mod.Mode.parse(strOf(objGet(wo, "mode")) orelse "") orelse .tape;
            aclip.audio.offset_beats = if (objGet(wo, "offset")) |x| asF64(x) else 0;
            aclip.audio.preserve = warp_mod.parseEnum(warp_mod.Preserve, strOf(objGet(wo, "preserve")) orelse "") orelse .hits;
            aclip.audio.gap = warp_mod.parseEnum(warp_mod.Gap, strOf(objGet(wo, "gap")) orelse "") orelse .cut;
            aclip.audio.decay = if (objGet(wo, "decay")) |x| asU8(x) else 100;
            aclip.audio.grain_ms = if (objGet(wo, "grain")) |x| std.math.clamp(asU8(x), 10, 80) else 40;
            aclip.audio.smear_size = if (objGet(wo, "size")) |x| @min(asU8(x), 3) else 1;
            aclip.audio.transpose = if (objGet(wo, "transpose")) |x| @intFromFloat(std.math.clamp(asF64(x), -48, 48)) else 0;
            aclip.audio.fine = if (objGet(wo, "fine")) |x| @intFromFloat(std.math.clamp(asF64(x), -50, 50)) else 0;
            if (objGet(wo, "markers")) |mv| if (mv == .array) for (mv.array.items) |pv| {
                if (pv != .array or pv.array.items.len < 2) continue;
                try aclip.warp_markers.append(alloc, .{ .sec = asF64(pv.array.items[0]), .beat = asF64(pv.array.items[1]) });
            };
            // A map that isn't one plays as its window.
            aclip.audio.warp = warp_mod.valid(aclip.warp_markers.items);
        };
        if (objGet(co, "tune_edits")) |ev| if (ev == .array) for (ev.array.items) |pv| {
            if (pv != .array or pv.array.items.len != 4) continue;
            const a = pv.array.items;
            const s = asF64(a[0]);
            const end = asF64(a[1]);
            const target = asF64(a[2]);
            const db = asF64(a[3]);
            if (!(s >= 0 and end > s and end <= 4294967295 and target >= 0 and target <= 127 and db >= -24 and db <= 12)) continue;
            try tune_mod.put(alloc, &aclip.tune_edits, .{ .start = @intFromFloat(s), .end = @intFromFloat(end), .target = @intFromFloat(target), .db = @intFromFloat(db) });
        };
        if (objGet(co, "vocal_level")) |lv| if (lv == .object) {
            const level = &aclip.audio.level;
            level.on = true;
            if (objGet(lv.object, "amount")) |v| level.amount = @intFromFloat(std.math.clamp(asF64(v), 0, 100));
            if (objGet(lv.object, "limit")) |v| level.limit = @intFromFloat(std.math.clamp(asF64(v), 0, 12));
            if (active_pool) |p| p.requestPitch(source);
        };
        if (objGet(co, "tune")) |tv| if (tv == .object and !aclip.audio.reversed) {
            const to = tv.object;
            const tn = &aclip.audio.tune;
            tn.on = true;
            const ks = strOf(objGet(to, "key")) orelse "C";
            for (tune_mod.KEYS, 0..) |k, i| if (std.mem.eql(u8, k, ks)) {
                tn.key = @intCast(i);
            };
            tn.scale = warp_mod.parseEnum(tune_mod.Scale, strOf(objGet(to, "scale")) orelse "") orelse .chromatic;
            tn.speed_ms = if (objGet(to, "speed")) |x| @intFromFloat(std.math.clamp(asF64(x), 0, tune_mod.MAX_SPEED_MS)) else 20;
            tn.humanize = if (objGet(to, "humanize")) |x| @min(asU8(x), 100) else 0;
            tn.formant = if (objGet(to, "formant")) |x| @intFromFloat(std.math.clamp(asF64(x), -tune_mod.MAX_FORMANT, tune_mod.MAX_FORMANT)) else 0;
            // Its pitch, found while the project opens.
            if (active_pool) |p| p.requestPitch(source);
        };
        try t.addClip(alloc, aclip);
        return;
    }

    var clip = clip_mod.Clip.init(name, start, len);
    errdefer clip.deinit(alloc);
    clip.muted = if (objGet(co, "muted")) |x| x == .bool and x.bool else false;
    readIdentity(&clip, co);
    if (objGet(co, "notes")) |nv| if (nv == .array) {
        for (nv.array.items) |note_v| {
            if (note_v != .object) continue;
            const no = note_v.object;
            var note = clip_mod.Note{
                .pitch = asU8(objGet(no, "pitch") orelse continue),
                .start_beat = if (objGet(no, "start")) |x| asF64(x) else 0,
                .length_beats = if (objGet(no, "len")) |x| asF64(x) else 0,
                .velocity = asU8(objGet(no, "vel") orelse continue),
                .chance = if (objGet(no, "chance")) |v| @intFromFloat(std.math.clamp(asF64(v), 0, 100)) else 100,
                .chance_link = if (objGet(no, "chance_link")) |v| v == .bool and v.bool else false,
            };
            if (objGet(no, "expr")) |ev| if (ev == .object) {
                if (objGet(ev.object, "pitch")) |pv| if (pv == .array) {
                    for (pv.array.items) |ptv| {
                        const pt = parsePoint(ptv) orelse continue;
                        _ = note.addBend(pt);
                    }
                };
                inline for (@typeInfo(clip_mod.ExprDim).@"enum".field_names) |dim_name| {
                    const d = @field(clip_mod.ExprDim, dim_name);
                    const rg = clip_mod.dimRange(d);
                    if (objGet(ev.object, dim_name)) |pv| if (pv == .array) {
                        for (pv.array.items) |ptv| {
                            const pt = parsePoint(ptv) orelse continue;
                            _ = note.dim(d).add(pt, rg.lo, rg.hi);
                        }
                    };
                }
            };
            try clip.addNote(alloc, note);
        }
    };
    if (objGet(co, "automation")) |av| try applyLaneList(alloc, t, &clip.lanes, av);
    try t.addClip(alloc, clip);
}

fn appendFmt(alloc: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(s);
    try out.appendSlice(alloc, s);
}

fn testRender(_: *anyopaque, _: *const machine_mod.MachineCtx, l: []f32, r: []f32) void {
    @memset(l, 0);
    @memset(r, 0);
}

fn testReset(_: *anyopaque) void {}
fn testDraw(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/geom.zig").Rect) void {}

var test_machine_state: u8 = 0;
const test_machine = machine_mod.Machine{
    .name = "(test)",
    .state = &test_machine_state,
    .render = testRender,
    .draw_panel = testDraw,
    .reset = testReset,
};

test "project snapshot round-trips tracks clips notes and loop" {
    const alloc = std.testing.allocator;

    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    transport.setBpm(132.5);
    {
        const m = transport.tempo.edit();
        _ = m.put(16, 90);
        m.points[1].ramp = true;
        _ = m.put(32, 150);
        transport.tempo.publish();
    }
    transport.setLoopBeats(1.0, 9.0);

    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Track 1", .{ .r = 10, .g = 20, .b = 30, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[0].setVolume(0.625);
    tracks[0].mute.store(true, .monotonic);
    tracks[0].stem = .{ .on = false, .channels = 2 };
    tracks[0].rec_input = .{ .first = 2, .stereo = true };
    tracks[0].setMidiSource("undertone \"drums\"");
    var xs = export_settings.Settings{};
    xs.recipe.container = .flac;
    xs.artist.set("nooga");
    setExportSettings(&xs);
    defer active_export = null;
    var clip = clip_mod.Clip.init("Clip A", 2.0, 4.0);
    clip.muted = true;
    try clip.addNote(alloc, .{ .pitch = 64, .start_beat = 0.5, .length_beats = 1.25, .velocity = 91, .chance = 37, .chance_link = true });
    try tracks[0].addClip(alloc, clip);

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var loaded_transport: transport_mod.Transport = .{};
    loaded_transport.sample_rate = 48_000;
    var loaded_buf: [2]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &loaded_transport, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), loaded_count);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"input\":\"3-4\"") != null);
    try std.testing.expectEqual(tracks[0].rec_input, loaded_buf[0].rec_input);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"midi_in\":\"undertone \\\"drums\\\"\"") != null);
    try std.testing.expectEqualStrings("undertone \"drums\"", loaded_buf[0].midiSource());
    try std.testing.expectEqualStrings("Track 1", loaded_buf[0].name());
    try std.testing.expectEqual(@as(u8, 10), loaded_buf[0].color.r);
    try std.testing.expectEqual(true, loaded_buf[0].mute.load(.monotonic));
    try std.testing.expectApproxEqAbs(@as(f32, 0.625), loaded_buf[0].volume(), 0.0001);
    try std.testing.expectEqual(@as(usize, 1), loaded_buf[0].clips.items.len);
    try std.testing.expectEqualStrings("Clip A", loaded_buf[0].clips.items[0].name());
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), loaded_buf[0].clips.items[0].start_beat, 0.0001);
    try std.testing.expect(loaded_buf[0].clips.items[0].muted);
    try std.testing.expectEqual(@as(usize, 1), loaded_buf[0].clips.items[0].notes().len);
    try std.testing.expectEqual(@as(u8, 64), loaded_buf[0].clips.items[0].notes()[0].pitch);
    try std.testing.expectEqual(@as(u8, 37), loaded_buf[0].clips.items[0].notes()[0].chance);
    try std.testing.expect(loaded_buf[0].clips.items[0].notes()[0].chance_link);
    try std.testing.expectEqual(@as(u8, 91), loaded_buf[0].clips.items[0].notes()[0].velocity);
    try std.testing.expectEqual(true, loaded_transport.loopEnabled());
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), loaded_transport.loopStartBeats(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 9.0), loaded_transport.loopEndBeats(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 132.5), loaded_transport.bpm(), 0.001);
    try std.testing.expect(loaded_transport.map().eql(transport.map()));
    try std.testing.expectEqual(track_mod.StemPlan{ .on = false, .channels = 2 }, loaded_buf[0].stem);
    // The export settings come back; a project without them gets defaults.
    xs = .{};
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &loaded_transport, test_machine);
    try std.testing.expectEqual(export_mod_test.Container.flac, xs.recipe.container);
    try std.testing.expectEqualStrings("nooga", xs.artist.get());
    try apply(alloc, "{\"tracks\":[]}", &reg, loaded_buf[0..], &loaded_count, &loaded_transport, test_machine);
    try std.testing.expectEqualStrings("", xs.artist.get());
}

test "a track's note slot round-trips; a track without one stays without" {
    const alloc = std.testing.allocator;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Arp", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
        try track_mod.Track.init(alloc, "Plain", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    const a = tracks[0].note_fx;
    a.present.store(1, .monotonic);
    a.mode.store(@intFromEnum(arp_mod.Mode.converge), .monotonic);
    a.rate.store(3, .monotonic);
    a.octaves.store(3, .monotonic);
    arp_mod.Arp.setF(&a.gate_bits, 0.25);
    arp_mod.Arp.setF(&a.swing_bits, 0.5);
    a.latch.store(1, .monotonic);
    a.steps.store(7, .monotonic);
    a.setCell(2, .rest);
    a.setCell(5, .accent);

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var loaded_transport: transport_mod.Transport = .{};
    loaded_transport.sample_rate = 48_000;
    var loaded: [2]track_mod.Track = undefined;
    var count: usize = 0;
    try apply(alloc, bytes, &reg, loaded[0..], &count, &loaded_transport, test_machine);
    defer for (loaded[0..count]) |*t| t.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), count);
    const b = loaded[0].note_fx;
    try std.testing.expectEqual(@as(u32, 1), b.present.load(.monotonic));
    try std.testing.expectEqual(@as(u32, @intFromEnum(arp_mod.Mode.converge)), b.mode.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 3), b.rate.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 3), b.octaves.load(.monotonic));
    try std.testing.expectEqual(@as(f32, 0.25), arp_mod.Arp.getF(&b.gate_bits));
    try std.testing.expectEqual(@as(f32, 0.5), arp_mod.Arp.getF(&b.swing_bits));
    try std.testing.expectEqual(@as(u32, 1), b.latch.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 7), b.steps.load(.monotonic));
    try std.testing.expectEqual(arp_mod.Cell.rest, b.cell(2));
    try std.testing.expectEqual(arp_mod.Cell.accent, b.cell(5));
    try std.testing.expectEqual(arp_mod.Cell.note, b.cell(0));
    try std.testing.expectEqual(@as(u32, 0), loaded[1].note_fx.present.load(.monotonic));
}

const export_mod_test = @import("export.zig");

test "a clip saved as a .slabclip comes back on another track where it's put; a package's audio is copied to the library" {
    const alloc = std.testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [storage.MAX_PATH]u8 = undefined;
    var root_buf: [storage.MAX_PATH]u8 = undefined;
    const root = storage.absolute(&root_buf, try std.fmt.bufPrint(&rb, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    var hb: [storage.MAX_PATH]u8 = undefined;
    const home = try std.mem.printSentinel(&hb, "{s}/home", .{root}, 0);
    _ = setenv("SLAB_HOME", home.ptr, 1);
    defer _ = unsetenv("SLAB_HOME");

    var a = try track_mod.Track.init(alloc, "A", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine);
    defer a.deinit(alloc);
    var b = try track_mod.Track.init(alloc, "B", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine);
    defer b.deinit(alloc);

    // A note clip with a bent note.
    var nc = clip_mod.Clip.init("riff", 8, 4);
    var note = clip_mod.Note{ .pitch = 60, .start_beat = 0.5, .length_beats = 1, .velocity = 90 };
    _ = note.addBend(.{ .beat = 0.5, .value = 2 });
    try nc.addNote(alloc, note);
    try a.addClip(alloc, nc);
    const bytes = try clipFile(alloc, &a, &a.clips.items[0]);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "{\"slab\":\"clip\",\"schema\":1,"));
    try insertClipFile(alloc, &b, bytes, 16);
    const got = &b.clips.items[0];
    try std.testing.expectEqualStrings("riff", got.name());
    try std.testing.expectEqual(@as(f64, 16), got.start_beat);
    try std.testing.expectEqual(@as(f64, 4), got.length_beats);
    try std.testing.expectEqual(@as(u8, 90), got.notes()[0].velocity);
    try std.testing.expectEqual(@as(usize, 1), got.notes()[0].bendPoints().len);

    // An audio clip whose file lives in the project's package.
    var pkb: [storage.MAX_PATH]u8 = undefined;
    const pkg = try std.fmt.bufPrint(&pkb, "{s}/Song.slab", .{root});
    try package.prepare(pkg);
    var db: [storage.MAX_PATH]u8 = undefined;
    defer storage.setProject(null);
    storage.setProject(package.docPath(&db, pkg));
    const wav_bytes = try readFile(alloc, "machines/sampler/assets/default.wav");
    defer alloc.free(wav_bytes);
    var wb: [storage.MAX_PATH]u8 = undefined;
    const take = try std.fmt.bufPrint(&wb, "{s}/audio/take-001.wav", .{pkg});
    storage.makeParents(std.fs.path.dirname(take).?);
    try writeFile(alloc, take, wav_bytes);
    const src = try pool.loadFile(take);
    try a.addClip(alloc, clip_mod.Clip.initAudio("take", 0, 2, src));
    const abytes = try clipFile(alloc, &a, &a.clips.items[1]);
    defer alloc.free(abytes);
    try std.testing.expect(std.mem.indexOf(u8, abytes, "\"source\":\"user:Samples/take-001.wav\"") != null);
    var cb: [storage.MAX_PATH]u8 = undefined;
    try std.testing.expect(package.exists(try std.fmt.bufPrint(&cb, "{s}/Samples/take-001.wav", .{home})));

    // Not a clip: refused.
    try std.testing.expectError(error.NotAClip, insertClipFile(alloc, &b, "{\"slab\":\"preset\",\"clip\":{}}", 0));
}

test "a project saved as a package carries the outside sample it loaded, and loads from it" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/sampler/sampler.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    // The test's files sit in the repo, which a dev build takes for the
    // factory: give the factory a folder of its own.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [storage.MAX_PATH]u8 = undefined;
    var root_buf: [storage.MAX_PATH]u8 = undefined;
    const root_rel = try std.fmt.bufPrint(&rb, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const root = storage.absolute(&root_buf, root_rel);
    var fb: [storage.MAX_PATH]u8 = undefined;
    const fac = try std.mem.printSentinel(&fb, "{s}/factory", .{root}, 0);
    storage.makeParents(fac);
    _ = setenv("SLAB_FACTORY", fac.ptr, 1);
    defer _ = unsetenv("SLAB_FACTORY");

    // An outside sample.
    const bundled = try readFile(alloc, "machines/sampler/assets/default.wav");
    defer alloc.free(bundled);
    var ob: [storage.MAX_PATH]u8 = undefined;
    const outside = try std.fmt.bufPrint(&ob, "{s}/elsewhere/pluck.wav", .{root});
    storage.makeParents(std.fs.path.dirname(outside).?);
    try writeFile(alloc, outside, bundled);

    const idx = reg.findById("sampler").?;
    const inst = try reg.instantiate(idx);
    try std.testing.expect(inst.load_asset.?(inst.state, "smp", outside));
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Pluck", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, inst),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[0].machine_idx = @intCast(idx);

    // Save as the app does.
    var kb: [storage.MAX_PATH]u8 = undefined;
    const pkg = try std.fmt.bufPrint(&kb, "{s}/Song.slab", .{root});
    try package.prepare(pkg);
    var db: [storage.MAX_PATH]u8 = undefined;
    defer storage.setProject(null);
    storage.setProject(package.docPath(&db, pkg));
    storage.beginProjectSave();
    const snap = serialize(alloc, tracks[0..], &transport);
    storage.endProjectSave();
    const snapshot = try snap;
    defer alloc.free(snapshot);
    var rep = package.Report{};
    const doc = try package.collect(alloc, pkg, snapshot, .{}, &rep);
    defer alloc.free(doc);
    try package.writeDoc(pkg, doc);
    try std.testing.expectEqual(@as(usize, 1), rep.copied);
    try std.testing.expect(std.mem.indexOf(u8, doc, "\"smp\":\"samples/pluck.wav\"") != null);

    // The original goes; the package still loads whole.
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlink(try std.mem.printSentinel(&ob, "{s}/elsewhere/pluck.wav", .{root}, 0)));
    const bytes = try readFile(alloc, pkg);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), package.missing(alloc, bytes).count);
    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    try loaded_buf[0].machine.write_assets_json.?(loaded_buf[0].machine.state, &got, alloc);
    var want_buf: [storage.MAX_PATH]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{{\"smp\":\"{s}/samples/pluck.wav\"}}", .{pkg});
    try std.testing.expectEqualStrings(want, got.items);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "JSON project round-trips a sampler's loaded keymap path" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/sampler/sampler.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const idx = reg.findById("sampler").?;
    const inst = try reg.instantiate(idx);
    // The bundled folder, loaded as a kit: a path other than the default.
    try std.testing.expect(inst.load_asset.?(inst.state, "smp", "machines/sampler/assets"));
    var maps = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"default":{"map":[[45,77,32,115,55]]}}
    , .{});
    defer maps.deinit();
    inst.apply_zones_json.?(inst.state, maps.value);
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Kit", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, inst),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[0].machine_idx = @intCast(idx);

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"assets\":{\"smp\":\"factory:machines/sampler/assets\"}") != null);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    try loaded_buf[0].machine.write_assets_json.?(loaded_buf[0].machine.state, &got, alloc);
    try std.testing.expectEqualStrings("{\"smp\":\"factory:machines/sampler/assets\"}", got.items);
    got.clearRetainingCapacity();
    try loaded_buf[0].machine.write_zones_json.?(loaded_buf[0].machine.state, &got, alloc);
    try std.testing.expect(std.mem.indexOf(u8, got.items, "\"map\":[[45,77,32,115,55]]") != null);
}

test "JSON project round-trips an effect's loaded assets" {
    // Any machine in an effect slot keeps its files (docs/42 §Files): the
    // sampler stands in for an effect that loads one.
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/sampler/sampler.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const idx = reg.findById("sampler").?;
    const fx = try reg.instantiate(idx);
    try std.testing.expect(fx.load_asset.?(fx.state, "smp", "machines/sampler/assets"));
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Fx", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    try tracks[0].addEffect(alloc, fx, @intCast(idx));

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"assets\":{\"smp\":\"factory:machines/sampler/assets\"}") != null);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded_buf[0].effects.items.len);
    const m = loaded_buf[0].effects.items[0].mach;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    try m.write_assets_json.?(m.state, &got, alloc);
    try std.testing.expectEqualStrings("{\"smp\":\"factory:machines/sampler/assets\"}", got.items);
}

test "JSON project round-trips an FX Rack in an effect slot, lanes and inserts" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/sat2/sat2.fy");
    try reg.loadNative();
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const idx = reg.findById("fxrack").?;
    const fx = try reg.instantiate(idx);
    const rk: *rack_mod.Rack = @ptrCast(@alignCast(fx.state));
    _ = try rk.addLane(null);
    _ = try rk.addLane(reg.findById("sat2").?);
    rk.lanes[1].level_db = -6;
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Fx", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    try tracks[0].addEffect(alloc, fx, @intCast(idx));

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"machine\":\"fxrack\"") != null);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    const got: *rack_mod.Rack = @ptrCast(@alignCast(loaded_buf[0].effects.items[0].mach.state));
    try std.testing.expectEqual(@as(usize, 2), got.count);
    try std.testing.expectEqual(@as(usize, 1), got.lanes[1].effects.items.len);
    try std.testing.expectEqual(@as(f32, -6), got.lanes[1].level_db);
}

test "automation inside a rack round-trips by lane and place: fx0/2.1:<id>" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/sat2/sat2.fy");
    try reg.loadNative();
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const idx = reg.findById("fxrack").?;
    const fx = try reg.instantiate(idx);
    const rk: *rack_mod.Rack = @ptrCast(@alignCast(fx.state));
    _ = try rk.addLane(null);
    _ = try rk.addLane(reg.findById("sat2").?);
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Fx", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    try tracks[0].addEffect(alloc, fx, @intCast(idx));
    const step = automation.Step{ .lane = rk.lanes[1].uid, .slot = rk.lanes[1].effects.items[0].uid };
    const target = automation.Target.control(.fx, tracks[0].effects.items[0].uid, "sat-drive").inside(automation.Path.plus(.{}, step));
    try std.testing.expect(tracks[0].targetMachine(target) != null);
    const lane = try tracks[0].laneFor(alloc, target, false);
    _ = try lane.insert(alloc, .{ .beat = 0, .value = 0.25 });
    _ = try lane.insert(alloc, .{ .beat = 4, .value = 0.75 });

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"target\":\"fx0/2.1:sat-drive\"") != null);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    const lt0 = &loaded_buf[0];
    try std.testing.expectEqual(@as(usize, 1), lt0.lanes.items.len);
    const back = lt0.lanes.items[0];
    try std.testing.expectEqual(@as(u8, 1), back.target.path.len);
    const got: *rack_mod.Rack = @ptrCast(@alignCast(lt0.effects.items[0].mach.state));
    try std.testing.expectEqual(got.lanes[1].effects.items[0].mach.state, lt0.targetMachine(back.target).?.state);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), back.points.items[1].value, 1e-5);
}

test "JSON project round-trips instrument-by-id, settings, and effect chain" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/ms20/ms20.fy");
    try reg.loadFyMachine("machines/delay2/delay2.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const ms20_idx = reg.findById("ms20").?;
    const inst = try reg.instantiate(ms20_idx);
    inst.set_param.?(inst.state, "cutoff", 250.0);
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Lead", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, inst),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[0].machine_idx = @intCast(ms20_idx);
    const delay_idx = reg.findById("delay2").?;
    const fx = try reg.instantiate(delay_idx);
    fx.reset(fx.state);
    fx.apply_preset.?(fx.state, 1);
    const fx_preset = fx.current_preset.?(fx.state);
    try tracks[0].addEffect(alloc, fx, @intCast(delay_idx));
    tracks[0].toggleEffectBypass(0); // bypassed

    // Capture the source instrument's settings for an exact comparison.
    var src_params: std.ArrayList(u8) = .empty;
    defer src_params.deinit(alloc);
    try inst.write_params_json.?(inst.state, &src_params, alloc);

    // Master bus — non-default volume + a bypassed effect.
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    master.setVolume(0.5);
    const mfx = try reg.instantiate(delay_idx);
    mfx.reset(mfx.state);
    try master.addEffect(alloc, mfx, @intCast(delay_idx));
    master.toggleEffectBypass(0);
    master.subsonic.store(true, .monotonic);

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    // The master is restored in place: clear it so the load must set it.
    master.subsonic.store(false, .monotonic);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), loaded_count);
    const lt0 = &loaded_buf[0];
    // Instrument resolved by stable id (not index).
    try std.testing.expectEqual(@as(?u8, @intCast(ms20_idx)), lt0.machine_idx);
    // Effect chain restored, with bypass.
    try std.testing.expectEqual(@as(usize, 1), lt0.effects.items.len);
    try std.testing.expect(lt0.effectBypassed(0));
    // The preset label comes back; the untouched instrument has none.
    const lfx = lt0.effects.items[0].mach;
    try std.testing.expectEqual(fx_preset, lfx.current_preset.?(lfx.state));
    try std.testing.expectEqual(@as(i32, -1), lt0.machine.current_preset.?(lt0.machine.state));
    // Instrument settings round-tripped exactly (same dump on both sides).
    var ld_params: std.ArrayList(u8) = .empty;
    defer ld_params.deinit(alloc);
    try lt0.machine.write_params_json.?(lt0.machine.state, &ld_params, alloc);
    try std.testing.expectEqualStrings(src_params.items, ld_params.items);
    try std.testing.expect(std.mem.indexOf(u8, ld_params.items, "\"cutoff\":") != null);

    // Master bus restored in place (volume, subsonic, bypassed effect).
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), master.volume(), 0.0001);
    try std.testing.expect(master.subsonic.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), master.effects.items.len);
    try std.testing.expect(master.effectBypassed(0));
}

test "automation lanes round-trip in real units, effects by chain position" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/ms20/ms20.fy");
    try reg.loadFyMachine("machines/delay2/delay2.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    const ms20_idx = reg.findById("ms20").?;
    const inst = try reg.instantiate(ms20_idx);
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Lead", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, inst),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    const t0 = &tracks[0];
    t0.machine_idx = @intCast(ms20_idx);
    const delay_idx = reg.findById("delay2").?;
    // Two effects so the lane's target isn't simply the first.
    for (0..2) |_| {
        const fx = try reg.instantiate(delay_idx);
        fx.reset(fx.state);
        try t0.addEffect(alloc, fx, @intCast(delay_idx));
    }
    const fx_mach = &t0.effects.items[1].mach;
    const fx_param = fx_mach.control_info.?(fx_mach.state, 0).id;

    const cut = try t0.laneFor(alloc, automation.Target.control(.inst, 0, "cutoff"), false);
    _ = try cut.insert(alloc, .{ .beat = 0, .value = 0.25 });
    _ = try cut.insert(alloc, .{ .beat = 16, .value = 0.75, .shape = .curve, .tension = 0.5 });
    _ = try cut.insert(alloc, .{ .beat = 32, .value = 0.5, .shape = .hold });
    const vol = try t0.laneFor(alloc, automation.Target.volume(), false);
    _ = try vol.insert(alloc, .{ .beat = 4, .value = 0.4 });
    const fxl = try t0.laneFor(alloc, automation.Target.control(.fx, t0.effects.items[1].uid, fx_param), false);
    _ = try fxl.insert(alloc, .{ .beat = 8, .value = 0.6 });
    // A clip lane, timed from its clip.
    var clip = clip_mod.Clip.init("A", 8, 8);
    _ = try (try clip.laneFor(alloc, automation.Target.control(.inst, 0, "cutoff"), false)).insert(alloc, .{ .beat = 2, .value = 0.3 });
    // A note with a pitch bend (semitones, beats from the note's start).
    var bent = clip_mod.Note{ .pitch = 60, .start_beat = 0, .length_beats = 4, .velocity = 90 };
    _ = bent.addBend(.{ .beat = 1, .value = 0 });
    _ = bent.addBend(.{ .beat = 3.5, .value = -7, .shape = .curve, .tension = -0.4 });
    _ = bent.dim(.gain).add(.{ .beat = 2, .value = -12 }, -48, 12);
    try clip.addNote(alloc, bent);
    try t0.addClip(alloc, clip);
    // Lanes aimed at nothing are dropped on save.
    const gone = try t0.laneFor(alloc, automation.Target.control(.inst, 0, "no-such-knob"), false);
    _ = try gone.insert(alloc, .{ .beat = 0, .value = 0.5 });
    t0.lanes_shown = true;

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"target\":\"fx1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"curve\",0.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "no-such-knob") == null);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    const l0 = &loaded_buf[0];
    try std.testing.expect(l0.lanes_shown);
    try std.testing.expectEqual(@as(usize, 3), l0.lanes.items.len);

    const lcut = l0.findLane(automation.Target.control(.inst, 0, "cutoff")).?;
    try std.testing.expectEqual(@as(usize, 3), lcut.points.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), lcut.points.items[1].value, 1e-5);
    try std.testing.expectEqual(automation.Shape.curve, lcut.points.items[1].shape);
    try std.testing.expectEqual(@as(f32, 0.5), lcut.points.items[1].tension);
    try std.testing.expectEqual(automation.Shape.hold, lcut.points.items[2].shape);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), l0.findLane(automation.Target.volume()).?.points.items[0].value, 1e-6);
    const lfx = l0.findLane(automation.Target.control(.fx, l0.effects.items[1].uid, fx_param)).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), lfx.points.items[0].value, 1e-5);
    const lclip = l0.clips.items[0].findLane(automation.Target.control(.inst, 0, "cutoff")).?;
    try std.testing.expectEqual(@as(f64, 2), lclip.points.items[0].beat);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), lclip.points.items[0].value, 1e-5);
    const ln = l0.clips.items[0].notes()[0];
    try std.testing.expectEqual(@as(u8, 2), ln.bend_n);
    try std.testing.expectEqual(@as(f32, -7), ln.bend[1].value);
    try std.testing.expectEqual(automation.Shape.curve, ln.bend[1].shape);
    try std.testing.expectEqual(@as(f32, -0.4), ln.bend[1].tension);
    try std.testing.expectEqual(@as(f32, -12), ln.dimConst(.gain).points()[0].value);
    try std.testing.expectEqual(@as(u8, 0), ln.dimConst(.pressure).n);
}

test "audio clips round-trip through the pool by path" {
    const alloc = std.testing.allocator;

    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    transport.setBpm(120);

    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "Audio", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    const src = try pool.loadFile("machines/sampler/assets/default.wav");

    var aclip = clip_mod.Clip.initAudio("Loop", 3.0, 2.5, src);
    aclip.audio.gain = 0.5;
    aclip.audio.start_sec = 0.25;
    aclip.audio.dur_sec = 1.5;
    aclip.audio.fade_in_sec = 0.1;
    aclip.audio.fade_out_sec = 0.2;
    aclip.audio.reversed = true;
    try tracks[0].addClip(alloc, aclip);
    var wclip = clip_mod.Clip.initAudio("Warped", 8.0, 4.0, src);
    wclip.audio.warp = true;
    wclip.audio.offset_beats = 0.5;
    wclip.audio.mode = .beats;
    wclip.audio.preserve = .d8;
    wclip.audio.gap = .loop;
    wclip.audio.decay = 40;
    wclip.audio.transpose = -7;
    wclip.audio.fine = 12;
    try wclip.tune_edits.append(alloc, .{ .start = 4, .end = 24, .target = 54, .db = -4 });
    wclip.audio.level = .{ .on = true, .amount = 87, .limit = 4 };
    wclip.audio.tune = .{ .on = true, .key = 9, .scale = .harmonic, .speed_ms = 120, .humanize = 35, .formant = -3 };
    try wclip.warp_markers.appendSlice(alloc, &.{ .{ .sec = 0, .beat = 0 }, .{ .sec = 0.75, .beat = 2 }, .{ .sec = 1.5, .beat = 3.5 } });
    try tracks[0].addClip(alloc, wclip);

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var loaded_transport: transport_mod.Transport = .{};
    loaded_transport.sample_rate = 48_000;
    var loaded_buf: [2]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &loaded_transport, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    // Path-dedup means no second load happened.
    try std.testing.expectEqual(@as(usize, 1), pool.count());
    try std.testing.expectEqual(@as(usize, 2), loaded_buf[0].clips.items.len);
    const w = &loaded_buf[0].clips.items[1];
    try std.testing.expect(w.audio.warp and !loaded_buf[0].clips.items[0].audio.warp);
    try std.testing.expectEqual(warp_mod.Mode.beats, w.audio.mode);
    try std.testing.expectEqual(warp_mod.Preserve.d8, w.audio.preserve);
    try std.testing.expectEqual(warp_mod.Gap.loop, w.audio.gap);
    try std.testing.expectEqual(@as(u8, 40), w.audio.decay);
    try std.testing.expectEqual(@as(i8, -7), w.audio.transpose);
    try std.testing.expectEqual(@as(i8, 12), w.audio.fine);
    try std.testing.expectEqual(tune_mod.Settings{ .on = true, .key = 9, .scale = .harmonic, .speed_ms = 120, .humanize = 35, .formant = -3 }, w.audio.tune);
    try std.testing.expectEqual(@as(i8, -4), w.tune_edits.items[0].db);
    try std.testing.expect(w.audio.level.on and w.audio.level.amount == 87 and w.audio.level.limit == 4);
    try std.testing.expect(!loaded_buf[0].clips.items[0].audio.level.on);
    try std.testing.expect(!loaded_buf[0].clips.items[0].audio.tune.on);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), w.audio.offset_beats, 1e-9);
    try std.testing.expectEqual(@as(usize, 3), w.warp_markers.items.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), w.warp_markers.items[1].sec, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), w.warp_markers.items[2].beat, 1e-9);
    const got = &loaded_buf[0].clips.items[0];
    try std.testing.expect(got.isAudio());
    try std.testing.expectEqualStrings("Loop", got.name());
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), got.start_beat, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), got.length_beats, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), got.audio.gain, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), got.audio.start_sec, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), got.audio.dur_sec, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), got.audio.fade_in_sec, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), got.audio.fade_out_sec, 1e-4);
    try std.testing.expect(got.audio.reversed);
    try std.testing.expect(!got.muted);
    try std.testing.expectEqual(src, got.audio.source);
}

test "meter map round-trips through serialize/apply" {
    const alloc = std.testing.allocator;

    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;

    // Source state: 4/4 then 7/8 at bar 4.
    var src_state: meter_mod.MeterState = .{};
    {
        const ls = src_state.liveStore();
        ls.clear();
        ls.append(.{ .start_bar = 0, .numerator = 4, .denominator = 4 });
        ls.append(.{ .start_bar = 4, .numerator = 7, .denominator = 8, .groups = meter_mod.Groups.of(&.{ 3, 2, 2 }) });
    }
    src_state.insertFibonacci(9);
    setMeterState(&src_state);
    defer active_meter = null;

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "T", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    // Load into a fresh state.
    var dst_state: meter_mod.MeterState = .{};
    setMeterState(&dst_state);

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;
    var loaded_buf: [2]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    // Adopted immediately on load — both the live and audio maps match.
    const pts = dst_state.map().points;
    try std.testing.expectEqual(@as(usize, 3), pts.len);
    try std.testing.expectEqual(@as(u8, 13), dst_state.map().segmentForBar(1013).numerator);
    try std.testing.expectEqual(@as(u32, 0), pts[0].start_bar);
    try std.testing.expectEqual(@as(u8, 4), pts[0].numerator);
    try std.testing.expectEqual(@as(u8, 4), pts[0].denominator);
    try std.testing.expectEqual(@as(u32, 4), pts[1].start_bar);
    try std.testing.expectEqual(@as(u8, 7), pts[1].numerator);
    try std.testing.expectEqual(@as(u8, 8), pts[1].denominator);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 2 }, pts[1].groups.slice());
    try std.testing.expect(!pts[0].hasGroups());
}

test "project without meter falls back to 4/4" {
    const alloc = std.testing.allocator;

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var lt: transport_mod.Transport = .{};
    lt.sample_rate = 48_000;

    var state: meter_mod.MeterState = .{};
    state.liveStore().clear(); // emptied — apply must restore 4/4 when JSON has no meter
    setMeterState(&state);
    defer active_meter = null;

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    const json = "{\"schema\":1,\"transport\":{\"bpm\":120},\"tracks\":[]}";
    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, json, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    const pts = state.map().points;
    try std.testing.expectEqual(@as(usize, 1), pts.len);
    try std.testing.expectEqual(@as(u8, 4), pts[0].numerator);
    try std.testing.expectEqual(@as(u8, 4), pts[0].denominator);
}

test "routing round-trips: buses, outputs, sends, keys" {
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    try reg.loadFyMachine("machines/comp2/comp2.fy");
    setRegistry(&reg);
    defer active_reg = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    const col = c.rl.Color{ .r = 0, .g = 0, .b = 0, .a = 255 };

    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "kick", col, test_machine),
        try track_mod.Track.init(alloc, "bass", col, test_machine),
        try track_mod.Track.init(alloc, "drums", col, test_machine),
        try track_mod.Track.init(alloc, "verb", col, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[2].kind = .bus;
    tracks[3].kind = .bus;
    tracks[0].output = 2;
    try tracks[0].addSend(3, true, 0.25);
    try tracks[2].addSend(3, false, 1.5);
    const comp_idx = reg.findById("comp2").?;
    const comp = try reg.instantiate(comp_idx);
    try tracks[1].addEffect(alloc, comp, @intCast(comp_idx));
    tracks[1].effects.items[0].key = 0;

    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);
    var loaded: [4]track_mod.Track = undefined;
    var count: usize = 0;
    var lt: transport_mod.Transport = .{};
    try apply(alloc, bytes, &reg, loaded[0..], &count, &lt, test_machine);
    defer for (loaded[0..count]) |*t| t.deinit(alloc);

    try std.testing.expectEqual(track_mod.Kind.audio, loaded[0].kind);
    try std.testing.expectEqual(track_mod.Kind.bus, loaded[2].kind);
    try std.testing.expectEqual(@as(u8, 2), loaded[0].output);
    try std.testing.expectEqual(routing.NONE, loaded[1].output);
    try std.testing.expectEqual(@as(u8, 1), loaded[0].send_count);
    try std.testing.expectEqual(@as(u8, 3), loaded[0].sends[0].bus);
    try std.testing.expect(loaded[0].sends[0].pre);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), loaded[0].sends[0].level(), 1e-6);
    try std.testing.expect(!loaded[2].sends[0].pre);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), loaded[2].sends[0].level(), 1e-6);
    try std.testing.expectEqual(@as(u8, 0), loaded[1].effects.items[0].key);
}

test "routing a file can't mean is dropped on load" {
    const alloc = std.testing.allocator;
    // The drops are logged as warnings; expected here.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    setRegistry(&reg);
    defer active_reg = null;
    // 0 sends to 1 (not a bus) and twice to 2; bus 2 → bus 3 → bus 2 loops.
    const json =
        \\{"schema":1,"tracks":[
        \\ {"name":"a","output":0,"sends":[{"to":1},{"to":2},{"to":2}]},
        \\ {"name":"b","output":9},
        \\ {"name":"g1","kind":"bus","output":3},
        \\ {"name":"g2","kind":"bus","output":2}]}
    ;
    var loaded: [4]track_mod.Track = undefined;
    var count: usize = 0;
    var lt: transport_mod.Transport = .{};
    try apply(alloc, json, &reg, loaded[0..], &count, &lt, test_machine);
    defer for (loaded[0..count]) |*t| t.deinit(alloc);
    try std.testing.expectEqual(routing.NONE, loaded[0].output); // itself, not a bus
    try std.testing.expectEqual(@as(u8, 1), loaded[0].send_count);
    try std.testing.expectEqual(@as(u8, 2), loaded[0].sends[0].bus);
    try std.testing.expectEqual(routing.NONE, loaded[1].output);
    try std.testing.expectEqual(@as(u8, 3), loaded[2].output); // first edge wins
    try std.testing.expectEqual(routing.NONE, loaded[3].output); // would close the loop
}

test "locators, sections and END round-trip through serialize/apply" {
    const alloc = std.testing.allocator;
    var transport: transport_mod.Transport = .{};
    var src: markers_mod.Markers = .{};
    _ = src.addSection(0, "INTRO");
    _ = src.addSection(32, "VERSE \"A\"");
    src.sections[1].color = 7;
    _ = src.addLocator(12.5, "VOCAL IN");
    src.end = 96;
    setMarkers(&src);
    defer active_markers = null;

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "T", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    var dst: markers_mod.Markers = .{};
    _ = dst.addLocator(1, "STALE");
    setMarkers(&dst);
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var lt: transport_mod.Transport = .{};
    var loaded_buf: [2]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), dst.section_n);
    try std.testing.expectEqualStrings("VERSE \"A\"", dst.sections[1].name.get());
    try std.testing.expectEqual(@as(u8, 7), dst.sections[1].color);
    try std.testing.expectEqual(@as(usize, 1), dst.locator_n);
    try std.testing.expectEqual(@as(f64, 12.5), dst.locators[0].beat);
    try std.testing.expectEqual(@as(?f64, 96), dst.end);
}

test "grooves round-trip: the project's own, the song's, a section's and a track's" {
    const alloc = std.testing.allocator;
    var transport: transport_mod.Transport = .{};
    var pool = groove_mod.Pool.init();
    var mine = groove_mod.extract("MY FEEL", &.{ 0, 0.3, 0.5, 0.8 }, &.{ 100, 70, 100, 70 }, 0.25, 2);
    mine.cells[0].rand[1] = 0.05;
    const mi = pool.put(mine).?;
    var cx = groove_mod.Context{ .pool = &pool, .song = groove_mod.PICK_POOL + 1, .seed = 77 };
    groove_mod.active = &cx;
    defer groove_mod.active = null;
    var mk: markers_mod.Markers = .{};
    _ = mk.addSection(0, "A");
    mk.sections[0].groove = @intCast(groove_mod.PICK_POOL + mi);
    setMarkers(&mk);
    defer active_markers = null;
    var apool = audio_pool_mod.AudioPool.init(alloc);
    defer apool.deinit();
    setPool(&apool);
    defer active_pool = null;
    var tracks = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "T", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    defer for (&tracks) |*t| t.deinit(alloc);
    tracks[0].groove = .{ .pick = groove_mod.PICK_NONE, .amount = 0.5, .shift_ms = -8 };
    const bytes = try serialize(alloc, tracks[0..], &transport);
    defer alloc.free(bytes);

    pool.reset();
    cx.song = groove_mod.PICK_NONE;
    cx.seed = 1;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var lt: transport_mod.Transport = .{};
    var loaded_buf: [2]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, bytes, &reg, loaded_buf[0..], &loaded_count, &lt, test_machine);
    defer for (loaded_buf[0..loaded_count]) |*t| t.deinit(alloc);
    try std.testing.expectEqual(groove_mod.BUILTIN.len + 1, pool.count);
    const g = pool.grooves[mi];
    try std.testing.expectEqualStrings("MY FEEL", g.name.get());
    try std.testing.expectApproxEqAbs(mine.cells[0].shift[1], g.cells[0].shift[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), g.cells[0].rand[1], 1e-6);
    try std.testing.expectEqual(@as(u8, groove_mod.PICK_POOL + 1), cx.song);
    try std.testing.expectEqual(@as(u64, 77), cx.seed);
    try std.testing.expectEqual(@as(u8, @intCast(groove_mod.PICK_POOL + mi)), mk.sections[0].groove);
    try std.testing.expectEqual(groove_mod.PICK_NONE, loaded_buf[0].groove.pick);
    try std.testing.expectEqual(@as(f32, 0.5), loaded_buf[0].groove.amount);
    try std.testing.expectEqual(@as(f32, -8), loaded_buf[0].groove.shift_ms);
}

test "realtime: a project load retires the master's effects until audio adopts the new chain" {
    // New Project while the old master chain rang crashed the audio
    // thread: the load freed the master's effects in place, and a fading
    // adoption keeps rendering the old chain for one more chunk.
    const M = struct {
        freed: usize = 0,
        fn destroy(st: *anyopaque, _: std.mem.Allocator) void {
            const x: *@This() = @ptrCast(@alignCast(st));
            x.freed += 1;
        }
    };
    const alloc = std.testing.allocator;
    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var master = try track_mod.Track.init(alloc, "Master", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, test_machine);
    master.kind = .master;
    defer master.deinit(alloc);
    setMaster(&master);
    defer active_master = null;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    const blank = try serialize(alloc, &.{}, &transport);
    defer alloc.free(blank);

    var fx = M{};
    var fx_mach = test_machine;
    fx_mach.state = &fx;
    fx_mach.deinit = M.destroy;
    try master.addEffect(alloc, fx_mach, 0);
    master.adoptMachines(false);
    try std.testing.expectEqual(@as(usize, 1), master.audioEffects().len);

    var loaded_buf: [1]track_mod.Track = undefined;
    var loaded_count: usize = 0;
    try apply(alloc, blank, &reg, loaded_buf[0..], &loaded_count, &transport, test_machine);
    try std.testing.expectEqual(@as(usize, 0), master.effects.items.len);
    // The audio side still holds the old effect: it must be alive.
    master.collectMachines(alloc);
    try std.testing.expectEqual(@as(usize, 0), fx.freed);
    // Still ringing: the old chain renders its last chunk, then switches.
    master.adoptMachines(true);
    try std.testing.expectEqual(@as(usize, 1), master.audioEffects().len);
    try std.testing.expect(@intFromPtr(master.audioEffects()[0].mach.state) == @intFromPtr(&fx));
    master.collectMachines(alloc);
    try std.testing.expectEqual(@as(usize, 0), fx.freed);
    master.swap = .out_done;
    master.adoptMachines(true);
    try std.testing.expectEqual(@as(usize, 0), master.audioEffects().len);
    master.collectMachines(alloc);
    try std.testing.expectEqual(@as(usize, 1), fx.freed);
}

test "applying over live tracks keeps the unchanged ones" {
    const alloc = std.testing.allocator;
    var transport: transport_mod.Transport = .{};
    transport.sample_rate = 48_000;
    var live = [_]track_mod.Track{
        try track_mod.Track.init(alloc, "One", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
        try track_mod.Track.init(alloc, "Two", .{ .r = 1, .g = 2, .b = 3, .a = 255 }, test_machine),
    };
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    setPool(&pool);
    defer active_pool = null;

    // The project as it was, then one edit to the second track.
    const before = try serialize(alloc, live[0..], &transport);
    defer alloc.free(before);
    live[1].setVolume(0.25);
    const after = try serialize(alloc, live[0..], &transport);
    defer alloc.free(after);

    var reg = registry_mod.Registry.init(alloc);
    defer reg.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, after, .{});
    defer parsed.deinit();
    var reuse: Reuse = .{ .old = live[0..], .doc = parsed.value };

    // Undo: apply `before` over the live tracks.
    var next: [2]track_mod.Track = undefined;
    var count: usize = 0;
    try applyReusing(alloc, before, &reg, next[0..], &count, &transport, test_machine, &reuse);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(reuse.taken[0]);
    try std.testing.expect(!reuse.taken[1]);
    // The first track is the very same one, the second was rebuilt.
    try std.testing.expect(next[0].chain == live[0].chain);
    try std.testing.expect(next[1].chain != live[1].chain);
    try std.testing.expectEqual(@as(f32, 0.8), next[1].volume());
    live[1].deinit(alloc);
    for (next[0..count]) |*t| t.deinit(alloc);
}
