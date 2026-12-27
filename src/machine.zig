//! Machine interface + ABI-shaped structs that cross the Zig↔fy
//! boundary. `NoteEvent` and `MachineCtx` follow the layout in
//! docs/04-block-contract.md; fields we don't have infra for yet
//! (voice pool, block arena, services, multi-port routing) are
//! declared in the struct but stubbed with null / zero counts so the
//! byte layout stays stable for the future.

const std = @import("std");
const c = @import("c.zig");
const ui_core = @import("ui/core.zig");

// ── NoteEvent ────────────────────────────────────────────────────────

pub const NoteKind = enum(u8) {
    note_on = 0,
    note_off = 1,
    note_hold = 2,
    pressure = 3,
    slide = 4,
    glide = 5,
    cc = 6,
    program_change = 7,
    reset = 8,
    /// Per-note expression (docs/22): `pitch` is the note's current pitch
    /// (base + bend) for voice `note_id`.
    expression = 9,
};

pub const NoteEvent = extern struct {
    /// Offset in samples within the current block [0, block_size).
    sample_offset: u32,

    kind: NoteKind,
    channel: u8,
    _pad0: u16 = 0,

    /// Source-assigned id. Note-off matches note-on by (channel, note_id).
    note_id: i32,

    /// MIDI pitch as a float: 60.0 = middle C, fractional for microtones.
    pitch: f32,
    /// 0..1 normalized velocity.
    velocity: f32,

    // MPE expression — always present, neutral defaults for non-MPE sources.
    pressure: f32 = 0.5,
    slide: f32 = 0.0,
    glide: f32 = 0.0,

    /// Extra payload (CC value, program change, etc.).
    value: f32 = 0,
    /// CC number for kind=cc, else 0.
    param_index: u32 = 0,

    _reserved: [2]u32 = .{ 0, 0 },

    pub fn isOn(self: NoteEvent) bool {
        return self.kind == .note_on and self.velocity > 0;
    }
};

/// Audio, after adopting a version that may hold freshly JIT-compiled
/// code: a context-synchronizing barrier, so this core fetches the new
/// instructions (ARMv8 cross-modifying code). Render workers reach new code
/// only after a semaphore wait, whose exception return already synchronizes.
pub inline fn codeBarrier() void {
    if (@import("builtin").cpu.arch == .aarch64) asm volatile ("isb" ::: .{ .memory = true });
}

// ── MachineCtx ───────────────────────────────────────────────────────
//
// Host fills this once per machine per block. Pointers are block-
// local and invalid after render() returns.

pub const TransportState = enum(u32) {
    stopped = 0,
    playing = 1,
    recording = 2,
};

pub const MachineCtx = extern struct {
    // Block parameters.
    sample_rate: f64,
    block_size: u32,
    _pad_a: u32 = 0,
    block_start: u64,
    tempo_bpm: f64,
    ppq_position: f64,
    transport_state: TransportState,
    _pad0: u32 = 0,

    // Audio ports — channel-planar. audio_out[port][channel] → [*]f32.
    audio_in: ?[*]const [*]const f32 = null,
    audio_in_count: u32 = 0,
    _pad_b: u32 = 0,
    audio_out: ?[*]const [*]f32 = null,
    audio_out_count: u32 = 0,
    _pad1: u32 = 0,

    // Note ports. Events in note_in are sorted by sample_offset ascending.
    note_in: ?[*]const NoteEvent = null,
    note_in_count: u32 = 0,
    _pad_c: u32 = 0,
    note_out: ?[*]NoteEvent = null,
    note_out_cap: u32 = 0,
    note_out_count: ?*u32 = null,

    // CV (modulation) — unused in v1.
    cv_in: ?[*]const [*]const f32 = null,
    cv_in_count: u32 = 0,
    _pad_d: u32 = 0,
    cv_out: ?[*]const [*]f32 = null,
    cv_out_count: u32 = 0,
    _pad_e: u32 = 0,

    // Params — machine-specific for now; proper smoothing infra later.
    params_current: ?*anyopaque = null,
    params_per_sample: ?*anyopaque = null,

    // Persistent state slab (between blocks). Not used yet.
    persistent: ?[*]u8 = null,
    persistent_len: u32 = 0,
    _pad_f: u32 = 0,

    // Services that will arrive in later passes.
    voice_pool: ?*anyopaque = null,
    block_arena: ?*anyopaque = null,
    assets: ?*const anyopaque = null,
    assets_count: u32 = 0,
    _pad_g: u32 = 0,
    services: ?*anyopaque = null,

    // Meter position, filled by the host from the document's meter map
    // (docs/07 §meter-map). Carved from the reserved tail so existing fy
    // ctx offsets are unchanged. `beat_in_bar` is quarter-beats since the
    // current bar's downbeat; normalized bar phase is
    // `beat_in_bar / bar_len_beats`.
    bar: u32 = 0,
    _pad_h: u32 = 0,
    beat_in_bar: f64 = 0,
    bar_len_beats: f64 = 0,

    /// Lanes driving this machine this block (docs/22): a
    /// `*const snapshot.AutoView`, or null when nothing is automated.
    automation: ?*const anyopaque = null,

    _reserved: [4]u64 = @splat(0),
};

// ── Machine vtable (host-facing) ─────────────────────────────────────

pub const RenderFn = *const fn (
    state: *anyopaque,
    ctx: *const MachineCtx,
    l: []f32,
    r: []f32,
) void;

/// Draw the machine's panel body into `rect` with the new UI core
/// (docs/06). Controls use ids scoped under the machine instance.
pub const DrawPanelFn = *const fn (
    state: *anyopaque,
    ui: *ui_core.Ui,
    rect: ui_core.Rect,
) void;

/// Called when the transport stops or the host otherwise wants the
/// machine to drop any sustained voices and reset to silence.
pub const ResetFn = *const fn (state: *anyopaque) void;
/// Bounded block-boundary adoption; never allocate, wait, compile or free.
pub const AdoptFn = *const fn (state: *anyopaque) void;
pub const DeinitFn = *const fn (state: *anyopaque, alloc: std.mem.Allocator) void;
/// A fingerprint of the code the machine runs (docs/27 §Provenance).
pub const CodeHashFn = *const fn (state: *anyopaque) u64;
pub const SyncParamsFn = *const fn (dst: *anyopaque, src: *anyopaque) void;
/// Preset indices are u16: a machine can carry a disk library's worth.
pub const PresetIndex = u16;
pub const PresetCountFn = *const fn (state: *anyopaque) PresetIndex;
pub const PresetNameFn = *const fn (state: *anyopaque, index: PresetIndex) [*:0]const u8;
pub const ApplyPresetFn = *const fn (state: *anyopaque, index: PresetIndex) void;
/// Save the machine's current control values as a new preset (the machine
/// picks the name). Returns the new preset's index, or null on failure.
pub const SavePresetFn = *const fn (state: *anyopaque) ?PresetIndex;
/// Save the current control values under a host-supplied name. The machine
/// sanitizes the name and overwrites any same-named preset. Returns the new
/// sorted index, or null on failure (empty/invalid name, IO error).
pub const SavePresetNamedFn = *const fn (state: *anyopaque, name: [*:0]const u8) ?PresetIndex;
/// Rename preset `index` to `new_name` on disk and rescan. Returns the
/// renamed preset's new sorted index, or null on failure.
pub const RenamePresetFn = *const fn (state: *anyopaque, index: PresetIndex, new_name: [*:0]const u8) ?PresetIndex;
/// Index of the last applied/saved preset, or -1 — drives the
/// "name -> preset" titlebar label.
pub const CurrentPresetFn = *const fn (state: *anyopaque) i32;
/// Mark preset `index` (or -1) as the current one without applying it —
/// a project load restoring the label its saved settings came from.
pub const MarkPresetFn = *const fn (state: *anyopaque, index: i32) void;
/// True when a preset is current and a knob it sets has moved since - the
/// panel's "name*" marker.
pub const PresetModifiedFn = *const fn (state: *anyopaque) bool;
/// Append the machine's current settings as a JSON object `{"id":value,…}`
/// (real values, same convention as presets) for embedding in a project.
pub const WriteParamsJsonFn = *const fn (state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void;
/// Apply one control `id` → `value` pair when restoring a machine's settings
/// from a project. Unknown ids are ignored.
pub const SetParamFn = *const fn (state: *anyopaque, id: []const u8, value: f64) void;
/// The files a machine has loaded (a sampler's keymap), as a JSON object
/// {"asset-name": "path", ...}; write nothing when there are none.
pub const WriteAssetsJsonFn = *const fn (state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void;
/// Load one named asset from `path` when restoring a project. False on a
/// missing or bad file; the machine keeps what it had.
pub const LoadAssetFn = *const fn (state: *anyopaque, name: []const u8, path: []const u8) bool;
/// A wavetable file dropped on the machine (the browser): oscillator
/// `osc` (0 = the first) plays it as its USER table. False when the
/// machine has no such oscillator or the file won't load.
pub const LoadTableFn = *const fn (state: *anyopaque, path: []const u8, osc: usize) bool;
/// Write files the machine made (an edited wavetable) beside the project
/// being saved to `project_path`, before its assets are serialized; the
/// track's name names them.
pub const SaveFilesFn = *const fn (state: *anyopaque, project_path: []const u8, track_name: []const u8) void;
/// True once after the machine changed something a project saves that no
/// control holds (an edited wavetable), so the host marks the project
/// unsaved (UI thread).
pub const TakeEditedFn = *const fn (state: *anyopaque) bool;
/// Per-zone edits (a sampler's level/tune/decay/tone), keyed by zone name,
/// as a JSON object; write nothing when every zone is flat.
pub const WriteZonesJsonFn = *const fn (state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void;
/// Restore per-zone edits from such an object. Unknown zones are ignored.
pub const ApplyZonesJsonFn = *const fn (state: *anyopaque, zones: std.json.Value) void;
/// Settings beyond flat params (a rack's parts) as one JSON value; the
/// project stores it under "state".
pub const WriteStateJsonFn = *const fn (state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void;
pub const ApplyStateJsonFn = *const fn (state: *anyopaque, v: std.json.Value) void;
/// A panel width that follows the machine's state (a rack shows its
/// selected part's panel).
pub const PanelWFn = *const fn (state: *anyopaque) f32;
/// The machine's current note map, when it can change at runtime (a
/// sampler that loads a kit). Valid until the machine next loads.
pub const NoteLabelsFn = *const fn (state: *anyopaque) []const NoteLabel;

/// What the host needs to know about one automatable control (docs/22).
/// Values in knob space: a continuous control's 0..1 norm, a stepped
/// control's raw index/integer.
pub const ControlInfo = struct {
    id: []const u8,
    label: []const u8,
    module: []const u8,
    /// Switches and integer ranges: lanes hold steps between integers.
    stepped: bool = false,
    /// Stepped controls: lowest and highest raw value.
    lo: f32 = 0,
    hi: f32 = 1,
};

/// UI thread: set control `i` to `knob` (knob space) as a hand would, with
/// the control's own smoothing (a MIDI knob, docs/44).
pub const SetKnobFn = *const fn (state: *anyopaque, i: usize, knob: f32) void;

pub const ControlCountFn = *const fn (state: *anyopaque) usize;
pub const ControlInfoFn = *const fn (state: *anyopaque, i: usize) ControlInfo;
/// Knob-space value → real units (what presets and projects store).
pub const ControlValueFn = *const fn (state: *anyopaque, i: usize, knob: f32) f64;
/// Real units → knob space.
pub const ControlKnobFn = *const fn (state: *anyopaque, i: usize, value: f64) f32;
/// The control's current base (hand-set) value in knob space.
pub const ControlBaseFn = *const fn (state: *anyopaque, i: usize) f32;
/// Knob-space value as the title display would show it ("1.25 kHz").
pub const FormatControlFn = *const fn (state: *anyopaque, i: usize, knob: f32, buf: []u8) []const u8;
/// UI thread, every frame: the automated value a control should show, or
/// null when no lane drives it (docs/22 §Automated controls).
pub const SetAutoUiFn = *const fn (state: *anyopaque, i: usize, knob: ?f32) void;
/// Drop every sticky manual override (transport start).
pub const ClearOverridesFn = *const fn (state: *anyopaque) void;

/// A panel's request to the host about automation, raised from the
/// control's context menu or its LED.
pub const AutoRequest = struct {
    control: u16,
    action: enum(u8) { show, clear },
};
pub const TakeAutoRequestFn = *const fn (state: *anyopaque) ?AutoRequest;

/// The control a hand holds this frame and its hand-set value (knob
/// space), for automation recording. Taking it clears it.
pub const Touch = struct { control: u16, knob: f32 };
pub const TakeTouchFn = *const fn (state: *anyopaque) ?Touch;
/// UI thread: the `i`-th machine a container holds, null past the last (a
/// rack's lanes, each its instrument then its inserts; docs/42 §Automation
/// inside a rack). `lane` is the lane's place in the rack and `pos` the
/// machine's in its lane: 0 for the instrument, n for the n-th insert.
pub const Child = struct { step: @import("automation.zig").Step, lane: u8, pos: u16, mach: *Machine };
pub const ChildFn = *const fn (state: *anyopaque, i: usize) ?Child;
/// Audio thread, between renders: a rack's macro drives control `i` at
/// `knob` (knob space), over its automation and its hand-set value, until
/// it is set to null (docs/42 §Reaching the target).
pub const SetModFn = *const fn (state: *anyopaque, i: usize, knob: ?f32) void;
/// Audio thread, each block: how many samples later the output is than the
/// input (docs/07 §PDC).
pub const LatencyFn = *const fn (state: *anyopaque) u32;
/// Audio thread: the longest the machine's output can stay silent while it
/// still holds sound it will play without new input (a delay line's
/// length), in samples at `sample_rate`; TAIL_FOREVER = never idle-skip it
/// (docs/04 §Idle skipping).
pub const TakeWakeFn = *const fn (state: *anyopaque) bool;
pub const TailFn = *const fn (state: *anyopaque, sample_rate: f64) u32;
pub const TAIL_FOREVER: u32 = std.math.maxInt(u32);

pub const NOTE_LABEL_TEXT = 23;

/// One entry of a machine's note map: a MIDI pitch it answers to plus a
/// short label. Machines with a note map (drum machines) get a labelled
/// drum-lane piano roll instead of the chromatic keyboard.
pub const NoteLabel = struct {
    pitch: u8 = 0,
    label: [NOTE_LABEL_TEXT:0]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn labelSlice(self: *const NoteLabel) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn labelZ(self: *const NoteLabel) [*:0]const u8 {
        return @ptrCast(&self.label[0]);
    }
};

/// Host unison (docs/08 §Unison): each note plays on `count` voices of the
/// machine's pool, detuned across DETUNE cents, panned across SPREAD, with
/// the side voices at BLEND under the centre and the group's power held
/// at one voice's. A poly machine shares its pool (notes = pool / count);
/// a mono one gets `count` clones of its voice. The UI thread writes, the
/// audio thread reads independent atomic targets. A block may observe fields
/// from different UI edits; these settings do not form a grouped transaction.
pub const Unison = struct {
    pub const MAX_COUNT: u8 = 8;
    pub const MAX_POOL: u8 = 16;
    /// Cents from the lowest voice to the highest. The JP-8000 supersaw
    /// reaches about 380 at full detune.
    pub const DEF_DETUNE: f32 = 50;
    pub const MAX_DETUNE: f32 = 400;
    pub const DEF_SPREAD: f32 = 0.7;
    pub const DEF_BLEND: f32 = 0.75;

    /// The machine's own polyphony (`voices!`); 1 = a mono machine.
    native: u8,
    count: std.atomic.Value(u8) = .init(1),
    /// Pool size for a poly machine; a mono one's pool is `count`.
    pool: std.atomic.Value(u8),
    detune_bits: std.atomic.Value(u32) = .init(@bitCast(DEF_DETUNE)),
    spread_bits: std.atomic.Value(u32) = .init(@bitCast(DEF_SPREAD)),
    blend_bits: std.atomic.Value(u32) = .init(@bitCast(DEF_BLEND)),
    /// WALL: the stack adds up instead of holding one voice's power, and
    /// its voices pan in pitch order (docs/08 §Unison, WALL).
    wide: std.atomic.Value(bool) = .init(false),
    wall: std.atomic.Value(bool) = .init(false),

    pub fn init(native: u8) Unison {
        return .{ .native = native, .pool = .init(native) };
    }

    pub fn mono(u: *const Unison) bool {
        return u.native == 1;
    }
    pub fn voices(u: *const Unison) u8 {
        return @max(u.count.load(.monotonic), 1);
    }
    /// Regions in use: the pool, never fewer than one note's voices.
    pub fn poolSize(u: *const Unison) u8 {
        const n = u.voices();
        return if (u.mono()) n else @max(u.pool.load(.monotonic), n);
    }
    /// Notes that sound at once.
    pub fn notes(u: *const Unison) u8 {
        return u.poolSize() / u.voices();
    }
    pub fn detune(u: *const Unison) f32 {
        return @bitCast(u.detune_bits.load(.monotonic));
    }
    pub fn spread(u: *const Unison) f32 {
        return @bitCast(u.spread_bits.load(.monotonic));
    }
    pub fn blend(u: *const Unison) f32 {
        return @bitCast(u.blend_bits.load(.monotonic));
    }
    pub fn isWall(u: *const Unison) bool {
        return u.wall.load(.monotonic);
    }
    pub fn setWall(u: *Unison, on: bool) void {
        u.wall.store(on, .monotonic);
    }
    pub fn isWide(u: *const Unison) bool {
        return u.wide.load(.monotonic);
    }
    pub fn setWide(u: *Unison, on: bool) void {
        u.wide.store(on, .monotonic);
    }

    /// Panel gesture only. Loading a project respects its explicit pool.
    pub fn resizeStack(u: *Unison, requested: u8) void {
        const n = std.math.clamp(requested, 1, MAX_COUNT);
        u.setWall(false);
        u.setWide(n > 1);
        if (!u.mono()) u.setPool(n * @min(u.native, MAX_POOL / n));
        u.setCount(n);
    }

    pub const Placement = struct { pitch: f64, pan: f64, gain: f64 };

    /// Nominal placement shared by the scope and the render path.
    /// Pitch is relative to half the total detune range.
    pub fn placement(k: usize, n: usize, spread_amt: f64, blend_amt: f64, wide_mode: bool, wall_mode: bool) Placement {
        if (n <= 1) return .{ .pitch = 0, .pan = 0, .gain = 1 };
        const j = @min(k, n - 1 - k);
        const centres: f64 = if (n % 2 == 1) 1 else 2;
        const p = 2.0 * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - 1)) - 1.0;
        const a = @abs(p);
        // WIDE keeps a stable root with paired, progressively wider wings.
        const b = if (wide_mode) blend_amt * (2 - blend_amt) else blend_amt;
        const w: f64 = if (j == (n - 1) / 2) 1 else b;
        var gain = w / @sqrt(centres + (@as(f64, @floatFromInt(n)) - centres) * b * b);
        if (wall_mode) gain *= std.math.pow(f64, @floatFromInt(n), 0.42);
        const sign: f64 = if ((!wide_mode and wall_mode) or j % 2 == 0) 1 else -1;
        const spot = if (wide_mode)
            std.math.copysign(@sqrt(@sqrt(a)), p)
        else if (wall_mode) std.math.copysign(@sqrt(a), p) else p;
        return .{
            .pitch = if (wide_mode) p * (0.32 + 0.68 * a * a) else std.math.copysign(std.math.pow(f64, a, 1.5), p),
            .pan = (if (wide_mode) spread_amt * (2 - spread_amt) else spread_amt) * spot * sign,
            .gain = gain,
        };
    }

    pub fn setCount(u: *Unison, n: u8) void {
        u.count.store(std.math.clamp(n, 1, MAX_COUNT), .monotonic);
    }
    pub fn setPool(u: *Unison, n: u8) void {
        u.pool.store(std.math.clamp(n, 1, MAX_POOL), .monotonic);
    }
    pub fn setDetune(u: *Unison, cents: f32) void {
        u.detune_bits.store(@bitCast(std.math.clamp(cents, 0, MAX_DETUNE)), .monotonic);
    }
    pub fn setSpread(u: *Unison, v: f32) void {
        u.spread_bits.store(@bitCast(std.math.clamp(v, 0, 1)), .monotonic);
    }
    pub fn setBlend(u: *Unison, v: f32) void {
        u.blend_bits.store(@bitCast(std.math.clamp(v, 0, 1)), .monotonic);
    }

    /// Off, on the machine's own pool: nothing to save.
    pub fn isDefault(u: *const Unison) bool {
        return u.voices() == 1 and !u.isWide() and !u.isWall() and (u.mono() or u.pool.load(.monotonic) == u.native);
    }
    pub fn reset(u: *Unison) void {
        // UI reset may overlap audio reads; retain atomic stores for each
        // independent target rather than overwriting the atomic storage.
        u.count.store(1, .monotonic);
        u.pool.store(u.native, .monotonic);
        u.detune_bits.store(@bitCast(DEF_DETUNE), .monotonic);
        u.spread_bits.store(@bitCast(DEF_SPREAD), .monotonic);
        u.blend_bits.store(@bitCast(DEF_BLEND), .monotonic);
        u.setWide(false);
        u.wall.store(false, .monotonic);
    }

    /// `{"count":4,"detune":20,"spread":0.7,"blend":0.75,"voices":8,"wall":true}`
    /// (voices only for a poly machine, wall only when on).
    pub fn writeJson(u: *const Unison, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        var buf: [160]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "{{\"count\":{d},\"detune\":{d},\"spread\":{d},\"blend\":{d}", .{ u.voices(), u.detune(), u.spread(), u.blend() });
        try out.appendSlice(alloc, s);
        if (!u.mono()) {
            const p = try std.fmt.bufPrint(&buf, ",\"voices\":{d}", .{u.pool.load(.monotonic)});
            try out.appendSlice(alloc, p);
        }
        // Only when on: a project saved before WALL, or with it off, is byte-identical.
        if (u.isWide()) try out.appendSlice(alloc, ",\"wide\":true");
        if (u.isWall()) try out.appendSlice(alloc, ",\"wall\":true");
        try out.append(alloc, '}');
    }

    /// Restore from such an object; missing fields take their defaults.
    pub fn applyJson(u: *Unison, v: std.json.Value) void {
        u.reset();
        if (v != .object) return;
        const num = struct {
            fn of(o: std.json.ObjectMap, k: []const u8) ?f64 {
                const x = o.get(k) orelse return null;
                return switch (x) {
                    .integer => |i| @floatFromInt(i),
                    .float => |f| f,
                    else => null,
                };
            }
        }.of;
        const o = v.object;
        if (num(o, "count")) |x| u.setCount(@intFromFloat(std.math.clamp(@round(x), 1, MAX_COUNT)));
        if (num(o, "voices")) |x| u.setPool(@intFromFloat(std.math.clamp(@round(x), 1, MAX_POOL)));
        if (num(o, "detune")) |x| u.setDetune(@floatCast(x));
        if (num(o, "spread")) |x| u.setSpread(@floatCast(x));
        if (num(o, "blend")) |x| u.setBlend(@floatCast(x));
        if (o.get("wide")) |w| if (w == .bool) u.setWide(w.bool);
        if (o.get("wall")) |w| if (w == .bool) u.setWall(w.bool);
    }
};

pub const Machine = struct {
    name: []const u8,
    state: *anyopaque,
    render: RenderFn,
    draw_panel: DrawPanelFn,
    reset: ResetFn,
    adopt_updates: ?AdoptFn = null,
    deinit: ?DeinitFn = null,
    /// Its code's fingerprint; null for machines whose code is the host's.
    code_hash: ?CodeHashFn = null,
    sync_params: ?SyncParamsFn = null,
    preset_count: ?PresetCountFn = null,
    preset_name: ?PresetNameFn = null,
    apply_preset: ?ApplyPresetFn = null,
    save_preset: ?SavePresetFn = null,
    save_preset_named: ?SavePresetNamedFn = null,
    /// Save to the library (the home folder's User bank), not the project.
    save_preset_library: ?SavePresetNamedFn = null,
    rename_preset: ?RenamePresetFn = null,
    current_preset: ?CurrentPresetFn = null,
    mark_preset: ?MarkPresetFn = null,
    preset_modified: ?PresetModifiedFn = null,
    /// Project persistence: dump/restore the machine's settings as JSON.
    write_params_json: ?WriteParamsJsonFn = null,
    set_param: ?SetParamFn = null,
    write_assets_json: ?WriteAssetsJsonFn = null,
    load_asset: ?LoadAssetFn = null,
    load_table: ?LoadTableFn = null,
    save_files: ?SaveFilesFn = null,
    take_edited: ?TakeEditedFn = null,
    write_zones_json: ?WriteZonesJsonFn = null,
    apply_zones_json: ?ApplyZonesJsonFn = null,
    write_state_json: ?WriteStateJsonFn = null,
    apply_state_json: ?ApplyStateJsonFn = null,
    /// Preferred panel card width in pixels. The bay uses this to size
    /// the rect passed to draw_panel. 0 = bay chooses a default.
    panel_w: f32 = 0,
    /// Overrides panel_w when set.
    panel_w_fn: ?PanelWFn = null,
    /// When true, the bay draws the title bar (name + preset) and passes
    /// draw_panel only the body rect below it. When false (legacy callback
    /// machines like mono1) the machine draws its own title bar.
    host_titlebar: bool = false,
    /// Advisory note map (drum machines); empty = chromatic machine.
    /// Points into instance-owned storage, valid for the machine's lifetime.
    note_labels: []const NoteLabel = &.{},
    /// Overrides note_labels when set: the map as of now.
    note_labels_fn: ?NoteLabelsFn = null,
    /// Plays per-note pitch expression (a `note-expr` word, docs/22);
    /// others play bends flat and the piano roll mutes their curves.
    takes_expression: bool = false,
    /// Its detector takes a sidechain key (manifest `sidechain`, docs/23):
    /// the host then sends 4 audio_in ports, in L/R then key L/R.
    takes_key: bool = false,
    /// Host unison settings (the titlebar UNI chip, docs/08 §Unison); null
    /// for machines that can't stack voices (drums, effects).
    unison: ?*Unison = null,
    /// Automation (docs/22). A machine without these has no automatable
    /// controls.
    control_count: ?ControlCountFn = null,
    control_info: ?ControlInfoFn = null,
    control_value: ?ControlValueFn = null,
    control_knob: ?ControlKnobFn = null,
    control_base: ?ControlBaseFn = null,
    format_control: ?FormatControlFn = null,
    set_knob: ?SetKnobFn = null,
    set_auto_ui: ?SetAutoUiFn = null,
    clear_overrides: ?ClearOverridesFn = null,
    take_auto_request: ?TakeAutoRequestFn = null,
    take_touch: ?TakeTouchFn = null,
    set_mod: ?SetModFn = null,
    /// A container's machines (a rack's), for automation inside it.
    child: ?ChildFn = null,
    /// Delay compensation (docs/07 §PDC); none = no latency.
    latency: ?LatencyFn = null,
    /// Idle skipping (docs/04 §Idle skipping); none = no stored sound
    /// beyond the host's default hold.
    tail: ?TailFn = null,
    /// Idle skipping: true once after a control edit landed while the
    /// machine may be asleep, so the host renders it again (and its
    /// derived params and displays catch up). None = never asks.
    take_wake: ?TakeWakeFn = null,

    pub fn latencySamples(self: *const Machine) u32 {
        const f = self.latency orelse return 0;
        return f(self.state);
    }

    /// How long the machine's input and output must both stay silent
    /// before the host may stop rendering it: its latency and tail, at
    /// least `default_hold`. TAIL_FOREVER: never.
    pub fn idleHold(self: *const Machine, sample_rate: f64, default_hold: u32) u32 {
        const tail = if (self.tail) |f| f(self.state, sample_rate) else 0;
        if (tail == TAIL_FOREVER) return TAIL_FOREVER;
        return @max(default_hold, self.latencySamples() +| tail);
    }

    /// Consume a pending "project changed" report (UI thread).
    pub fn takeEdited(self: *const Machine) bool {
        const f = self.take_edited orelse return false;
        return f(self.state);
    }

    /// Consume a pending wake request (audio thread).
    pub fn takeWake(self: *const Machine) bool {
        const f = self.take_wake orelse return false;
        return f(self.state);
    }

    // Schema 1 predates these controls. Absent IDs in saved patches
    // mean the old circuit, even though a fresh machine uses the new one.
    const legacy_switches = [_][]const u8{ "jn-model", "chorus-lpf", "cr-vco", "cr-ladder", "p5-ftype", "jp-model", "cb-board", "verb-dens", "verb-algo", "gp-body", "gp-symp" };

    pub fn savedDefault(id: []const u8, current: f64) f64 {
        for (legacy_switches) |key| if (std.mem.eql(u8, id, key)) return 0;
        return current;
    }

    pub fn restoreLegacySwitches(self: Machine, obj: std.json.ObjectMap) void {
        const set = self.set_param orelse return;
        for (legacy_switches) |id| {
            if (obj.get("params")) |pv| {
                if (pv == .object and pv.object.contains(id)) continue;
            }
            if (self.controlIndex(id) != null) set(self.state, id, 0);
        }
    }

    /// Set control `i` to `knob` (knob space) from the UI thread: through
    /// the machine's smoothed hand path, else as a restored value.
    pub fn setKnob(self: *const Machine, i: usize, knob: f32) void {
        if (self.set_knob) |f| return f(self.state, i, knob);
        const set = self.set_param orelse return;
        const info = (self.control_info orelse return)(self.state, i);
        set(self.state, info.id, (self.control_value orelse return)(self.state, i, knob));
    }

    pub fn controlCount(self: *const Machine) usize {
        const f = self.control_count orelse return 0;
        if (self.control_info == null) return 0;
        return f(self.state);
    }

    /// Index of the control with param id `id`.
    pub fn controlIndex(self: *const Machine, id: []const u8) ?usize {
        const info = self.control_info orelse return null;
        for (0..self.controlCount()) |i| {
            if (std.mem.eql(u8, info(self.state, i).id, id)) return i;
        }
        return null;
    }

    /// The machine one step inside this one, if it holds it.
    pub fn childAt(self: *const Machine, step: @import("automation.zig").Step) ?Child {
        const f = self.child orelse return null;
        var i: usize = 0;
        while (f(self.state, i)) |ch| : (i += 1) {
            if (ch.step.lane == step.lane and ch.step.slot == step.slot) return ch;
        }
        return null;
    }

    /// The machine `path` leads to from this one (itself when it's empty).
    pub fn inner(self: *const Machine, path: @import("automation.zig").Path) ?*const Machine {
        var m: *const Machine = self;
        for (path.slice()) |st| m = (m.childAt(st) orelse return null).mach;
        return m;
    }

    /// The note map to draw: the live one if the machine has it.
    pub fn noteLabels(self: *const Machine) []const NoteLabel {
        if (self.note_labels_fn) |f| return f(self.state);
        return self.note_labels;
    }
};

test "unison WALL is saved only when on and old projects load without it" {
    const alloc = std.testing.allocator;
    var u = Unison.init(8);
    u.setCount(4);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try u.writeJson(&out, alloc);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "wall") == null);

    u.setWide(true);
    u.setWall(true);
    out.clearRetainingCapacity();
    try u.writeJson(&out, alloc);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"wall\":true") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.items, .{});
    defer parsed.deinit();
    var v = Unison.init(8);
    v.applyJson(parsed.value);
    try std.testing.expect(v.isWide());
    try std.testing.expect(v.isWall());
    try std.testing.expect(!v.isDefault());

    var old = try std.json.parseFromSlice(std.json.Value, alloc, "{\"count\":4,\"detune\":20,\"spread\":0.7,\"blend\":0.75,\"voices\":8}", .{});
    defer old.deinit();
    v.applyJson(old.value);
    try std.testing.expect(!v.isWide());
    try std.testing.expect(!v.isWall());
}

test "wide unison fills whole groups and balances power and pitch" {
    var u = Unison.init(8);
    var mono = Unison.init(1);
    for (1..Unison.MAX_COUNT + 1) |n| {
        u.resizeStack(@intCast(n));
        mono.resizeStack(@intCast(n));
        try std.testing.expectEqual(@min(8, 16 / n), u.notes());
        try std.testing.expectEqual(n * u.notes(), u.poolSize());
        try std.testing.expectEqual(1, mono.notes());
        var power: f64 = 0;
        for (0..n) |k| {
            const a = Unison.placement(k, n, 1, 0.75, true, false);
            const b = Unison.placement(n - 1 - k, n, 1, 0.75, true, false);
            try std.testing.expectApproxEqAbs(a.pitch, -b.pitch, 1e-12);
            try std.testing.expectApproxEqAbs(a.pan, -b.pan, 1e-12);
            power += a.gain * a.gain;
        }
        try std.testing.expectApproxEqAbs(@as(f64, 1), power, 1e-12);
    }
}
