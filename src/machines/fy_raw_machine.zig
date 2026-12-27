//! Generic raw-DSP2 fy machine adapter.
//!
//! The host owns scheduling, state storage, params storage, note/event
//! routing, and buffers; fy owns the raw DSP2 entrypoints. The machine is
//! fully described by the `manifest` word in its .fy file (vocabulary in
//! machines/lib/manifest.fy, walker in src/machine_desc.zig) — entry words,
//! sizes, controls, panel layout, and the optional block-prepare word. The
//! adapter is generic: adding a machine never requires a Zig wrapper.

const std = @import("std");
const handoff = @import("../handoff.zig");
const builtin = @import("builtin");
const Fy = @import("fy").Fy;
const c = @import("../c.zig");
const machine = @import("../machine.zig");
const fy_host_mod = @import("../fy_host.zig");
const FyHost = fy_host_mod.FyHost;
const machine_desc = @import("../machine_desc.zig");
const dx7_algorithms = @import("../dx7_algorithms.zig");
const presets_mod = @import("../presets.zig");
const wav = @import("../wav.zig");
const convolver = @import("../convolver.zig");
const waveform = @import("../waveform.zig");
const keymap = @import("../keymap.zig");
const wavetable = @import("../wavetable.zig");
const wt_cache = @import("../wavetable_cache.zig");
const storage = @import("../storage.zig");
const package = @import("../package.zig");
const wte = @import("../wavetable_edit.zig");
const wavetable_file = @import("../wavetable_file.zig");
const wt_editor = @import("../ui/wt_editor.zig");
const native_dialog = @import("../native_dialog.zig");
const ui_core = @import("../ui/core.zig");
const ui_ctl = @import("../ui/controls.zig");
const ui_style = @import("../ui/style.zig");
const ui_menu = @import("../ui/menu.zig");
const synth_views = @import("../ui/synth_views.zig");
const automation = @import("../automation.zig");
const snapshot = @import("../snapshot.zig");
const analysis = @import("../bench/analysis.zig");
const Ui = ui_core.Ui;
const Rect = ui_core.Rect;

const MAX_STATE = 2048;
// A machine whose state is larger than MAX_STATE (the piano's mode banks)
// gets its regions from the heap at create instead of the inline buffer,
// up to this size per region.
const MAX_STATE_BIG = 32768;
const MAX_PARAMS = 4096;
// State regions: polyphonic voice machines get one per voice, effect
// machines use two (L/R). The region index reaches kernels as ctx.chan.
// Unison can grow a voice machine's pool up to Unison.MAX_POOL.
const MAX_REGIONS: usize = machine.Unison.MAX_POOL;
// Host-allocated buffers are sized in seconds at the highest sample rate we
// run at; kernels read the element count back from state and clamp, so a
// lower device rate just means extra headroom.
const BUFFER_SR = 96_000.0;
/// The rate a `convolver` IR is built for. The sample rate is only known
/// once rendering starts, and rebuilding for another one isn't done yet.
const CONV_SR = 48_000.0;
const MAX_BLOCK = 4096;
const MAX_OPTS = machine_desc.MAX_OPTS;
const MAX_CONTROLS = machine_desc.MAX_CONTROLS;
const MAX_STRIPS = machine_desc.MAX_STRIPS;
const RawCaller = Fy.Dsp2RawRepeatedCaller;
/// Dual-mono effects render both channels in one pass, the left in lane 0
/// and the right in lane 1 of NEON registers (fy lane mode): the same
/// samples as two scalar passes, at about half the arithmetic. Off (or a
/// word lane mode can't take) renders the two passes. `--no-neon`.
pub var neon_lanes: bool = true;
/// A dsp `ifte` whose mask comes from params picks one of several compiled
/// bodies per block, so the untaken arm costs nothing (docs/05 §Branching).
/// Off: every `ifte` if-converts, both arms computed. `--no-branches`.
pub var dsp_versioning: bool = true;
const RawSlots = Fy.Dsp2RawRepeatedSlots;

/// Tests build hundreds of instances of a few machines, and compiling one
/// costs about a second in a Debug build. Test builds compile each
/// (path, versioning) once per run and share the host; an instance still
/// gets its own descriptor, state, buffers and callers on it. Hosts live on
/// the C allocator for the whole run, out of the leak check.
pub const test_hosts = struct {
    const MAX = 64;
    var paths: [MAX][256]u8 = undefined;
    var path_lens: [MAX]usize = undefined;
    var versionings: [MAX]bool = undefined;
    var hosts: [MAX]*FyHost = undefined;
    var count: usize = 0;

    pub fn get(path: []const u8, versioning: bool) !*FyHost {
        for (0..count) |i| {
            if (versionings[i] == versioning and std.mem.eql(u8, paths[i][0..path_lens[i]], path)) return hosts[i];
        }
        if (count == MAX or path.len > paths[0].len) return error.TestHostCacheFull;
        const alloc = std.heap.c_allocator;
        const host = try alloc.create(FyHost);
        errdefer alloc.destroy(host);
        host.* = FyHost.init(alloc);
        host.fy.dsp2_versioning = versioning;
        errdefer host.deinit();
        try host.compileFile(path);
        @memcpy(paths[count][0..path.len], path);
        path_lens[count] = path.len;
        versionings[count] = versioning;
        hosts[count] = host;
        count += 1;
        return host;
    }
};

/// Where an instance's compiled host comes from: its own compile, the
/// app's host cache, or the test builds' shared hosts.
pub const HostSource = enum { own, cache, tests };

fn releaseHost(alloc: std.mem.Allocator, host: *FyHost, source: HostSource) void {
    switch (source) {
        .own => {
            host.deinit();
            alloc.destroy(host);
        },
        .cache => host_cache.release(host),
        .tests => {},
    }
}

/// Instances of one machine share one compiled host (docs/25 §Load time):
/// compiling a machine costs ~100 ms in a Debug build, and a song makes
/// dozens of instances of a few machines. Each instance still gets its own
/// descriptor, state, params, buffers and callers on it. `--no-machine-cache`
/// compiles every instance in a host of its own.
pub var share_hosts: bool = true;

/// The app's compiled hosts, by (machine path, versioning). A host is kept
/// after its last instance goes, so the registry's manifest compile and a
/// project reload reuse it; it is recompiled once any file it compiled (the
/// machine and everything it includes) changes on disk, so a livecoded edit
/// reaches the next instance. Hosts live on the C allocator for the whole
/// run; a stale host is freed when its last instance is.
pub const host_cache = struct {
    const MAX = 64;
    const MAX_FILES = 128;

    const Stamp = struct { path: []const u8 = "", sec: i64 = 0, nsec: i64 = 0 };

    const Entry = struct {
        path: [256]u8 = undefined,
        path_len: usize = 0,
        versioning: bool = true,
        host: ?*FyHost = null,
        refs: usize = 0,
        stale: bool = false,
        main: [256]u8 = undefined,
        files: [MAX_FILES]Stamp = undefined,
        file_count: usize = 0,
        /// Some file it compiled is beyond MAX_FILES: never trust it.
        overflow: bool = false,
    };

    var entries: [MAX]Entry = @splat(.{});

    // std.c.stat names a symbol std doesn't declare on aarch64 macOS.
    extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

    fn stamp(path: []const u8) ?Stamp {
        var zb: [1024]u8 = undefined;
        const z = std.mem.printSentinel(&zb, "{s}", .{path}, 0) catch return null;
        var st: std.c.Stat = undefined;
        if (stat(z.ptr, &st) != 0) return null;
        const t = st.mtime();
        return .{ .path = path, .sec = t.sec, .nsec = t.nsec };
    }

    fn fresh(e: *const Entry) bool {
        if (e.overflow) return false;
        for (e.files[0..e.file_count]) |f| {
            const now = stamp(f.path) orelse return false;
            if (now.sec != f.sec or now.nsec != f.nsec) return false;
        }
        return true;
    }

    fn drop(e: *Entry) void {
        if (e.host) |h| {
            h.deinit();
            std.heap.c_allocator.destroy(h);
        }
        e.* = .{};
    }

    pub fn acquire(path: []const u8, versioning: bool) !*FyHost {
        for (&entries) |*e| {
            const h = e.host orelse continue;
            if (e.stale or e.versioning != versioning or !std.mem.eql(u8, e.path[0..e.path_len], path)) continue;
            if (fresh(e)) {
                e.refs += 1;
                return h;
            }
            e.stale = true;
            if (e.refs == 0) drop(e);
        }
        if (path.len > 256) return error.MachinePathTooLong;
        const slot = for (&entries) |*e| {
            if (e.host == null) break e;
        } else for (&entries) |*e| {
            if (e.refs == 0) {
                drop(e);
                break e;
            }
        } else return error.HostCacheFull;

        // Stamp before compiling, so an edit that lands mid-compile shows
        // as a change next time.
        @memcpy(slot.main[0..path.len], path);
        slot.files[0] = stamp(path) orelse return error.FileNotFound;
        slot.files[0].path = slot.main[0..path.len];
        const alloc = std.heap.c_allocator;
        const host = try alloc.create(FyHost);
        errdefer alloc.destroy(host);
        host.* = FyHost.init(alloc);
        host.fy.dsp2_versioning = versioning;
        errdefer host.deinit();
        try host.compileFile(path);

        slot.file_count = 1;
        slot.overflow = false;
        // Included files' paths are the keys of fy's file map, owned by
        // the host for as long as it lives.
        var it = host.fy.file_ns_map.keyIterator();
        while (it.next()) |k| {
            if (slot.file_count == MAX_FILES) {
                slot.overflow = true;
                break;
            }
            slot.files[slot.file_count] = stamp(k.*) orelse Stamp{ .path = k.*, .sec = -1 };
            slot.file_count += 1;
        }
        @memcpy(slot.path[0..path.len], path);
        slot.path_len = path.len;
        slot.versioning = versioning;
        slot.host = host;
        slot.refs = 1;
        slot.stale = false;
        return host;
    }

    pub fn release(host: *FyHost) void {
        for (&entries) |*e| if (e.host == host) {
            e.refs -|= 1;
            if (e.stale and e.refs == 0) drop(e);
            return;
        };
    }
};

pub const Mode = machine_desc.Mode;

/// Kernel ABI context (docs/04 §Kernel ABI), mirrored by `Ctx` in
/// kernels/00-primitives/ctx.fy. Every entry word gets a pointer to this;
/// the host refreshes it before each call. All cells are 8 bytes so the
/// fy ustruct (f64 fields) lines up; `data` is a pointer read with p@64.
pub const KernelCtx = extern struct {
    sr: f64 = 48_000,
    inv_sr: f64 = 1.0 / 48_000.0,
    tempo: f64 = 120,
    beat: f64 = 0,
    frames: f64 = 0,
    chan: f64 = 0,
    hz: f64 = 0,
    vel: f64 = 0,
    pitch: f64 = 0,
    data: usize = 0,
    legato: f64 = 0,
    // Per-note expression (docs/22), for note-expr words.
    pressure: f64 = 0.5,
    slide: f64 = 0,
    gain: f64 = 1,
    // Unison (docs/08 §Unison), at note-on: the voice's place in its note's
    // group (-1..1), and a start phase (0..1) for oscillators that free-run
    // from 0. Both 0 for a voice playing alone.
    uni: f64 = 0,
    phase: f64 = 0,
    // The machine's sample clock: where the block (or smoothing sub-block)
    // starts in block-prepare, derive and prepare; the event's own sample
    // in note hooks. Voices that share one modulator (a global LFO, a
    // shared noise source) agree on its phase through it.
    clock: f64 = 0,
    // The machine's shared region (manifest `shared-size!`), 0 = none.
    shared: usize = 0,
};

/// One sample's audio lanes, mirrored by `Io` in ctx.fy. Render words get a
/// pointer that the repeated caller advances by @sizeOf(IoFrame) per sample.
/// out_l is first so a stage handed io can store through it as `out`.
pub const IoFrame = extern struct {
    out_l: f64 = 0,
    out_r: f64 = 0,
    in_l: f64 = 0,
    in_r: f64 = 0,
    det: f64 = 0,
    /// Signed detector audio: the key pair when keyed, else the input
    /// pair; never swapped for the dual-mono R pass (docs/24 §Prerequisites).
    sc_l: f64 = 0,
    sc_r: f64 = 0,
    /// The input convolved with the machine's `convolver` IR, N late.
    cv_l: f64 = 0,
    cv_r: f64 = 0,
};
const IO_STRIDE: u12 = @sizeOf(IoFrame);
/// Knob smoothing (docs/17 D, docs/08 §2): the normalized knob position
/// glides to its target with this time constant, so exp-curve knobs sweep
/// perceptually evenly. While any knob moves, the block renders in
/// SMOOTH_CHUNK-sample sub-blocks with params re-synced between them.
pub const SMOOTH_TAU_S: f64 = 0.02;
pub const SMOOTH_CHUNK: usize = 32;
pub const SMOOTH_EPS: f32 = 1e-5;
/// An automated knob within this of its curve stops gliding and follows it;
/// a lane jump bigger than AUTO_JUMP in one chunk glides instead.
const AUTO_CATCH: f32 = 1e-3;
const AUTO_JUMP: f32 = 0.05;
/// mod_shown when no macro sets the control: a NaN no value can be.
const MOD_NONE: u32 = 0x7fc0_0bad;

/// -120 dBFS: a released voice whose whole-block contribution stays below
/// this stops rendering until its next note-on.
const IDLE_FLOOR: f64 = 1e-6;
const Control = machine_desc.Control;
const Display = machine_desc.Display;

const ControlVersion = struct { targets: [MAX_CONTROLS]u32 = @splat(0), snaps: [MAX_CONTROLS]u64 = @splat(0) };
const Gutter = enum {
    auto,
    piano,
    names,
    fn next(g: Gutter) Gutter {
        return switch (g) {
            .auto => .piano,
            .piano => .names,
            .names => .auto,
        };
    }
    fn label(g: Gutter) []const u8 {
        return switch (g) {
            .auto => "ROLL AUTO",
            .piano => "ROLL PIANO",
            .names => "ROLL NAMES",
        };
    }
};
// Longer than any zone name, so it cannot collide with a sample.
const gutter_key = "slab.sampler.piano-roll.gutter-mode";
comptime {
    std.debug.assert(gutter_key.len > keymap.NAME_MAX);
}
const mapping = @import("sampler_map.zig");
const timeline = @import("../ui/timeline.zig");
const AssetBinding = struct { ptr: usize = 0, len: usize = 0, sr: f64 = 0 };
const AssetVersion = struct {
    bindings: [machine_desc.MAX_ASSETS]AssetBinding = @splat(.{}),
    generation: u64 = 0,
    reset_generation: u64 = 0,
    edits: keymap.ZoneEdits = .{},
    conv: ?*convolver.Convolver = null,
};
const RetiredAsset = struct {
    sample: wav.Sample = .{ .data = &.{}, .sample_rate = 0 },
    table: wavetable.Table = .{},
    map: keymap.Keymap = .{},
    aa: []f64 = &.{},
    conv: ?*convolver.Convolver = null,
};

// Audio -> UI telemetry. UI never dereferences mutable DSP state/rings.
// Storage is allocated on the first panel request; audio copies only when
// requested, and the UI-owned slot cannot be reused while drawing.
const GraphicSamples = [2][GRAPHIC_FFT]f64;
const amp_display = @import("amp_display.zig");
const DisplaySnapshot = struct {
    amp: amp_display.Response = .{},
    state: [2][MAX_STATE]u8 align(8) = @splat(@splat(0)),
    selected_state: [MAX_STATE]u8 align(8) = @splat(0),
    voice: ?usize = null,
    pitch: f64 = 48,
    sr: f64 = 48_000,
    tempo: f64 = 120,
    regions: usize = 1,
    failed: bool = false,
    scope: [SCOPE_LEN]f32 = @splat(0),
    scope_head: usize = 0,
    kit_hits: u16 = 0,
    heads: [MAX_REGIONS]f64 = @splat(-1),
    graphics: [machine_desc.MAX_DISPLAYS]?[2][]const f64 = @splat(null),
};
const GraphicProbe = struct { display: usize, buffer: usize, wpos: usize };
const DisplayTelemetry = struct {
    versions: handoff.Latest(DisplaySnapshot) = .init(.{}),
    requested: std.atomic.Value(bool) = .init(false),
    probes: [machine_desc.MAX_DISPLAYS]GraphicProbe = undefined,
    count: usize = 0,
    // One set of graphic windows per owned slot; their lifetime follows
    // that slot, even when UI holds its view through many publications.
    graphic_storage: []GraphicSamples = &.{},
};
const empty_display = DisplaySnapshot{};

pub const FyRawMachine = struct {
    host: *FyHost,
    /// The contents of every file its host compiled, hashed at creation
    /// (docs/27 §Provenance): a livecoded edit changes it.
    code_hash: u64 = 0,
    // The host is test_hosts' (test builds): deinit leaves it alone.
    host_source: HostSource = .own,
    desc: machine_desc.Desc,
    // Per-region state: effect machines run L through region 0 and R through
    // region 1 so per-channel state never cross-talks; polyphonic voice
    // machines get one region per voice.
    state_buf: [MAX_REGIONS * MAX_STATE]u8 align(8) = @splat(0),
    // Heap regions for state over MAX_STATE, MAX_REGIONS of state_stride
    // bytes; empty otherwise. Use stateRegion, never state_buf directly.
    big_state: []align(8) u8 = &.{},
    state_stride: usize = MAX_STATE,
    // The machine's shared region and its render word (docs/04 §Shared
    // state). The word runs while a voice sounds, and after, until its own
    // output stays under IDLE_FLOOR for a block.
    shared_mem: []align(8) u8 = &.{},
    shared_slots: RawSlots = .{},
    shared_caller: ?RawCaller = null,
    shared_awake: bool = false,
    shared_peak: f64 = 0,
    // Gated shared words (manifest `shared-gated!`): each sleeps until its
    // gate f64 in the shared region is set, and again once it goes quiet.
    gated_slots: [machine_desc.MAX_GATED]RawSlots = @splat(.{}),
    gated_caller: [machine_desc.MAX_GATED]?RawCaller = @splat(null),
    gated_awake: [machine_desc.MAX_GATED]bool = @splat(false),
    gated_peak: [machine_desc.MAX_GATED]f64 = @splat(0),
    params_buf: [MAX_PARAMS]u8 align(8) = @splat(0),
    io: [MAX_BLOCK]IoFrame = @splat(.{}),
    kctx: KernelCtx = .{},
    /// Lane mode's right channel: its io frames (in_l holds R) and ctx
    /// (chan = 1), beside `io` and `kctx` for the left.
    io_r: [MAX_BLOCK]IoFrame = @splat(.{}),
    kctx_r: KernelCtx = .{},
    /// A unison voice's own frames, panned into `io` after its pass.
    io_u: [MAX_BLOCK]IoFrame = @splat(.{}),
    render_lanes_slots: RawSlots = .{},
    render_lite_lanes_slots: RawSlots = .{},
    render_lanes_caller: ?RawCaller = null,
    render_lite_lanes_caller: ?RawCaller = null,
    prepare_slots: RawSlots = .{},
    note_on_slots: RawSlots = .{},
    note_off_slots: RawSlots = .{},
    render_slots: RawSlots = .{},
    render_lite_slots: RawSlots = .{},
    block_prepare_slots: RawSlots = .{},
    prepare_caller: ?RawCaller = null,
    note_on_caller: ?RawCaller = null,
    note_off_caller: ?RawCaller = null,
    note_expr_slots: RawSlots = .{},
    note_expr_caller: ?RawCaller = null,
    render_caller: ?RawCaller = null,
    render_lite_caller: ?RawCaller = null,
    // Control-rate hook (docs/04): run on a voice every control_period
    // samples of its render, counted from note-on; voice_ctl_left is how
    // many samples each voice has before its next call.
    control_slots: RawSlots = .{},
    control_caller: ?RawCaller = null,
    voice_ctl_left: [MAX_REGIONS]usize = @splat(0),
    // Optional per-block dsp2 word (params sample-rate --): coefficient fills
    // that must not run per sample, e.g. the MS-20 svf profile region.
    block_prepare_caller: ?RawCaller = null,
    control_versions: handoff.Latest(ControlVersion) = .init(.{}),
    control_snaps: [MAX_CONTROLS]u64 = @splat(0), // UI-owned
    audio_snaps: [MAX_CONTROLS]u64 = @splat(0),
    audio_control_bits: [MAX_CONTROLS]u32 = @splat(0),
    control_edit_depth: usize = 0, // UI-only transaction nesting
    raw_control_bits: [MAX_CONTROLS]std.atomic.Value(u32) = undefined,
    // Audio-owned smoothing and snap requests adopted with control targets:
    // preset/project/param sets jump, drags glide.
    smooth_norm: [MAX_CONTROLS]f32 = @splat(0),
    // Set by a control edit (UI thread), taken by the engine's idle skip:
    // a sleeping machine renders again so the edit reaches its params.
    wake_req: std.atomic.Value(bool) = .init(false),
    snap_req: [MAX_CONTROLS]bool = @splat(true), // audio-owned
    // Automation (docs/22). Audio thread: this chunk's lane value per
    // control, and whether a gliding control has caught up with its curve
    // (then it follows exactly instead of lagging the 20 ms smoother).
    auto_on: [MAX_CONTROLS]bool = @splat(false),
    auto_val: [MAX_CONTROLS]f32 = @splat(0),
    auto_locked: [MAX_CONTROLS]bool = @splat(false),
    // A rack's macro (docs/42 §Reaching the target), audio-owned: it wins
    // over the lane and the hand, and follows like a lane does. mod_shown
    // is the value for the panel (NaN bits: none).
    mod_on: [MAX_CONTROLS]bool = @splat(false),
    mod_val: [MAX_CONTROLS]f32 = @splat(0),
    mod_shown: [MAX_CONTROLS]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(MOD_NONE)),
    // UI writes, audio reads: a manual override of an automated control,
    // 0 none, 1 held (touch), 2 sticky until the transport starts.
    auto_override: [MAX_CONTROLS]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(0)),
    // UI thread: the automated value each control shows (null = no lane),
    // set by the host every frame, and a pending request for the host.
    ui_auto: [MAX_CONTROLS]?f32 = @splat(null),
    auto_request: ?machine.AutoRequest = null,
    // The control a drag holds this frame (automation recording).
    touch: ?machine.Touch = null,
    ctx_control: usize = 0,
    panel_w: f32 = 128,
    failed: bool = false, // audio-owned; UI reads published telemetry
    display_telemetry: std.atomic.Value(?*DisplayTelemetry) = .init(null),
    // Active panel tab for paged machines (index into desc.pages). Per
    // instance, UI-thread only.
    ui_tab: usize = 0,
    // Modulation (docs/15 §Modulation), UI thread: the source dragged from
    // the dock (desc.mods index + 1, 0 none), and the places a drop can
    // land, drawn this frame and the last (a drop lands on the last
    // frame's, which covers the whole panel).
    mod_drag: usize = 0,
    mod_targets: [MOD_TARGETS]ModTarget = undefined,
    mod_target_n: usize = 0,
    mod_prev: [MOD_TARGETS]ModTarget = undefined,
    mod_prev_n: usize = 0,
    // The hovered destination knob's index (this frame's, last frame's;
    // 0 none): the matrix display lights the rows that reach it.
    mod_hot_next: usize = 0,
    mod_hot: usize = 0,
    // A scope-display's ring: the audio thread appends each block's
    // output, mono, and moves the head. UI reads an owned telemetry copy.
    amp_offsets: ?[2]usize = null,
    has_scope: bool = false,
    stereo_scope: bool = false,
    kit_piece: ?usize = null,
    head_offsets: ?[2]usize = null,
    wave_view: WaveView = .{},
    wave_snap: bool = false,
    tail_trace: ?TailTrace = null,
    show_decay: bool = false, // UI only
    scope_buf: [SCOPE_LEN]f32 = @splat(0),
    scope_head: std.atomic.Value(usize) = .init(0),
    // Generic derived-params hook (params derive-data --): a machine-declared
    // dsp2 word run each block to compute params from controls + opaque data.
    derive_slots: RawSlots = .{},
    derive_caller: ?RawCaller = null,
    preset_dir: [512]u8 = @splat(0),
    preset_dir_len: usize = 0,
    presets: presets_mod.List = .{},
    current_preset_idx: i32 = -1,
    // A sidechain key was connected on the last render [the manifest's
    // key-flag param]. Audio thread.
    keyed: bool = false,
    // What the current preset sets each control to (stored form: norm, or
    // the option index), and which controls it names - the panel's
    // "modified" marker compares the knobs against these. UI thread.
    preset_ref: [MAX_CONTROLS]f32 = @splat(0),
    preset_ref_on: [MAX_CONTROLS]bool = @splat(false),
    // Host-allocated audio buffers (manifest `buffer` requests), one per
    // state region: per channel for effects, per voice for voice machines.
    // Base pointer + element count are injected into each region's state
    // at the request's introspected offsets.
    buffer_mem: [machine_desc.MAX_BUFFERS][MAX_REGIONS][]f64 = @splat(@as([MAX_REGIONS][]f64, @splat(&.{}))),
    // Read-only audio assets loaded from disk at create (manifest `asset`),
    // shared across voices via params.
    asset_versions: handoff.Latest(AssetVersion) = .init(.{}),
    asset_retired: handoff.Retirement(RetiredAsset, 64) = .{},
    asset_generation: u64 = 0, // UI-owned
    asset_reset_generation: u64 = 0, // UI-owned
    audio_reset_generation: u64 = 0,
    asset_mem: [machine_desc.MAX_ASSETS]wav.Sample = @splat(.{ .data = &.{}, .sample_rate = 0 }),
    // Wavetable assets (manifest `wavetable`): the mipmapped frames built
    // from asset_mem, which stays loaded for the waveform display.
    asset_wt: [machine_desc.MAX_ASSETS]wavetable.Table = @splat(.{}),
    /// The `convolver` asset's engine, built for CONV_SR; null without
    /// one. UI owns the latest and publishes it with the asset bindings;
    /// renderEffectBlock fills io.cv-l / io.cv-r from the adopted one.
    conv: ?*convolver.Convolver = null,
    conv_audio: ?*convolver.Convolver = null,
    // Keymap assets (manifest `keymap`): the loaded pool + zone table.
    asset_keymap: [machine_desc.MAX_ASSETS]keymap.Keymap = @splat(.{}),
    /// A keymap's pool low-passed ahead of its stored rate
    /// (`keymap-antialias`), what the kernel reads when present, and the
    /// control value it was built for.
    aa_pool: [machine_desc.MAX_ASSETS][]f64 = @splat(&.{}),
    aa_built: [machine_desc.MAX_ASSETS]f64 = @splat(-1),
    // A valid silent target for assets that failed to load, so a kernel's
    // clamped read hits real zeroed memory instead of an empty slice's ptr.
    // Long enough for an interpolator reading around the guard index.
    asset_silence: [32]f64 align(8) = @splat(0), // covers the voice's 26-tap read
    // The zone table an empty keymap points at: every slot unused.
    empty_zones: [keymap.MAX_ZONES]keymap.Zone = @splat(keymap.unused_zone),
    // Each asset's current source path (the manifest default, or what LOAD
    // picked), for the project file.
    asset_path: [machine_desc.MAX_ASSETS][storage.MAX_PATH]u8 = undefined,
    asset_path_len: [machine_desc.MAX_ASSETS]usize = @splat(0),
    // Sampler zone editing, for the keymap asset: the per-zone edits the
    // voice reads through a params pointer, the zone the panel has
    // selected, the piano roll's key names for a kit, and the zone list's
    // hit lights (the voice writes zone_edits.hit / .last).
    zone_edits: keymap.ZoneEdits = .{}, // UI settings only
    published_zone_edits: keymap.ZoneEdits = .{},
    audio_zone_edits: keymap.ZoneEdits = .{},
    zone_hits: [keymap.MAX_ZONES]std.atomic.Value(u64) = @splat(.init(0)),
    zone_last: std.atomic.Value(u64) = .init(@bitCast(@as(f64, -1))),
    /// Reversed sounds and sounds copied onto keys, applied on every load.
    zone_derive: keymap.Derive = .{},
    zone_sel: usize = 0,
    /// The zone row a right-click opened the zone menu on.
    zone_ctx: usize = 0,
    // The zone list shows one row per zone name: velocity layers and round
    // robins of one sound (an SFZ label, a repeated file) edit together.
    zone_row_first: [keymap.MAX_ZONES]u16 = undefined,
    zone_row_of: [keymap.MAX_ZONES]u16 = undefined,
    zone_row_count: usize = 0,
    zone_follow_moved: bool = false,
    gutter: Gutter = .auto,
    map_view: bool = false,
    map_edits: mapping.Edits = mapping.empty,
    map_tables: ?*mapping.Tables = null,
    map_editor: mapping.Editor = .{},
    zone_follow: bool = false,
    zone_scroll: usize = 0,
    zone_last_seen: f64 = -1,
    zone_hit_seen: [keymap.MAX_ZONES]f64 = @splat(0),
    zone_flash: [keymap.MAX_ZONES]f32 = @splat(0),
    // The zone the waveform's peak cache holds (maxInt: rebuild), and its
    // sample's peak, for the normalized drawing and the readout.
    wave_zone: usize = std.math.maxInt(usize),
    wave_peak: f64 = 0,
    km_labels: [keymap.MAX_ZONES]machine.NoteLabel = undefined,
    km_label_count: usize = 0,
    // True once LOAD, a preset or a project replaced the manifest default.
    asset_loaded: [machine_desc.MAX_ASSETS]bool = @splat(false),
    // Peak pyramid per asset for oscillogram drawing (UI thread only).
    asset_cache: [machine_desc.MAX_ASSETS]waveform.PeakCache = @splat(.{}),
    // Display name (basename) of each asset's currently loaded file.
    asset_label: [machine_desc.MAX_ASSETS][96]u8 = undefined,
    asset_label_len: [machine_desc.MAX_ASSETS]usize = @splat(0),
    // The wavetable editor (docs/15 §Wavetable editor): a doc for each
    // wavetable asset EDIT has opened, whether it changed since its file
    // was written, and the asset the editor has open over the panel (with
    // its oscillator's name for the caption).
    wt_docs: [machine_desc.MAX_ASSETS]?*wte.Doc = @splat(null),
    wt_unsaved: [machine_desc.MAX_ASSETS]bool = @splat(false),
    /// A table edit since the host last asked (take_edited).
    wt_edited: bool = false,
    wt_editing: ?usize = null,
    wt_osc: [32]u8 = undefined,
    wt_osc_len: usize = 0,
    // The library name the editing table was last copied to (LIBRARY),
    // shown until the next edit.
    wt_lib: [48]u8 = undefined,
    wt_lib_len: usize = 0,
    wt_view: wt_editor.View = .{},
    // Stored so runtime sample loads can (re)allocate without a passed alloc.
    alloc: std.mem.Allocator = undefined,
    // Voice allocator (voice machines with desc.voices > 1). Voices are
    // never freed — like the Juno-106, every voice always renders; note-on
    // takes the oldest un-gated voice, else steals the oldest gated one.
    // Note-offs and expression find a voice by note id (clip and arp notes
    // carry one), else by pitch (held keys are -1): sameNote.
    voice_pitch: [MAX_REGIONS]f32 = @splat(-1),
    voice_gate: [MAX_REGIONS]bool = @splat(false),
    voice_age: [MAX_REGIONS]u64 = @splat(0),
    age_counter: u64 = 0,
    // Samples rendered so far, and when each voice's note started on that
    // clock: poly legato tells a hammer-on from a chord by the gap.
    clock: u64 = 0,
    event_clock: u64 = 0,
    voice_on_clock: [MAX_REGIONS]u64 = @splat(0),
    // Mono machines (1 voice, melodic): held-note stack, newest last, for
    // last-note priority. Releasing the sounding note falls back to the
    // newest still-held one as a legato retrigger.
    mono_held: [16]f32 = undefined,
    mono_held_id: [16]i32 = undefined,
    mono_held_n: usize = 0,
    // The rate and tempo params were last derived at: a reset re-derives
    // at them, so what the host reads from params (latency) stays valid.
    controls_dirty: bool = false, // audio-owned, cleared by parameter preparation
    reported_latency: std.atomic.Value(u32) = .init(0),
    synced_sr: f64 = 48_000,
    synced_tempo: f64 = 120,
    // The note id each voice plays (-1: a source without ids). Note-offs
    // and expression match by id, so a bent note is still found.
    voice_note_id: [MAX_REGIONS]i32 = @splat(-1),
    // Idle voices are skipped entirely (docs/17 D6). A voice wakes on
    // note-on and goes idle once released and its contribution stays under
    // IDLE_FLOOR for a whole block. voice_peak is this block's max |delta|
    // the voice added to the shared out lane.
    voice_idle: [MAX_REGIONS]bool = @splat(true),
    voice_peak: [MAX_REGIONS]f64 = @splat(0),
    // out_l before a voice's pass, to measure what that voice added.
    voice_snap: [MAX_BLOCK]f64 = @splat(0),
    // Host unison (docs/08 §Unison). `unison` is the UI's settings; the
    // rest is the audio thread's. `pool` is the regions in use. A note's
    // voices share one voice_age; voice_uni_k/_n place each in its group
    // (n 1: alone), voice_jit is its random detune nudge, and voice_expr
    // its last pitch, pressure, slide and gain, to retune it when DETUNE
    // moves.
    unison: machine.Unison = machine.Unison.init(1),
    pool: usize = 1,
    uni_count: usize = 1,
    uni_detune: f32 = machine.Unison.DEF_DETUNE,
    uni_spread: f32 = machine.Unison.DEF_SPREAD,
    uni_blend: f32 = machine.Unison.DEF_BLEND,
    uni_wide: bool = false,
    uni_wall: bool = false,
    uni_rng: u64 = 0x9E37_79B9_7F4A_7C15,
    // Some voice renders through the panned path this block.
    uni_panned: bool = false,
    voice_uni_k: [MAX_REGIONS]u8 = @splat(0),
    voice_uni_n: [MAX_REGIONS]u8 = @splat(1),
    voice_jit: [MAX_REGIONS]f32 = @splat(0),
    voice_expr: [MAX_REGIONS][4]f64 = @splat(.{ 60, 0.5, 0, 1 }),
    // Per-frame meter ballistics (meter display kind). One per machine; a
    // limiter has a single meter. Updated on the UI thread from live state.
    meter_ui: MeterUi = .{},
    // Spectrum ballistics for the graphic EQ display. UI thread.
    graphic_ui: GraphicUi = .{},

    pub fn create(alloc: std.mem.Allocator, path: []const u8) !*FyRawMachine {
        return createWithSource(alloc, path, if (builtin.is_test) .tests else if (share_hosts) .cache else .own);
    }

    /// A replacement prepared while another instance renders. Its compiler
    /// and executable image are private; no active host is mutated.
    pub fn createIsolated(alloc: std.mem.Allocator, path: []const u8) !*FyRawMachine {
        return createWithSource(alloc, path, .own);
    }

    fn createWithSource(alloc: std.mem.Allocator, path: []const u8, source: HostSource) !*FyRawMachine {
        const self = try alloc.create(FyRawMachine);
        errdefer alloc.destroy(self);
        const host = switch (source) {
            .tests => try test_hosts.get(path, dsp_versioning),
            .cache => try host_cache.acquire(path, dsp_versioning),
            .own => blk: {
                const h = try alloc.create(FyHost);
                errdefer alloc.destroy(h);
                h.* = FyHost.init(alloc);
                h.fy.dsp2_versioning = dsp_versioning;
                errdefer h.deinit();
                try h.compileFile(path);
                break :blk h;
            },
        };
        errdefer releaseHost(alloc, host, source);
        const desc = try machine_desc.read(host);
        if (desc.state_size > MAX_STATE_BIG or desc.params_size > MAX_PARAMS) return error.RawMachineStorageTooLarge;
        if (desc.voices > MAX_REGIONS) return error.RawMachineTooManyVoices;

        try validateWord(host, desc.renderWord());
        if (desc.renderLiteWord()) |word| try validateWord(host, word);
        if (desc.renderLiteWord() != null and desc.render_lite_sel + 8 > desc.params_size) return error.InvalidMachineDesc;
        if (desc.key_flag > 0 and desc.key_flag - 1 + 8 > desc.params_size) return error.InvalidMachineDesc;
        if (desc.latency_sel > 0 and desc.latency_sel - 1 + 8 > desc.params_size) return error.InvalidMachineDesc;
        if (desc.prepareWord()) |word| try validateWord(host, word);
        if (desc.noteOnWord()) |word| try validateWord(host, word);
        if (desc.noteOffWord()) |word| try validateWord(host, word);
        if (desc.blockPrepareWord()) |word| try validateWord(host, word);

        self.* = .{
            .host = host,
            .code_hash = codeHashOf(host, path),
            .host_source = source,
            .desc = desc,
            .panel_w = desc.panel_w,
            .alloc = alloc,
            .unison = machine.Unison.init(@intCast(@max(desc.voices, 1))),
            .pool = @max(desc.voices, 1),
        };
        for (desc.displays[0..desc.display_count]) |*d| {
            if ((d.kind == .waveform or d.kind == .segments) and d.offsets[1] > 0)
                self.head_offsets = d.offsets[0..2].*;
            if (d.kind == .amp) self.amp_offsets = d.offsets[1..3].*;
            if (d.kind == .kit) self.kit_piece = d.offsets[0];
            if (d.kind == .scope or d.kind == .stereo_scope) self.has_scope = true;
            if (d.kind == .stereo_scope) self.stereo_scope = true;
            if (d.kind == .decay and desc.stereo) {
                if (prefixedCtl(self, d.sourceSlice(), "-mix")) |i|
                    self.tail_trace = .{ .mix_offset = desc.controls[i].offset };
            }
        }
        if (self.has_scope) self.tail_trace = null;
        if (presets_mod.dirFromMachinePath(self.preset_dir[0..], path)) |dir| {
            self.preset_dir_len = dir.len;
            self.presets = presets_mod.scanMachine(dir, self.machineId());
        }
        if (desc.state_size > MAX_STATE) {
            self.state_stride = std.mem.alignForward(usize, desc.state_size, 64);
            self.big_state = try alloc.alignedAlloc(u8, .@"8", MAX_REGIONS * self.state_stride);
            @memset(self.big_state, 0);
        }
        errdefer if (self.big_state.len > 0) alloc.free(self.big_state);
        if (desc.shared_size > 0) {
            self.shared_mem = try alloc.alignedAlloc(u8, .@"8", std.mem.alignForward(usize, desc.shared_size, 8));
            @memset(self.shared_mem, 0);
            self.kctx.shared = @intFromPtr(self.shared_mem.ptr);
        }
        errdefer if (self.shared_mem.len > 0) alloc.free(self.shared_mem);
        try self.allocBuffers(alloc);
        errdefer self.freeBuffersUpTo(alloc, self.desc.buffer_count);
        try self.loadAssets(alloc, path);
        errdefer self.freeAssets(alloc);
        try self.compileCallers();
        self.initRawControls(); // runs block-prepare, which reads asset SR
        self.host.sealDefinitions();
        return self;
    }

    // Load each declared asset (path relative to the machine's directory)
    // into f64 mono and inject ptr/len/native-sr into params. Missing files
    // are non-fatal: the asset stays empty (len 0) and the voice is silent
    // until something is loaded at runtime (Phase B).
    fn loadAssets(self: *FyRawMachine, alloc: std.mem.Allocator, machine_path: []const u8) !void {
        const dir = std.fs.path.dirname(machine_path) orelse ".";
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
            var pbuf: [768]u8 = undefined;
            const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir, req.fileSlice() }) catch continue;
            if (req.keymap) {
                self.asset_keymap[ai] = if (keymap.loadWindow(alloc, full, req.window)) |km| (if (req.window > 0) km else keymap.withMips(alloc, km)) else |_| keymap.Keymap{};
                self.aa_pool[ai] = self.buildAntialias(ai, &self.asset_keymap[ai]) orelse &.{};
                self.keymapChanged(ai);
            } else {
                self.asset_mem[ai] = wav.load(alloc, full) catch wav.Sample{ .data = &.{}, .sample_rate = 0 };
                self.asset_cache[ai].build(alloc, self.asset_mem[ai].data) catch {};
                if (req.wavetable and self.asset_mem[ai].data.len > 0) {
                    self.asset_wt[ai] = wt_cache.acquire(alloc, self.asset_mem[ai].data, self.asset_mem[ai].frame_size, !self.asset_mem[ai].levels_kept) catch .{};
                }
                if (req.convolver and self.conv == null) self.conv = buildConvolver(alloc, full);
            }
            self.setAssetSource(ai, full);
        }
        self.publishAssets(false);
        self.adoptAssets();
        self.injectAssets();
    }

    /// Remember where an asset came from, and label it: the file name,
    /// plus the zone count for a keymap of more than one.
    fn setAssetSource(self: *FyRawMachine, ai: usize, path: []const u8) void {
        const np = @min(path.len, self.asset_path[ai].len);
        @memcpy(self.asset_path[ai][0..np], path[0..np]);
        self.asset_path_len[ai] = np;
        const base = std.fs.path.basename(path);
        const zones = self.asset_keymap[ai].count;
        const label = if (self.desc.assets[ai].keymap and zones > 1)
            std.fmt.bufPrint(&self.asset_label[ai], "{s} / {d} ZONES", .{ base, zones }) catch base
        else
            base;
        const n = @min(label.len, self.asset_label[ai].len);
        std.mem.copyForwards(u8, self.asset_label[ai][0..n], label[0..n]);
        self.asset_label_len[ai] = n;
    }

    /// The asset's current source path ("" if none): what a project saves.
    pub fn assetPath(self: *const FyRawMachine, ai: usize) []const u8 {
        return self.asset_path[ai][0..self.asset_path_len[ai]];
    }

    fn buildConvolver(alloc: std.mem.Allocator, path: []const u8) ?*convolver.Convolver {
        var ir = wav.loadStereo(alloc, path) catch return null;
        defer ir.deinit(alloc);
        if (ir.data.len == 0) return null;
        return convolver.Convolver.init(alloc, ir.data, if (ir.isStereo()) ir.right else null, ir.sample_rate, CONV_SR) catch null;
    }

    fn freeAssets(self: *FyRawMachine, alloc: std.mem.Allocator) void {
        if (self.conv) |cv| cv.deinit(alloc);
        self.conv = null;
        if (self.map_tables) |tables| alloc.destroy(tables);
        self.map_tables = null;
        self.asset_retired.drain(self, disposeAsset);
        for (self.asset_mem[0..self.desc.asset_count], 0..) |*s, ai| {
            if (s.data.len > 0) alloc.free(s.data);
            s.* = .{ .data = &.{}, .sample_rate = 0 };
            self.asset_keymap[ai].deinit(alloc);
            wt_cache.release(alloc, &self.asset_wt[ai]);
            if (self.aa_pool[ai].len > 0) alloc.free(self.aa_pool[ai]);
            self.aa_pool[ai] = &.{};
            self.asset_cache[ai].deinit(alloc);
            self.dropTableDoc(ai);
        }
    }

    /// Forget the editor's doc for asset `ai` (a new file replaced it).
    fn dropTableDoc(self: *FyRawMachine, ai: usize) void {
        if (self.wt_docs[ai]) |d| {
            d.deinit();
            self.alloc.destroy(d);
        }
        self.wt_docs[ai] = null;
        self.wt_unsaved[ai] = false;
        if (self.wt_editing == ai) self.wt_editing = null;
    }

    /// The anti-aliased pool for keymap `ai` as `km`, at its control's
    /// current value; null when the asset has none or it can't be built.
    fn buildAntialias(self: *FyRawMachine, ai: usize, km: *const keymap.Keymap) ?[]f64 {
        const req = &self.desc.assets[ai];
        if (req.aa_control_len == 0 or km.count == 0) return null;
        const rate = controlValueById(self, req.aaControl()) orelse return null;
        if (!(rate > 0)) return null;
        const pool = keymap.antialias(self.alloc, km, rate * req.aa_ratio, rate, req.aa_cap) catch return null;
        self.aa_built[ai] = rate;
        return pool;
    }

    /// Rebuild every anti-aliased pool whose control moved since it was
    /// built. UI prepares and publishes it; the pool keeps its layout,
    /// so sounding voices carry on.
    fn refreshAntialias(self: *FyRawMachine) void {
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
            if (!req.keymap or req.aa_control_len == 0) continue;
            const rate = controlValueById(self, req.aaControl()) orelse continue;
            if (rate == self.aa_built[ai] and self.aa_pool[ai].len == self.asset_keymap[ai].pool.len) continue;
            const pool = self.buildAntialias(ai, &self.asset_keymap[ai]) orelse continue;
            if (!self.reserveAssetRetirement()) {
                self.alloc.free(pool);
                continue;
            }
            self.asset_retired.append(self.asset_generation + 1, .{ .aa = self.aa_pool[ai] });
            self.aa_pool[ai] = pool;
            self.publishAssets(false);
        }
    }

    // Prepare an asset on UI, publish its bindings and retain old storage
    // until audio acknowledges adoption. UI-only peaks update immediately.
    // Failed preparation or retirement backpressure keeps the old version.
    pub fn loadAssetRuntime(self: *FyRawMachine, ai: usize, path: []const u8) bool {
        if (ai >= self.desc.asset_count) return false;
        if (self.desc.assets[ai].keymap) return self.loadKeymapRuntime(ai, path);
        // `path` may be a reference (a project's, a preset's); the
        // machine keeps the real file, written back as one on save.
        var rb: [storage.MAX_PATH]u8 = undefined;
        const src = storage.resolve(&rb, path);
        var loaded = wav.load(self.alloc, src) catch return false;
        var new_wt: wavetable.Table = .{};
        if (self.desc.assets[ai].wavetable) {
            new_wt = wt_cache.acquire(self.alloc, loaded.data, loaded.frame_size, !loaded.levels_kept) catch {
                loaded.deinit(self.alloc);
                return false;
            };
        }
        var new_cache = waveform.PeakCache{};
        new_cache.build(self.alloc, loaded.data) catch {
            loaded.deinit(self.alloc);
            wt_cache.release(self.alloc, &new_wt);
            return false;
        };
        // A new IR swaps in whole; there is no crossfade yet, so a swap
        // while the tail rings cuts it.
        var new_conv: ?*convolver.Convolver = null;
        if (self.desc.assets[ai].convolver) {
            new_conv = buildConvolver(self.alloc, src) orelse {
                loaded.deinit(self.alloc);
                new_cache.deinit(self.alloc);
                return false;
            };
        }

        if (!self.reserveAssetRetirement()) {
            loaded.deinit(self.alloc);
            wt_cache.release(self.alloc, &new_wt);
            new_cache.deinit(self.alloc);
            if (new_conv) |cv| cv.deinit(self.alloc);
            return false;
        }
        self.asset_retired.append(self.asset_generation + 1, .{ .sample = self.asset_mem[ai], .table = self.asset_wt[ai], .conv = if (new_conv != null) self.conv else null });
        if (new_conv != null) self.conv = new_conv;
        self.asset_mem[ai] = loaded;
        self.asset_wt[ai] = new_wt;
        self.publishAssets(true);
        self.asset_cache[ai].deinit(self.alloc);
        self.asset_cache[ai] = new_cache;
        self.setAssetSource(ai, src);
        self.asset_loaded[ai] = true;
        self.dropTableDoc(ai);
        return true;
    }

    /// The keymap flavour of loadAssetRuntime: load and map off the audio
    /// thread, publish coherent pool/zone/edit bindings, retire after ack.
    fn loadKeymapRuntime(self: *FyRawMachine, ai: usize, path: []const u8) bool {
        var rb: [storage.MAX_PATH]u8 = undefined;
        const src = storage.resolve(&rb, path);
        const window = self.desc.assets[ai].window;
        const raw = keymap.loadWindow(self.alloc, src, window) catch return false;
        const derived = keymap.derive(self.alloc, raw, &self.zone_derive) catch return false;
        var loaded = if (window > 0) derived else keymap.withMips(self.alloc, derived);
        // Edits follow zones by name: a reloaded or swapped kit keeps the
        // clap you turned down.
        const edits = remapEdits(&self.zone_edits, &self.asset_keymap[ai], &loaded);
        const aa: []f64 = self.buildAntialias(ai, &loaded) orelse &.{};

        if (!self.reserveAssetRetirement()) {
            loaded.deinit(self.alloc);
            if (aa.len > 0) self.alloc.free(aa);
            return false;
        }
        self.asset_retired.append(self.asset_generation + 1, .{ .map = self.asset_keymap[ai], .aa = self.aa_pool[ai] });
        self.map_edits = if (std.mem.eql(u8, src, self.assetPath(ai))) mapping.remap(&self.map_edits, &self.asset_keymap[ai], &loaded) else mapping.empty;
        self.asset_keymap[ai] = loaded;
        self.aa_pool[ai] = aa;
        self.zone_edits = edits;
        self.publishAssets(true);
        self.setAssetSource(ai, src);
        self.asset_loaded[ai] = true;
        self.keymapChanged(ai);
        return true;
    }

    /// Inside the fence, after a sample swap: sounding voices hold read
    /// positions into the old pool, which may be shorter than theirs, so
    /// they stop here; the next note-on sets a voice up from scratch.
    /// Reload the keymap with `zone_derive` as it is now, keeping the
    /// selected sound selected when it still exists.
    fn rederive(self: *FyRawMachine, ai: usize) void {
        var pbuf: [1024]u8 = undefined;
        const cur = self.assetPath(ai);
        if (cur.len == 0 or cur.len > pbuf.len) return;
        @memcpy(pbuf[0..cur.len], cur);
        const km = &self.asset_keymap[ai];
        var sel_name = keymap.Name{};
        if (self.zone_sel < km.count) sel_name = km.names[self.zone_sel];
        if (!self.loadKeymapRuntime(ai, pbuf[0..cur.len])) return;
        self.selectZoneNamed(ai, sel_name.slice());
    }

    fn selectZoneNamed(self: *FyRawMachine, ai: usize, name: []const u8) void {
        const km = &self.asset_keymap[ai];
        for (km.names, 0..) |nm, i| if (std.mem.eql(u8, nm.slice(), name)) {
            self.zone_sel = i;
            self.zone_follow_moved = true; // scroll it into view
            return;
        };
    }

    fn silenceVoices(self: *FyRawMachine) void {
        @memset(self.voice_idle[0..], true);
        @memset(self.voice_gate[0..], false);
        self.mono_held_n = 0;
    }

    fn publishZoneEdits(self: *FyRawMachine) void {
        const a = &self.zone_edits;
        const b = &self.published_zone_edits;
        if (std.mem.eql(f64, &a.level, &b.level) and std.mem.eql(f64, &a.tune, &b.tune) and
            std.mem.eql(f64, &a.decay, &b.decay) and std.mem.eql(f64, &a.tone, &b.tone) and
            std.mem.eql(f64, &a.cut, &b.cut)) return;
        self.publishAssets(false);
    }

    fn adoptZoneEdits(self: *FyRawMachine) void {
        if (self.keymapAsset() == null) return;
        const e = &self.asset_versions.current().edits;
        self.audio_zone_edits.level = e.level;
        self.audio_zone_edits.tune = e.tune;
        self.audio_zone_edits.decay = e.decay;
        self.audio_zone_edits.tone = e.tone;
        self.audio_zone_edits.cut = e.cut;
    }

    fn publishZoneMeters(self: *FyRawMachine) void {
        if (self.keymapAsset() == null) return;
        for (&self.zone_hits, self.audio_zone_edits.hit) |*h, v| h.store(@bitCast(v), .monotonic);
        self.zone_last.store(@bitCast(self.audio_zone_edits.last), .release);
    }

    fn readZoneMeters(self: *FyRawMachine) void {
        for (&self.zone_edits.hit, &self.zone_hits) |*h, *v| h.* = @bitCast(v.load(.monotonic));
        self.zone_edits.last = @bitCast(self.zone_last.load(.acquire));
    }

    /// After a keymap load: select the first zone, drop the waveform cache,
    /// relabel the piano roll, reset the hit lights.
    fn keymapChanged(self: *FyRawMachine, ai: usize) void {
        self.zone_sel = 0;
        self.map_editor = .{};
        self.zone_scroll = 0;
        self.wave_zone = std.math.maxInt(usize);
        self.wave_view = .{};
        self.zone_last_seen = self.zone_edits.last;
        self.zone_hit_seen = self.zone_edits.hit;
        @memset(&self.zone_flash, 0);
        self.rebuildLabels(ai);
        self.rebuildRows(ai);
    }

    fn rebuildRows(self: *FyRawMachine, ai: usize) void {
        const km = &self.asset_keymap[ai];
        self.zone_row_count = 0;
        for (0..km.count) |z| {
            const row = for (self.zone_row_first[0..self.zone_row_count], 0..) |f, r| {
                if (std.mem.eql(u8, km.names[f].slice(), km.names[z].slice())) break r;
            } else blk: {
                self.zone_row_first[self.zone_row_count] = @intCast(z);
                self.zone_row_count += 1;
                break :blk self.zone_row_count - 1;
            };
            self.zone_row_of[z] = @intCast(row);
        }
    }

    fn mapped(self: *const FyRawMachine, km: *const keymap.Keymap, i: usize) keymap.Zone {
        var z = km.zones[i];
        if (self.map_edits[i]) |r| r.apply(&z);
        return z;
    }
    fn publishMap(self: *FyRawMachine, ai: usize) void {
        if (self.map_tables == null) {
            self.map_tables = self.alloc.create(mapping.Tables) catch {
                self.map_edits = mapping.empty;
                return;
            };
        }
        self.rebuildLabels(ai);
        self.publishAssets(false);
    }

    /// A kit's keys get their zones' names in the piano roll (KICK, SNARE);
    /// a melodic keymap keeps the plain chromatic roll.
    fn rebuildLabels(self: *FyRawMachine, ai: usize) void {
        self.km_label_count = 0;
        const km = &self.asset_keymap[ai];
        if (self.gutter == .piano) return;
        if (self.gutter == .auto) {
            for (0..km.count) |i| {
                const z = self.mapped(km, i);
                if (z.lo_key != z.hi_key) return;
            }
            if (km.pitchedNames()) return;
        }
        var seen: [128]bool = @splat(false);
        for (km.names, 0..) |nm, i| {
            const z = self.mapped(km, i);
            const low: usize = @intFromFloat(std.math.clamp(z.lo_key, 0, 127));
            const high: usize = @intFromFloat(std.math.clamp(z.hi_key, 0, 127));
            if (high < low) continue;
            for (low..high + 1) |key| {
                if (seen[key]) continue;
                seen[key] = true;
                var nl = machine.NoteLabel{ .pitch = @intCast(key) };
                const text = nm.slice();
                const n = @min(text.len, machine.NOTE_LABEL_TEXT);
                for (text[0..n], 0..) |ch, j| nl.label[j] = if (ch == '_') ' ' else std.ascii.toUpper(ch);
                nl.label_len = @intCast(n);
                self.km_labels[self.km_label_count] = nl;
                self.km_label_count += 1;
            }
        }
        std.mem.sort(machine.NoteLabel, self.km_labels[0..self.km_label_count], {}, struct {
            fn lt(_: void, a: machine.NoteLabel, b: machine.NoteLabel) bool {
                return a.pitch < b.pitch;
            }
        }.lt);
    }

    /// The first keymap asset: the one the zone list edits.
    fn keymapAsset(self: *const FyRawMachine) ?usize {
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*a, i| if (a.keymap) return i;
        return null;
    }

    fn assetIndexByName(self: *const FyRawMachine, name: []const u8) ?usize {
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*a, i| {
            if (std.mem.eql(u8, a.nameSlice(), name)) return i;
        }
        return null;
    }

    // Adopted asset pointers/length/native-SR live in audio-owned params;
    // the resources they reference are immutable until audio releases them.
    // syncRawParams never touches these offsets, so they persist across
    // blocks; only reset (which memsets params) needs a re-inject.
    fn disposeAsset(self: *FyRawMachine, value: RetiredAsset) void {
        var old = value;
        old.sample.deinit(self.alloc);
        wt_cache.release(self.alloc, &old.table);
        old.map.deinit(self.alloc);
        if (old.aa.len > 0) self.alloc.free(old.aa);
        if (old.conv) |cv| cv.deinit(self.alloc);
    }

    fn reserveAssetRetirement(self: *FyRawMachine) bool {
        self.asset_retired.collect(self, disposeAsset);
        return self.asset_retired.available();
    }

    /// UI only. Whole binding set is coherent, including related zone pointers.
    fn publishAssets(self: *FyRawMachine, reset_voices: bool) void {
        self.asset_generation += 1;
        if (reset_voices) self.asset_reset_generation = self.asset_generation;
        const v = self.asset_versions.write();
        v.* = .{ .generation = self.asset_generation, .reset_generation = self.asset_reset_generation, .edits = self.zone_edits };
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
            if (req.keymap) {
                const km = &self.asset_keymap[ai];
                const pool = if (self.aa_pool[ai].len == km.pool.len and km.pool.len > 0) self.aa_pool[ai] else km.pool;
                v.bindings[ai] = .{
                    .ptr = if (km.count > 0) @intFromPtr(pool.ptr) else @intFromPtr(&self.asset_silence),
                    .len = if (km.count == 0) @intFromPtr(&self.empty_zones) else if (self.map_tables) |tables| tables.prepare(self.asset_versions.ownership.writer, km, &self.map_edits) else @intFromPtr(km.zones.ptr),
                    .sr = @floatFromInt(km.count),
                };
            } else if (req.wavetable) {
                const t = self.asset_wt[ai];
                v.bindings[ai] = .{ .ptr = if (t.frames > 0) @intFromPtr(t.data.ptr) else @intFromPtr(&wavetable.silent_frame), .len = t.frames };
            } else {
                const sample = self.asset_mem[ai];
                v.bindings[ai] = .{ .ptr = if (sample.data.len > 0) @intFromPtr(sample.data.ptr) else @intFromPtr(&self.asset_silence), .len = sample.data.len, .sr = if (sample.sample_rate > 0) sample.sample_rate else 48_000 };
            }
        }
        v.conv = self.conv;
        self.published_zone_edits = self.zone_edits;
        self.asset_versions.publish();
        self.wake_req.store(true, .release);
    }

    /// Audio only, before any voice runs. Replacements preserve the existing
    /// sample-load policy: old sounding voices stop before their pool retires.
    fn adoptAssets(self: *FyRawMachine) void {
        if (!self.asset_versions.adopt()) return;
        const v = self.asset_versions.current();
        if (v.reset_generation != self.audio_reset_generation) {
            self.silenceVoices();
            self.audio_reset_generation = v.reset_generation;
        }
        self.injectAssets();
        self.adoptZoneEdits();
        self.conv_audio = v.conv;
        self.asset_retired.acknowledge(v.generation);
    }

    fn injectAssets(self: *FyRawMachine) void {
        const v = self.asset_versions.current();
        for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
            const binding = v.bindings[ai];
            self.writeParamUsize(req.ptr_offset, binding.ptr);
            if (req.keymap) {
                self.writeParamUsize(req.len_offset, binding.len);
                self.writeParamF64(req.sr_offset, binding.sr);
                self.writeParamUsize(req.edits_offset, @intFromPtr(&self.audio_zone_edits));
            } else if (req.wavetable) {
                self.writeParamF64(req.len_offset, @floatFromInt(binding.len));
            } else {
                self.writeParamF64(req.len_offset, @floatFromInt(binding.len));
                self.writeParamF64(req.sr_offset, binding.sr);
            }
        }
    }

    fn writeParamUsize(self: *FyRawMachine, offset: usize, value: usize) void {
        if (offset + @sizeOf(usize) > self.desc.params_size) return;
        const ptr: *align(8) usize = @ptrCast(@alignCast(&self.params_buf[offset]));
        ptr.* = value;
    }

    fn allocBuffers(self: *FyRawMachine, alloc: std.mem.Allocator) !void {
        var done: usize = 0;
        errdefer self.freeBuffersUpTo(alloc, done);
        for (self.desc.buffers[0..self.desc.buffer_count], 0..) |*req, bi| {
            const n: usize = @max(1, @as(usize, @intFromFloat(@ceil(req.seconds * BUFFER_SR))));
            // One contiguous block sliced per region, so a failure frees
            // everything this request took.
            const regions = self.bufferRegions();
            const mem = try alloc.alloc(f64, n * regions);
            @memset(mem, 0);
            for (0..regions) |r| self.buffer_mem[bi][r] = mem[r * n ..][0..n];
            done = bi + 1;
        }
        self.injectBuffers();
    }

    fn freeBuffersUpTo(self: *FyRawMachine, alloc: std.mem.Allocator, count: usize) void {
        for (self.buffer_mem[0..count]) |rings| {
            const regions = self.bufferRegions();
            alloc.free(rings[0].ptr[0 .. rings[0].len * regions]);
        }
    }

    // Regions that own a copy of each buffer: every voice of a voice
    // machine, both channels of a dual-mono effect, and the one pass of a
    // true-stereo effect (a stereo kernel wanting two rings declares two).
    // Buffered voice machines don't unison, so the pool never grows.
    fn bufferRegions(self: *const FyRawMachine) usize {
        if (self.desc.mode == .voice_sample) return @max(self.desc.voices, 1);
        return if (self.desc.stereo) 1 else 2;
    }

    // Write each buffer's base pointer + element count into every region's
    // state. Must rerun after any state memset (reset).
    fn injectBuffers(self: *FyRawMachine) void {
        for (self.desc.buffers[0..self.desc.buffer_count], 0..) |*req, bi| {
            for (0..self.bufferRegions()) |ch| {
                const mem = self.buffer_mem[bi][ch];
                self.writeStateUsize(ch, req.ptr_offset, @intFromPtr(mem.ptr));
                self.writeStateF64(ch, req.len_offset, @floatFromInt(mem.len));
            }
        }
    }

    /// Region `ch`'s state bytes, desc.state_size long.
    fn stateRegion(self: anytype, ch: usize) []align(8) u8 {
        const bytes: []align(8) u8 = if (self.big_state.len > 0) self.big_state else @constCast(&self.state_buf);
        return @alignCast(bytes[ch * self.state_stride ..][0..self.desc.state_size]);
    }

    fn writeStateUsize(self: *FyRawMachine, ch: usize, offset: usize, value: usize) void {
        if (offset + @sizeOf(usize) > self.desc.state_size) return;
        const ptr: *align(8) usize = @ptrCast(@alignCast(&self.stateRegion(ch)[offset]));
        ptr.* = value;
    }

    fn writeStateF64(self: *FyRawMachine, ch: usize, offset: usize, value: f64) void {
        if (offset + @sizeOf(f64) > self.desc.state_size) return;
        const ptr: *align(8) f64 = @ptrCast(@alignCast(&self.stateRegion(ch)[offset]));
        ptr.* = value;
    }

    fn readStateF64(self: *const FyRawMachine, ch: usize, offset: usize) f64 {
        if (offset + @sizeOf(f64) > self.desc.state_size) return 0;
        const ptr: *align(8) const f64 = @ptrCast(@alignCast(&self.stateRegion(ch)[offset]));
        return ptr.*;
    }

    pub fn machineInterface(self: *FyRawMachine) machine.Machine {
        return .{
            .name = self.desc.nameSlice(),
            .state = self,
            .render = renderImpl,
            .draw_panel = drawPanelImpl,
            .reset = resetImpl,
            .adopt_updates = adoptImpl,
            .deinit = deinitImpl,
            .code_hash = codeHashImpl,
            .panel_w = self.panel_w,
            .host_titlebar = true,
            .note_labels = self.desc.noteLabels(),
            .preset_count = presetCountImpl,
            .preset_name = presetNameImpl,
            .apply_preset = applyPresetImpl,
            .save_preset = savePresetImpl,
            .save_preset_named = savePresetNamedImpl,
            .save_preset_library = savePresetLibraryImpl,
            .rename_preset = renamePresetImpl,
            .current_preset = currentPresetImpl,
            .mark_preset = markPresetImpl,
            .preset_modified = presetModifiedImpl,
            .write_params_json = writeParamsJsonImpl,
            .set_param = setParamImpl,
            .write_assets_json = writeAssetsJsonImpl,
            .load_asset = loadAssetImpl,
            .load_table = loadTableImpl,
            .save_files = saveFilesImpl,
            .take_edited = takeEditedImpl,
            .write_zones_json = writeZonesJsonImpl,
            .apply_zones_json = applyZonesJsonImpl,
            .note_labels_fn = noteLabelsImpl,
            .takes_expression = self.note_expr_caller != null,
            .takes_key = self.desc.sidechain,
            .unison = if (self.canUnison()) &self.unison else null,
            .latency = if (self.desc.latency_sel > 0) latencyImpl else null,
            .tail = tailImpl,
            .take_wake = takeWakeImpl,
            .control_count = controlCountImpl,
            .control_info = controlInfoImpl,
            .control_value = controlValueImpl,
            .control_knob = controlKnobImpl,
            .control_base = controlBaseImpl,
            .format_control = formatControlImpl,
            .set_knob = setKnobImpl,
            .set_auto_ui = setAutoUiImpl,
            .clear_overrides = clearOverridesImpl,
            .take_auto_request = takeAutoRequestImpl,
            .take_touch = takeTouchImpl,
            .set_mod = setModImpl,
        };
    }

    fn presetDir(self: *const FyRawMachine) []const u8 {
        return self.preset_dir[0..self.preset_dir_len];
    }

    /// Stable machine id = the machine's directory name, derived from the
    /// preset dir (`machines/ms20/presets` → `ms20`). Embedded in preset
    /// JSON for hub forward-compat; the loader ignores it.
    fn machineId(self: *const FyRawMachine) []const u8 {
        const dir = std.fs.path.dirname(self.presetDir()) orelse return "";
        return std.fs.path.basename(dir);
    }

    fn statePtr(self: *FyRawMachine) usize {
        return @intFromPtr(self.stateRegion(0).ptr);
    }

    fn statePtrCh(self: *FyRawMachine, ch: usize) usize {
        return @intFromPtr(self.stateRegion(ch).ptr);
    }

    fn regionCount(self: *const FyRawMachine) usize {
        return if (self.desc.mode == .voice_sample) self.pool else 2;
    }

    /// Stereo stacks use independent single-voice instances only (docs/08 §Unison).
    fn canUnison(self: *const FyRawMachine) bool {
        return self.desc.mode == .voice_sample and !self.desc.note_pitch and
            self.desc.buffer_count == 0 and
            (!self.desc.stereo or (self.desc.voices == 1 and self.desc.shared_size == 0));
    }

    fn paramsPtr(self: *FyRawMachine) usize {
        return @intFromPtr(&self.params_buf[0]);
    }

    // Every entry word is ( ctx state params -- ); render words take a
    // leading io pointer ( io ctx state params -- ) advanced per sample.
    // `call:` compositions go through the composition caller.
    fn compileEntry(self: *FyRawMachine, word: []const u8, slots: *RawSlots, is_render: bool) !RawCaller {
        const fy = &self.host.fy;
        const stride: u12 = if (is_render) IO_STRIDE else 0;
        if (fy.isCompositionWord(word)) return fy.compileDsp2CompositionCaller(word, slots, stride, false);
        const kinds: []const Fy.Dsp2RawArgKind = if (is_render) &.{ .ptr, .ptr, .ptr, .ptr } else &.{ .ptr, .ptr, .ptr };
        return fy.compileDsp2RawRepeatedCaller(word, slots, kinds, stride, false);
    }

    fn compileCallers(self: *FyRawMachine) !void {
        if (self.desc.prepareWord()) |w| self.prepare_caller = try self.compileEntry(w, &self.prepare_slots, false);
        if (self.desc.noteOnWord()) |w| self.note_on_caller = try self.compileEntry(w, &self.note_on_slots, false);
        if (self.desc.noteOffWord()) |w| self.note_off_caller = try self.compileEntry(w, &self.note_off_slots, false);
        if (self.desc.noteExprWord()) |w| self.note_expr_caller = try self.compileEntry(w, &self.note_expr_slots, false);
        if (self.desc.blockPrepareWord()) |w| self.block_prepare_caller = try self.compileEntry(w, &self.block_prepare_slots, false);
        if (self.desc.deriveWord()) |w| self.derive_caller = try self.compileEntry(w, &self.derive_slots, false);
        self.render_caller = try self.compileEntry(self.desc.renderWord(), &self.render_slots, true);
        if (self.desc.renderLiteWord()) |w| self.render_lite_caller = try self.compileEntry(w, &self.render_lite_slots, true);
        if (self.desc.sharedWord()) |w| self.shared_caller = try self.compileEntry(w, &self.shared_slots, true);
        for (0..self.desc.gated_count) |k| {
            const w = self.desc.gated_word[k][0..self.desc.gated_word_len[k]];
            self.gated_caller[k] = try self.compileEntry(w, &self.gated_slots[k], true);
        }
        // Poly voices pair up whatever their output; effects need one pass
        // per channel to pair (a stereo effect already runs once). Voices
        // that act on a shared region render one at a time, in voice order.
        if (if (self.desc.mode == .voice_sample) self.desc.voices > 1 and self.desc.shared_size == 0 else !self.desc.stereo) {
            self.render_lanes_caller = self.compileLanes(self.desc.renderWord(), &self.render_lanes_slots);
            if (self.desc.renderLiteWord()) |w| self.render_lite_lanes_caller = self.compileLanes(w, &self.render_lite_lanes_slots);
        }
        if (self.desc.controlWord()) |w| self.control_caller = try self.compileEntry(w, &self.control_slots, false);
    }

    /// A dual-mono render word in lane mode ( io ctx state params -- ): io,
    /// ctx and state one per channel in x0/x1, x2/x3, x4/x5, params shared
    /// in x6. Null when lane mode can't take the word; the scalar passes
    /// render it then.
    fn compileLanes(self: *FyRawMachine, word: []const u8, slots: *RawSlots) ?RawCaller {
        const fy = &self.host.fy;
        if (fy.isCompositionWord(word)) return null;
        return fy.compileDsp2RawLanesCaller(word, slots, &.{
            .{ .pair = .{ 0, 1 } }, .{ .pair = .{ 2, 3 } }, .{ .pair = .{ 4, 5 } }, .{ .uniform = 6 },
        }, IO_STRIDE) catch |err| {
            std.log.info("{s}: {s} renders without NEON lanes ({s})", .{ self.desc.nameSlice(), word, @errorName(err) });
            return null;
        };
    }

    fn initRawControls(self: *FyRawMachine) void {
        var i: usize = 0;
        while (i < MAX_CONTROLS) : (i += 1) {
            const value: f32 = if (i < self.desc.control_count) blk: {
                const ctl = self.desc.controls[i];
                // switches store the selected index and int-steps the raw
                // integer directly (not a 0..1 norm).
                break :blk switch (ctl.kind) {
                    .switch_sel, .int_range => @floatCast(ctl.default),
                    .direct_f64 => valueToNorm(ctl, ctl.default),
                };
            } else 0;
            self.raw_control_bits[i] = std.atomic.Value(u32).init(@bitCast(value));
            self.smooth_norm[i] = value;
        }
        self.publishControls();
        self.adoptControls();
        self.syncRawParams(48_000.0, 120.0); // no transport yet at init; sane default
    }

    fn requestDisplay(self: *FyRawMachine) void {
        const t = self.display_telemetry.load(.acquire) orelse blk: {
            const fresh = self.alloc.create(DisplayTelemetry) catch return;
            fresh.* = .{};
            for (self.desc.displays[0..self.desc.display_count], 0..) |*disp, di| {
                if (disp.kind != .graphic) continue;
                var parts = std.mem.splitScalar(u8, disp.sourceSlice(), ',');
                _ = parts.next();
                const name = std.mem.trim(u8, parts.next() orelse "", " ");
                for (self.desc.buffers[0..self.desc.buffer_count], 0..) |*b, bi| {
                    if (!std.mem.eql(u8, b.nameSlice(), name)) continue;
                    fresh.probes[fresh.count] = .{ .display = di, .buffer = bi, .wpos = disp.offsets[0] };
                    fresh.count += 1;
                    break;
                }
            }
            fresh.graphic_storage = self.alloc.alloc(GraphicSamples, fresh.count * 3) catch {
                self.alloc.destroy(fresh);
                return;
            };
            @memset(std.mem.sliceAsBytes(fresh.graphic_storage), 0);
            self.display_telemetry.store(fresh, .release);
            break :blk fresh;
        };
        _ = t.versions.adopt();
        t.requested.store(true, .release);
    }

    fn display(self: *const FyRawMachine) *const DisplaySnapshot {
        const t = self.display_telemetry.load(.acquire) orelse return &empty_display;
        return t.versions.current(); // UI only; audio never reads its slot
    }

    fn uiStateF64(self: *const FyRawMachine, region: usize, off: usize) f64 {
        if (region >= 2 or off + @sizeOf(f64) > self.desc.state_size) return 0;
        const p: *align(1) const f64 = @ptrCast(&self.display().state[region][off]);
        return p.*;
    }

    fn publishDisplay(self: *FyRawMachine) void {
        const t = self.display_telemetry.load(.acquire) orelse return;
        if (!t.requested.swap(false, .acq_rel)) return;
        const v = t.versions.write();
        v.regions = @min(2, self.regionCount());
        v.sr = self.synced_sr;
        v.tempo = self.synced_tempo;
        v.failed = self.failed;
        if (self.amp_offsets) |offsets| {
            for (&v.amp.stack, 0..) |*x, i| x.* = self.readParamF64(offsets[0] + 8 * i);
            for (&v.amp.filters, 0..) |*x, i| x.* = self.readParamF64(offsets[1] + 8 * i);
        }
        v.voice = newestAudioVoice(self);
        if (self.kit_piece) |off| {
            // Read the kernel's resolved piece, including alternate and folded
            // notes. The voice clock keeps coincident strikes independent.
            v.kit_hits = 0;
            const duration: u64 = @intFromFloat(v.sr * 0.12);
            for (0..self.regionCount()) |i| {
                if (self.voice_pitch[i] < 0 or self.clock -| self.voice_on_clock[i] >= duration) continue;
                const piece = self.readStateF64(i, off);
                if (piece >= 0 and piece < 16) v.kit_hits |= @as(u16, 1) << @as(u4, @intFromFloat(piece));
            }
        }
        if (self.head_offsets) |off| {
            @memset(&v.heads, -1);
            for (0..self.regionCount()) |i| {
                if (self.voice_idle[i]) continue;
                const ph = self.readStateF64(i, off[0]);
                if (ph < self.readStateF64(i, off[1])) v.heads[i] = ph;
            }
        }
        v.pitch = if (v.voice) |vi| self.voice_pitch[vi] else 48;
        for (&v.state) |*state| @memset(state, 0);
        const shown = @min(self.desc.state_size, MAX_STATE);
        for (0..v.regions) |reg| @memcpy(v.state[reg][0..shown], self.stateRegion(reg)[0..shown]);
        @memset(&v.selected_state, 0);
        if (v.voice) |vi| @memcpy(v.selected_state[0..shown], self.stateRegion(vi)[0..shown]);
        v.scope_head = self.scope_head.load(.monotonic);
        if (self.has_scope) @memcpy(&v.scope, &self.scope_buf);
        if (self.tail_trace) |*trace| {
            v.scope_head = trace.head;
            @memcpy(v.scope[0..TailTrace.size], self.scope_buf[0..TailTrace.size]);
            // Cover the time between display requests, then sleep off screen.
            trace.remaining = @intFromFloat(self.synced_sr * 0.1);
        }
        v.graphics = @splat(null);
        for (t.probes[0..t.count], 0..) |probe, pi| {
            const samples = &t.graphic_storage[t.versions.ownership.writer * t.count + pi];
            var channels: [2][]const f64 = .{ &.{}, &.{} };
            for (0..v.regions) |ch| {
                const ring = self.buffer_mem[probe.buffer][ch];
                if (ring.len < GRAPHIC_FFT) continue;
                const pos = self.readStateF64(ch, probe.wpos);
                const w: usize = if (std.math.isFinite(pos)) @intFromFloat(std.math.clamp(pos, 0, @as(f64, @floatFromInt(ring.len - 1)))) else 0;
                const start = (w + ring.len - GRAPHIC_FFT) % ring.len;
                for (0..GRAPHIC_FFT) |i| samples[ch][i] = ring[(start + i) % ring.len];
                channels[ch] = &samples[ch];
            }
            v.graphics[probe.display] = channels;
        }
        t.versions.publish();
    }

    fn controlNorm(self: *const FyRawMachine, idx: usize) f32 {
        return @bitCast(self.raw_control_bits[idx].load(.monotonic));
    }

    fn publishControls(self: *FyRawMachine) void {
        if (self.control_edit_depth != 0) return;
        const v = self.control_versions.write();
        for (0..self.desc.control_count) |i| {
            v.targets[i] = self.raw_control_bits[i].load(.monotonic);
            v.snaps[i] = self.control_snaps[i];
        }
        self.control_versions.publish();
    }

    fn adoptControls(self: *FyRawMachine) void {
        if (!self.control_versions.adopt()) return;
        const v = self.control_versions.current();
        self.audio_control_bits = v.targets;
        self.controls_dirty = true;
        for (0..self.desc.control_count) |i| if (self.audio_snaps[i] != v.snaps[i]) {
            self.snap_req[i] = true;
            self.audio_snaps[i] = v.snaps[i];
        };
    }

    fn audioNorm(self: *const FyRawMachine, idx: usize) f32 {
        return @bitCast(self.audio_control_bits[idx]);
    }

    fn beginControlEdit(self: *FyRawMachine) void {
        self.control_edit_depth += 1;
    }
    fn endControlEdit(self: *FyRawMachine) void {
        self.control_edit_depth -= 1;
        self.publishControls();
    }

    /// Set a knob and jump straight there (no glide): presets, project load,
    /// host param sets.
    pub fn setControlNormSnap(self: *FyRawMachine, idx: usize, value: f32) void {
        self.beginControlEdit();
        self.setControlNorm(idx, value);
        self.control_snaps[idx] += 1;
        self.endControlEdit();
    }

    /// Advance smoothed knobs by `n` samples (audio thread). Returns true
    /// while any knob is still gliding.
    fn advanceSmoothing(self: *FyRawMachine, n: usize) bool {
        const a: f32 = @floatCast(1.0 - @exp(-@as(f64, @floatFromInt(n)) / (SMOOTH_TAU_S * self.kctx.sr)));
        var moving = false;
        for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
            if (ctl.kind != .direct_f64) continue;
            const auto = self.driven(i);
            const target = if (self.mod_on[i]) self.mod_val[i] else if (auto) self.auto_val[i] else self.audioNorm(i);
            if (self.snap_req[i]) {
                self.smooth_norm[i] = target;
                self.snap_req[i] = false;
            }
            var cur = self.smooth_norm[i];
            if (!auto) {
                self.auto_locked[i] = false;
            } else if (self.auto_locked[i]) {
                // A curve is already continuous: follow it exactly. A big
                // jump (a seek, a loop wrap, a step in the lane) glides.
                if (@abs(target - cur) <= AUTO_JUMP) {
                    self.smooth_norm[i] = target;
                    continue;
                }
                self.auto_locked[i] = false;
            }
            if (cur == target) {
                if (auto) self.auto_locked[i] = true;
                continue;
            }
            cur += (target - cur) * a;
            if (@abs(target - cur) < SMOOTH_EPS or (auto and @abs(target - cur) < AUTO_CATCH)) {
                cur = target;
                if (auto) self.auto_locked[i] = true;
            }
            self.smooth_norm[i] = cur;
            if (cur != target) moving = true;
        }
        return moving;
    }

    /// Block end: released voices that stayed under the floor all block go
    /// idle.
    fn updateIdle(self: *FyRawMachine) void {
        var any = false;
        for (0..self.regionCount()) |v| {
            if (!self.voice_idle[v] and !self.voice_gate[v] and self.voice_peak[v] < IDLE_FLOOR) self.voice_idle[v] = true;
            self.voice_peak[v] = 0;
            if (!self.voice_idle[v]) any = true;
        }
        // The shared word sleeps once no voice sounds and its own output
        // stayed under the floor all block.
        if (!any and self.shared_peak < IDLE_FLOOR) self.shared_awake = false;
        self.shared_peak = 0;
        // A gated word sleeps after a block under the floor, whatever the
        // voices are doing: its gate wakes it.
        for (0..self.desc.gated_count) |k| {
            if (self.gated_peak[k] < IDLE_FLOOR) self.gated_awake[k] = false;
            self.gated_peak[k] = 0;
        }
    }

    /// True if any knob's smoothed position differs from its target.
    fn anyGliding(self: *FyRawMachine) bool {
        for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
            if (ctl.kind != .direct_f64) continue;
            if (self.snap_req[i]) continue;
            if (self.auto_on[i] and !self.mod_on[i]) continue; // chunked anyway while automated
            if (self.smooth_norm[i] != (if (self.mod_on[i]) self.mod_val[i] else self.audioNorm(i))) return true;
        }
        return false;
    }

    /// Audio thread: a lane drives control `i` this chunk and no hand
    /// override holds it.
    fn automated(self: *const FyRawMachine, i: usize) bool {
        return self.auto_on[i] and self.auto_override[i].load(.monotonic) == 0;
    }

    /// Audio thread: a macro or a lane sets control `i` this chunk.
    fn driven(self: *const FyRawMachine, i: usize) bool {
        return self.mod_on[i] or self.automated(i);
    }

    /// Audio thread: the raw value a stepped control plays this chunk.
    fn effRaw(self: *const FyRawMachine, i: usize) f32 {
        if (self.mod_on[i]) return self.mod_val[i];
        return if (self.automated(i)) self.auto_val[i] else self.audioNorm(i);
    }

    /// Audio thread: evaluate every lane on this machine at `beat`.
    fn evalAutomation(self: *FyRawMachine, view: *const snapshot.AutoView, machine_beat: f64) void {
        const beat = view.hold_beat orelse machine_beat;
        @memset(self.auto_on[0..], false);
        const snap = view.snap;
        // Track lanes first, clip lanes by clip start: the last lane that
        // applies wins (docs/22 §Precedence).
        for (snap.lanes[0..snap.lane_count], 0..) |lane, li| {
            if (!view.matches(lane) or lane.control >= self.desc.control_count) continue;
            const lb = lane.localBeat(beat) orelse continue;
            self.auto_on[lane.control] = true;
            self.auto_val[lane.control] = automation.evalCursor(view.points(lane), lb, &view.cursors[li]);
        }
    }

    /// UI thread: the value a control shows — its automated value unless
    /// the hand overrides it.
    fn shownNorm(self: *const FyRawMachine, i: usize) f32 {
        if (self.modShown(i)) |v| return v;
        if (self.ui_auto[i]) |v| if (self.auto_override[i].load(.monotonic) == 0) return v;
        return self.controlNorm(i);
    }

    /// UI thread: the value a macro sets control `i` to, if one does.
    fn modShown(self: *const FyRawMachine, i: usize) ?f32 {
        const b = self.mod_shown[i].load(.monotonic);
        return if (b == MOD_NONE) null else @bitCast(b);
    }

    pub fn setControlNorm(self: *FyRawMachine, idx: usize, value: f32) void {
        self.raw_control_bits[idx].store(@bitCast(std.math.clamp(value, 0.0, 1.0)), .monotonic);
        self.publishControls();
        self.wake_req.store(true, .release);
    }

    // Unclamped store — switches keep the selected index here, not a 0..1 norm.
    fn setControlRaw(self: *FyRawMachine, idx: usize, value: f32) void {
        self.raw_control_bits[idx].store(@bitCast(value), .monotonic);
        self.publishControls();
        self.wake_req.store(true, .release);
    }

    fn syncRawParams(self: *FyRawMachine, sample_rate: f64, tempo_bpm: f64) void {
        self.synced_sr = sample_rate;
        self.synced_tempo = tempo_bpm;
        const controls = self.desc.controls[0..self.desc.control_count];
        // By pointer: a Control is ~1 KB, and a by-value capture copies it
        // per control per block.
        for (controls, 0..) |*control, i| {
            switch (control.kind) {
                .direct_f64 => self.writeParamF64(control.offset, normToValue(control.*, self.smooth_norm[i])),
                .switch_sel => self.writeParamF64(control.offset, control.option_values[switchIndex(control.*, self.effRaw(i))]),
                .int_range => self.writeParamF64(control.offset, intRangeValue(control.*, self.effRaw(i))),
            }
        }

        for (self.desc.consts[0..self.desc.const_count]) |cnst| {
            self.writeParamF64(cnst.offset, cnst.value);
        }
        if (self.desc.key_flag > 0) self.writeParamF64(self.desc.key_flag - 1, if (self.keyed) 1.0 else 0.0);

        // Machine-declared derive hook (params derive-data --): compute derived
        // params from the fresh control values, e.g. FM-86 expands ALGO into the
        // voice routing from its own fy table. Generic — the frame has no
        // machine-specific knowledge. Runs before block-prepare; both only touch
        // params, no ordering dependency.
        self.kctx.sr = sample_rate;
        self.kctx.inv_sr = 1.0 / sample_rate;
        self.kctx.tempo = tempo_bpm;
        self.kctx.clock = @floatFromInt(self.clock);
        self.kctx.chan = 0;
        self.kctx.data = self.desc.derive_data;
        if (self.derive_caller) |*dv| _ = dv.callRealtime(1, &self.entryArgs(0)) catch {};

        // Per-block coefficient fill in fy. Runs after controls/consts land
        // so the word reads fresh raw values.
        if (self.block_prepare_caller) |*bp| _ = bp.callRealtime(1, &self.entryArgs(0)) catch {};
        self.controls_dirty = false;
        if (self.desc.latency_sel > 0) {
            const value = self.readParamF64(self.desc.latency_sel - 1);
            const latency: u32 = if (value > 0) @intFromFloat(@min(@ceil(value), 1e6)) else 0;
            self.reported_latency.store(latency, .release);
        }
    }

    /// ( ctx state params ) for region `reg`, with ctx.chan = reg.
    fn entryArgs(self: *FyRawMachine, reg: usize) [3]Fy.Dsp2RawArg {
        self.kctx.chan = @floatFromInt(reg);
        return .{
            .{ .ptr = @intFromPtr(&self.kctx) },
            .{ .ptr = self.statePtrCh(reg) },
            .{ .ptr = self.paramsPtr() },
        };
    }

    fn writeParamF64(self: *FyRawMachine, offset: usize, value: f64) void {
        if (offset + @sizeOf(f64) > self.desc.params_size) return;
        const ptr: *align(8) f64 = @ptrCast(@alignCast(&self.params_buf[offset]));
        ptr.* = value;
    }

    fn readParamF64(self: *const FyRawMachine, offset: usize) f64 {
        if (offset + @sizeOf(f64) > self.desc.params_size) return 0;
        const ptr: *align(8) const f64 = @ptrCast(@alignCast(&self.params_buf[offset]));
        return ptr.*;
    }
};

fn presetCountImpl(state: *anyopaque) machine.PresetIndex {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return @intCast(self.presets.count);
}

fn presetNameImpl(state: *anyopaque, index: machine.PresetIndex) [*:0]const u8 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (index >= self.presets.count) return "";
    return self.presets.names[index].z();
}

fn currentPresetImpl(state: *anyopaque) i32 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.current_preset_idx;
}

fn markPresetImpl(state: *anyopaque, index: i32) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    self.current_preset_idx = if (index >= 0 and index < self.presets.count) index else -1;
    if (self.current_preset_idx >= 0) refFromFile(self, @intCast(self.current_preset_idx));
}

/// A switch moved on the panel: store the option, then whatever that
/// option `sets` (a MODEL switch moving the knobs it models).
fn pickOption(self: *FyRawMachine, gi: usize, idx: usize) void {
    self.beginControlEdit();
    defer self.endControlEdit();
    self.setControlRaw(gi, @floatFromInt(idx));
    for (self.desc.opt_sets[0..self.desc.opt_set_count]) |*os| {
        if (os.ctl == gi and os.opt == idx) applyControlValue(self, os.idSlice(), os.value);
    }
}

// The form a real value is stored in for this control: the option index
// for a switch, the stepped value for an int range, the 0..1 norm for a
// direct knob.
fn storedValue(ctl: Control, value: f64) f32 {
    return switch (ctl.kind) {
        .switch_sel => blk: {
            const hi: f64 = @floatFromInt(@max(ctl.option_count, 1) - 1);
            break :blk @floatCast(std.math.clamp(value, 0, hi));
        },
        .int_range => @floatCast(intRangeValue(ctl, @floatCast(value))),
        .direct_f64 => std.math.clamp(valueToNorm(ctl, value), 0.0, 1.0),
    };
}

// The current preset's reference is the knobs as they stand [after an
// apply or a save].
fn refFromControls(self: *FyRawMachine) void {
    for (0..self.desc.control_count) |i| {
        self.preset_ref[i] = self.controlNorm(i);
        self.preset_ref_on[i] = true;
    }
}

// ... or what preset `index`'s file sets [a project load marks the preset
// its settings came from, which may have been changed since].
fn refFromFile(self: *FyRawMachine, index: usize) void {
    @memset(self.preset_ref_on[0..], false);
    var fbuf: [presets_mod.MAX_FILE]u8 = undefined;
    const data = presets_mod.readPreset(&fbuf, self.presetDir(), self.machineId(), self.presets.names[index].slice()) orelse return;
    var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const params = parsed.value.object.get("params") orelse return;
    if (params != .object) return;
    // Unnamed controls are the patch's defaults (applyPresetImpl).
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        self.preset_ref[i] = storedValue(ctl.*, machine.Machine.savedDefault(ctl.idSlice(), ctl.default));
        self.preset_ref_on[i] = true;
    }
    var it = params.object.iterator();
    while (it.next()) |kv| {
        for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
            if (!std.mem.eql(u8, ctl.idSlice(), kv.key_ptr.*)) continue;
            self.preset_ref[i] = storedValue(ctl.*, jsonF64(kv.value_ptr.*));
            self.preset_ref_on[i] = true;
            break;
        }
    }
}

// True when a preset is current and some knob it sets has moved off it.
fn presetModifiedImpl(state: *anyopaque) bool {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.current_preset_idx < 0) return false;
    for (0..self.desc.control_count) |i| {
        if (!self.preset_ref_on[i]) continue;
        if (@abs(self.controlNorm(i) - self.preset_ref[i]) > 1e-5) return true;
    }
    return false;
}

// Store one real-valued control by its stable id. Shared by preset apply,
// the host param-set path (project load), and anything that restores a
// machine's settings from an id→value map. Switches clamp to the option
// index; direct controls go through valueToNorm.
fn applyControlValue(self: *FyRawMachine, id: []const u8, value: f64) void {
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (!std.mem.eql(u8, ctl.idSlice(), id)) continue;
        const v = storedValue(ctl.*, value);
        switch (ctl.kind) {
            .switch_sel, .int_range => self.setControlRaw(i, v),
            .direct_f64 => self.setControlNormSnap(i, v),
        }
        return;
    }
}

/// Edits for `new`, carried from `old` by zone name; unmatched zones start
/// flat. The hit lights restart.
fn remapEdits(edits: *const keymap.ZoneEdits, old: *const keymap.Keymap, new: *const keymap.Keymap) keymap.ZoneEdits {
    var out = keymap.ZoneEdits{};
    for (new.names, 0..) |nn, i| {
        for (old.names, 0..) |on, j| if (std.mem.eql(u8, nn.slice(), on.slice())) {
            out.level[i] = edits.level[j];
            out.tune[i] = edits.tune[j];
            out.decay[i] = edits.decay[j];
            out.tone[i] = edits.tone[j];
            out.cut[i] = edits.cut[j];
            break;
        };
    }
    return out;
}

// UI thread: parse/load a preset and publish grouped control targets with
// their snap generations when the edit ends. Asset bindings use their own
// owned handoff; audio never parses the preset or loads the referenced files.
fn applyPresetImpl(state: *anyopaque, index: machine.PresetIndex) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    self.beginControlEdit();
    defer self.endControlEdit();
    if (index >= self.presets.count) return;
    self.current_preset_idx = index;
    var fbuf: [presets_mod.MAX_FILE]u8 = undefined;
    const data = presets_mod.readPreset(&fbuf, self.presetDir(), self.machineId(), self.presets.names[index].slice()) orelse return;

    var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    // A preset may name files to load (a sampler's keymap: "assets":
    // {"smp": "path"}); without them the loaded files stay.
    if (parsed.value.object.get("assets")) |av| if (av == .object) {
        var ait = av.object.iterator();
        while (ait.next()) |kv| if (kv.value_ptr.* == .string) {
            _ = loadAssetImpl(self, kv.key_ptr.*, kv.value_ptr.string);
        };
        // A preset that brings its samples brings their balance too.
        if (parsed.value.object.get("zones")) |zv| applyZonesJsonImpl(self, zv) else resetZoneEdits(self);
    };
    if (parsed.value.object.get("assets") == null) if (parsed.value.object.get("zones")) |zv| applyZonesJsonImpl(self, zv);
    // A preset without a stack plays one voice a note.
    if (self.canUnison()) {
        if (parsed.value.object.get("unison")) |uv| self.unison.applyJson(uv) else self.unison.reset();
    }
    const params = parsed.value.object.get("params") orelse return;
    if (params != .object) return;
    // A preset is a whole patch: what it doesn't name goes back to its
    // default, so nothing of the last patch (a matrix route, a switch)
    // lingers.
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        const v = storedValue(ctl.*, machine.Machine.savedDefault(ctl.idSlice(), ctl.default));
        switch (ctl.kind) {
            .switch_sel, .int_range => self.setControlRaw(i, v),
            .direct_f64 => self.setControlNormSnap(i, v),
        }
    }
    var it = params.object.iterator();
    while (it.next()) |kv| applyControlValue(self, kv.key_ptr.*, jsonF64(kv.value_ptr.*));
    refFromControls(self);
    self.refreshAntialias();
}

fn jsonF64(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

// {"smp": "path/to/kit"}: every asset with a source path. Asset names are
// manifest identifiers; paths are JSON-escaped.
fn writeAssetsJsonImpl(state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    var first = true;
    for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
        var rb: [storage.MAX_PATH]u8 = undefined;
        const path = storage.ref(&rb, self.assetPath(ai));
        if (path.len == 0) continue;
        try out.appendSlice(alloc, if (first) "{\"" else ",\"");
        first = false;
        try out.appendSlice(alloc, req.nameSlice());
        try out.appendSlice(alloc, "\":\"");
        for (path) |ch| switch (ch) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            0...0x1f => {},
            else => try out.append(alloc, ch),
        };
        try out.append(alloc, '"');
    }
    if (!first) try out.append(alloc, '}');
}

fn noteLabelsImpl(state: *anyopaque) []const machine.NoteLabel {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    // Session Kit maps the internal wires-off zone to the snare blend.
    if (self.kit_piece != null) return self.desc.noteLabels();
    if (self.km_label_count > 0) return self.km_labels[0..self.km_label_count];
    return self.desc.noteLabels();
}

// {"clap":{"level":-6},"kick":{"tune":-2,"decay":0.4}}: zones whose edits
// aren't flat, by name (names are file stems; quotes and backslashes are
// dropped rather than escaped). A reversed sound adds "reverse":true, a
// copy "copy":"<source name>","key":<key>.
fn writeZonesJsonImpl(state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ai = self.keymapAsset() orelse return;
    const km = &self.asset_keymap[ai];
    const e = &self.zone_edits;
    var first = true;
    if (self.gutter != .auto) {
        try out.appendSlice(alloc, "{\"" ++ gutter_key ++ "\":\"");
        try out.appendSlice(alloc, @tagName(self.gutter));
        try out.append(alloc, '"');
        first = false;
    }
    var buf: [160]u8 = undefined;
    const d = &self.zone_derive;
    for (km.names, 0..) |nm, i| {
        // one entry per sound: its layers share the name and the edits
        const dup = for (km.names[0..i]) |prev| {
            if (std.mem.eql(u8, prev.slice(), nm.slice())) break true;
        } else false;
        if (dup) continue;
        const rev = d.isReversed(nm.slice());
        const copy = d.copyIndex(nm.slice());
        const mapped_sound = for (km.names[i..], i..) |name, j| {
            if (self.map_edits[j] != null and std.mem.eql(u8, name.slice(), nm.slice())) break true;
        } else false;
        if (!mapped_sound and e.level[i] == 0 and e.tune[i] == 0 and e.decay[i] == 0 and e.tone[i] == 0 and e.cut[i] == 0 and !rev and copy == null) continue;
        try out.appendSlice(alloc, if (first) "{\"" else ",\"");
        first = false;
        try appendZoneName(out, alloc, nm.slice());
        const frag = try std.fmt.bufPrint(&buf, "\":{{\"level\":{d},\"tune\":{d},\"decay\":{d},\"tone\":{d},\"cut\":{d}", .{ e.level[i], e.tune[i], e.decay[i], e.tone[i], e.cut[i] });
        try out.appendSlice(alloc, frag);
        if (mapped_sound) {
            try out.appendSlice(alloc, ",\"map\":[");
            for (km.names[i..], i..) |name, j| {
                if (!std.mem.eql(u8, name.slice(), nm.slice())) continue;
                if (j != i) try out.append(alloc, ',');
                if (self.map_edits[j]) |r| {
                    try out.appendSlice(alloc, try std.fmt.bufPrint(&buf, "[{d},{d},{d},{d},{d}]", .{ r.low, r.high, r.soft, r.hard, r.root }));
                } else try out.appendSlice(alloc, "null");
            }
            try out.append(alloc, ']');
        }
        if (rev) try out.appendSlice(alloc, ",\"reverse\":true");
        if (copy) |ci| {
            try out.appendSlice(alloc, ",\"copy\":\"");
            try appendZoneName(out, alloc, d.copies[ci].from.slice());
            try out.appendSlice(alloc, try std.fmt.bufPrint(&buf, "\",\"key\":{d}", .{d.copies[ci].key}));
        }
        try out.append(alloc, '}');
    }
    if (!first) try out.append(alloc, '}');
}

fn appendZoneName(out: *std.ArrayList(u8), alloc: std.mem.Allocator, name: []const u8) !void {
    for (name) |ch| if (ch != '"' and ch != '\\' and ch >= 0x20) try out.append(alloc, ch);
}

/// Set edits by zone name; every zone of that name (an SFZ can reuse a
/// sample) takes them. Zones not named start flat. Reversals and copies
/// are set first (reloading the keymap when they changed), so a copy's
/// own edits find it.
fn applyZonesJsonImpl(state: *anyopaque, zones: std.json.Value) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (zones != .object) return;
    const ai = self.keymapAsset() orelse return;
    var gutter: Gutter = .auto;
    if (std.mem.eql(u8, self.desc.assets[ai].nameSlice(), "smp")) {
        if (zones.object.get(gutter_key)) |v| if (v == .string) {
            gutter = std.meta.stringToEnum(Gutter, v.string) orelse .auto;
        };
    }
    var d = keymap.Derive{};
    var dit = zones.object.iterator();
    while (dit.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const o = kv.value_ptr.object;
        if (o.get("copy")) |cv| if (cv == .string) {
            const key = if (o.get("key")) |k| std.math.clamp(jsonF64(k), 0, 127) else 0;
            d.addCopy(kv.key_ptr.*, cv.string, @intFromFloat(key));
        };
        if (o.get("reverse")) |rv| if (rv == .bool and rv.bool) d.setReversed(kv.key_ptr.*, true);
    }
    // copies in the order they were made: sources before their copies
    sortCopies(&d);
    if (!d.eql(&self.zone_derive)) {
        self.zone_derive = d;
        self.rederive(ai);
    }
    const km = &self.asset_keymap[ai];
    var e = keymap.ZoneEdits{};
    e.hit = self.zone_edits.hit;
    e.last = self.zone_edits.last;
    var ranges = mapping.empty;
    var it = zones.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const o = kv.value_ptr.object;
        var nth: usize = 0;
        for (km.names, 0..) |nm, i| {
            if (!std.mem.eql(u8, nm.slice(), kv.key_ptr.*)) continue;
            if (o.get("map")) |arr| {
                if (arr == .array and nth < arr.array.items.len and std.mem.eql(u8, self.desc.assets[ai].nameSlice(), "smp")) ranges[i] = mapping.Range.parse(arr.array.items[nth]);
            }
            nth += 1;
            if (o.get("level")) |v| e.level[i] = std.math.clamp(jsonF64(v), -48, 24);
            if (o.get("tune")) |v| e.tune[i] = std.math.clamp(jsonF64(v), -48, 48);
            if (o.get("decay")) |v| e.decay[i] = std.math.clamp(jsonF64(v), 0, 30);
            if (o.get("tone")) |v| e.tone[i] = std.math.clamp(jsonF64(v), -6, 6);
            if (o.get("cut")) |v| e.cut[i] = @round(std.math.clamp(jsonF64(v), 0, CUT_MAX));
        }
    }
    // Publish the zone edits and ranges in one coherent handoff.
    self.zone_edits.level = e.level;
    self.zone_edits.tune = e.tune;
    self.zone_edits.decay = e.decay;
    self.zone_edits.tone = e.tone;
    self.zone_edits.cut = e.cut;
    if (self.gutter != gutter) {
        self.gutter = gutter;
        self.rebuildLabels(ai);
    }
    if (!std.meta.eql(self.map_edits, ranges)) {
        self.map_edits = ranges;
        self.publishMap(ai);
    }
    self.publishZoneEdits();
}

/// Order copies so each comes after the copy it was made from (JSON
/// objects keep no order we can rely on).
fn sortCopies(d: *keymap.Derive) void {
    var placed: usize = 0;
    var guard: usize = 0;
    while (placed < d.copy_n and guard < keymap.MAX_DERIVED * keymap.MAX_DERIVED) : (guard += 1) {
        // find an unplaced copy whose source isn't an unplaced copy
        var pick: ?usize = null;
        for (placed..d.copy_n) |i| {
            const from = d.copies[i].from.slice();
            const waits = for (placed..d.copy_n) |j| {
                if (j != i and std.mem.eql(u8, d.copies[j].name.slice(), from)) break true;
            } else false;
            if (!waits) {
                pick = i;
                break;
            }
        }
        const i = pick orelse return; // a cycle: leave the rest
        std.mem.swap(keymap.Copy, &d.copies[placed], &d.copies[i]);
        placed += 1;
    }
}

fn resetZoneEdits(self: *FyRawMachine) void {
    if (!self.zone_derive.empty()) {
        self.zone_derive = .{};
        if (self.keymapAsset()) |ai| self.rederive(ai);
    }
    if (self.gutter != .auto) {
        self.gutter = .auto;
        if (self.keymapAsset()) |ai| self.rebuildLabels(ai);
    }
    const flat = keymap.ZoneEdits{};
    self.zone_edits.level = flat.level;
    self.zone_edits.tune = flat.tune;
    self.zone_edits.decay = flat.decay;
    self.zone_edits.tone = flat.tone;
    self.zone_edits.cut = flat.cut;
    if (self.map_tables != null) {
        self.map_edits = mapping.empty;
        if (self.keymapAsset()) |ai| self.publishMap(ai);
    }
    self.publishZoneEdits();
}

fn loadAssetImpl(state: *anyopaque, name: []const u8, path: []const u8) bool {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ai = self.assetIndexByName(name) orelse return false;
    if (std.mem.eql(u8, self.assetPath(ai), path)) return true;
    return self.loadAssetRuntime(ai, path);
}

/// The browser drops a wavetable: the `osc`-th oscillator view's USER
/// table loads it and its TABLE switch moves to USER.
fn loadTableImpl(state: *anyopaque, path: []const u8, osc: usize) bool {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    var n: usize = 0;
    for (self.desc.displays[0..self.desc.display_count]) |*d| {
        if (d.kind != .wavetable) continue;
        if (n < osc) {
            n += 1;
            continue;
        }
        var it = std.mem.splitScalar(u8, d.sourceSlice(), ',');
        const prefix = it.next() orelse return false;
        _ = it.next();
        const user = it.next() orelse return false;
        const ai = self.assetIndexByName(user) orelse return false;
        if (!self.desc.assets[ai].wavetable) return false;
        if (!self.loadAssetRuntime(ai, path)) return false;
        if (prefixedCtl(self, prefix, "-table")) |ti| {
            const ctl = &self.desc.controls[ti];
            for (0..ctl.option_count) |oi| {
                if (std.mem.eql(u8, std.mem.span(ctl.optionLabelZ(oi)), "USER")) pickOption(self, ti, oi);
            }
        }
        return true;
    }
    return false;
}

// ── Wavetable editor (docs/15 §Wavetable editor) ─────────────────────

/// EDIT on an oscillator's view opens the editor on its USER table
/// (asset `ai`). A bank table (`copy`) is copied in first; the caller
/// switches the oscillator to USER, so the bank stays as it ships.
fn openTableEditor(self: *FyRawMachine, ai: usize, osc: []const u8, copy: ?synth_views.Table, copy_name: []const u8) void {
    const doc = self.wt_docs[ai] orelse blk: {
        const d = self.alloc.create(wte.Doc) catch return;
        d.* = wte.Doc.init(self.alloc) catch {
            self.alloc.destroy(d);
            return;
        };
        // What plays now, read back from its fullest levels.
        const t = self.asset_wt[ai];
        if (t.frames > 0) d.loadBuilt(t.data, 0, t.frames);
        _ = d.takeDirty();
        self.wt_docs[ai] = d;
        break :blk d;
    };
    if (copy) |t| {
        if (t.count > 0) doc.loadBuilt(t.data, t.first, t.count);
        setAssetLabel(self, ai, copy_name);
        syncTableDoc(self, ai);
    }
    const n = @min(osc.len, self.wt_osc.len);
    @memcpy(self.wt_osc[0..n], osc[0..n]);
    self.wt_osc_len = n;
    self.wt_editing = ai;
    self.wt_view = .{};
}

fn setAssetLabel(self: *FyRawMachine, ai: usize, label: []const u8) void {
    const n = @min(label.len, self.asset_label[ai].len);
    std.mem.copyForwards(u8, self.asset_label[ai][0..n], label[0..n]);
    self.asset_label_len[ai] = n;
}

/// Rebuild what the doc changed into the table the voices play. The
/// levels are built off audio and published as a new immutable table.
fn syncTableDoc(self: *FyRawMachine, ai: usize) void {
    const doc = self.wt_docs[ai] orelse return;
    const d = doc.takeDirty() orelse return;
    self.wt_unsaved[ai] = true;
    self.wt_lib_len = 0; // the library's copy is the table before this edit
    self.wt_edited = true;
    if (!self.reserveAssetRetirement()) {
        doc.resized = true; // retain dirty work for the next UI frame
        return;
    }
    var t: wavetable.Table = undefined;
    if (d.resized or self.asset_wt[ai].frames != doc.count or wt_cache.isShared(self.asset_wt[ai])) {
        t = doc.build(self.alloc) catch {
            doc.resized = true;
            return;
        };
    } else {
        t = self.asset_wt[ai];
        t.data = self.alloc.dupe(f64, t.data) catch {
            doc.resized = true;
            return;
        };
        doc.writeFrames(t.data[d.lo * wavetable.STRIDE ..], d.lo, d.hi);
    }
    self.asset_retired.append(self.asset_generation + 1, .{ .table = self.asset_wt[ai] });
    self.asset_wt[ai] = t;
    self.publishAssets(false);
}

/// The editor in place of the panel's pages, until DONE.
fn drawTableEditor(self: *FyRawMachine, ui: *Ui, r: Rect, ai: usize) void {
    const doc = self.wt_docs[ai] orelse {
        self.wt_editing = null;
        return;
    };
    var lb: [96]u8 = undefined;
    const label = std.ascii.upperString(&lb, self.asset_label[ai][0..self.asset_label_len[ai]]);
    var nb: [160]u8 = undefined;
    var lu: [48]u8 = undefined;
    var ub: [80]u8 = undefined;
    const lib_note = if (self.wt_lib_len > 0) std.fmt.bufPrint(&ub, " · IN LIBRARY AS {s}", .{std.ascii.upperString(&lu, self.wt_lib[0..self.wt_lib_len])}) catch "" else "";
    const name = std.fmt.bufPrint(&nb, "{s} · {s}{s}{s}", .{ self.wt_osc[0..self.wt_osc_len], label, if (self.wt_unsaved[ai]) " *" else "", lib_note }) catch "";
    const res = wt_editor.editor(ui, r, doc, &self.wt_view, .{ .name = name, .can_save = true, .can_library = true });
    syncTableDoc(self, ai);
    if (res.save) saveTableAs(self, ai);
    if (res.library) saveTableToLibrary(self, ai);
    if (res.done) self.wt_editing = null;
}

/// SAVE: the table to a file of the user's choosing, which the
/// oscillator then reads.
fn saveTableAs(self: *FyRawMachine, ai: usize) void {
    const doc = self.wt_docs[ai] orelse return;
    var nb: [100]u8 = undefined;
    const stem = std.fs.path.stem(self.asset_label[ai][0..self.asset_label_len[ai]]);
    const def = std.fmt.bufPrint(&nb, "{s}.wav", .{if (stem.len > 0) stem else "wavetable"}) catch "wavetable.wav";
    const path = (native_dialog.saveAudioFile(self.alloc, def, "wav") catch null) orelse return;
    defer self.alloc.free(path);
    if (!wavetable_file.save(self.alloc, doc, path)) return;
    self.setAssetSource(ai, path);
    self.asset_loaded[ai] = true;
    self.wt_unsaved[ai] = false;
}

/// LIBRARY: a copy of the table in the home folder's Wavetables
/// (docs/25 §Save to Library), under a name not taken. The oscillator
/// keeps reading the project's own table.
fn saveTableToLibrary(self: *FyRawMachine, ai: usize) void {
    const doc = self.wt_docs[ai] orelse return;
    var hb: [storage.MAX_PATH]u8 = undefined;
    var db: [storage.MAX_PATH]u8 = undefined;
    const dir = std.fmt.bufPrint(&db, "{s}/Wavetables", .{storage.home(&hb)}) catch return;
    storage.makeParents(dir);
    var sb: [64]u8 = undefined;
    const stem = wavetable_file.slug(&sb, std.fs.path.stem(self.asset_label[ai][0..self.asset_label_len[ai]]));
    var pb: [storage.MAX_PATH]u8 = undefined;
    const path = wavetable_file.freshPath(&pb, dir, if (stem.len > 0) stem else "wavetable");
    if (path.len == 0 or !wavetable_file.save(self.alloc, doc, path)) {
        std.log.err("wavetable: could not write {s} to the library", .{path});
        return;
    }
    const base = std.fs.path.stem(path);
    const n = @min(base.len, self.wt_lib.len);
    @memcpy(self.wt_lib[0..n], base[0..n]);
    self.wt_lib_len = n;
    std.log.info("wavetable saved to the library: {s}", .{path});
}

/// Project save: every table edited since its file was written goes to
/// the project's tables folder, under the file it already has there or
/// a new one named for the track and the asset.
fn takeEditedImpl(state: *anyopaque) bool {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    defer self.wt_edited = false;
    return self.wt_edited;
}

fn saveFilesImpl(state: *anyopaque, project_path: []const u8, track_name: []const u8) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    for (0..self.desc.asset_count) |ai| {
        const doc = self.wt_docs[ai] orelse continue;
        if (!self.wt_unsaved[ai]) continue;
        var db: [1024]u8 = undefined;
        var ab: [storage.MAX_PATH]u8 = undefined;
        const dir = wavetable_file.tablesDir(&db, storage.absolute(&ab, project_path));
        if (dir.len == 0) continue;
        var pb: [1024]u8 = undefined;
        var cb: [storage.MAX_PATH]u8 = undefined;
        const cur = storage.absolute(&cb, self.assetPath(ai));
        const path = if (wavetable_file.inDir(cur, dir)) blk: {
            @memcpy(pb[0..cur.len], cur);
            break :blk pb[0..cur.len];
        } else blk: {
            storage.makeParents(dir);
            var sb: [128]u8 = undefined;
            var raw: [160]u8 = undefined;
            const name = std.fmt.bufPrint(&raw, "{s} {s}", .{ track_name, self.desc.assets[ai].nameSlice() }) catch "table";
            break :blk wavetable_file.freshPath(&pb, dir, wavetable_file.slug(&sb, name));
        };
        if (path.len == 0 or !wavetable_file.save(self.alloc, doc, path)) {
            std.log.err("wavetable: could not write {s}", .{path});
            continue;
        }
        self.setAssetSource(ai, path);
        self.asset_loaded[ai] = true;
        self.wt_unsaved[ai] = false;
    }
}

// ── Automation hooks (docs/22) ───────────────────────────────────────

/// UI and audio queries read the last audio-prepared latency, never the
/// concurrently written parameter buffer. Snapped/discrete target changes
/// are prepared by adoptImpl before the engine computes path compensation.
fn latencyImpl(state: *anyopaque) u32 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.reported_latency.load(.acquire);
}

/// Idle skipping (docs/04): the longest host buffer (a delay's ring can
/// play back that long after it went quiet) plus the declared `tail!`.
fn tailImpl(state: *anyopaque, sample_rate: f64) u32 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.desc.tail_s < 0) return machine.TAIL_FOREVER;
    var s = self.desc.tail_s;
    for (self.desc.buffers[0..self.desc.buffer_count]) |b| s = @max(s, b.seconds + self.desc.tail_s);
    return @intFromFloat(@min(@ceil(s * sample_rate), 1e9));
}

fn takeWakeImpl(state: *anyopaque) bool {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.wake_req.swap(false, .acq_rel);
}

fn controlCountImpl(state: *anyopaque) usize {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.desc.control_count;
}

fn setKnobImpl(state: *anyopaque, i: usize, knob: f32) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (i >= self.desc.control_count) return;
    switch (self.desc.controls[i].kind) {
        .direct_f64 => self.setControlNorm(i, knob),
        .switch_sel, .int_range => self.setControlRaw(i, knob),
    }
}

fn controlInfoImpl(state: *anyopaque, i: usize) machine.ControlInfo {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ctl = &self.desc.controls[i];
    var info = machine.ControlInfo{ .id = ctl.idSlice(), .label = ctl.label[0..ctl.label_len], .module = ctl.moduleSlice() };
    switch (ctl.kind) {
        .direct_f64 => {},
        .switch_sel => {
            info.stepped = true;
            info.hi = @floatFromInt(@max(ctl.option_count, 1) - 1);
        },
        .int_range => {
            info.stepped = true;
            info.lo = @floatCast(ctl.min);
            info.hi = @floatCast(ctl.max);
        },
    }
    return info;
}

/// Knob space → real units, the preset convention (switches: option index).
fn controlValueImpl(state: *anyopaque, i: usize, knob: f32) f64 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ctl = self.desc.controls[i];
    return switch (ctl.kind) {
        .switch_sel => @floatFromInt(switchIndex(ctl, knob)),
        .int_range => intRangeValue(ctl, knob),
        .direct_f64 => normToValue(ctl, knob),
    };
}

fn controlKnobImpl(state: *anyopaque, i: usize, value: f64) f32 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ctl = self.desc.controls[i];
    return switch (ctl.kind) {
        .switch_sel => @floatFromInt(switchIndex(ctl, @floatCast(value))),
        .int_range => @floatCast(intRangeValue(ctl, @floatCast(value))),
        .direct_f64 => valueToNorm(ctl, value),
    };
}

fn controlBaseImpl(state: *anyopaque, i: usize) f32 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.controlNorm(i);
}

fn formatControlImpl(state: *anyopaque, i: usize, knob: f32, buf: []u8) []const u8 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const ctl = &self.desc.controls[i];
    return switch (ctl.kind) {
        .switch_sel => std.fmt.bufPrint(buf, "{s}", .{std.mem.span(ctl.optionLabelZ(switchIndex(ctl.*, knob)))}) catch "?",
        .int_range => std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(intRangeValue(ctl.*, knob)))}) catch "?",
        .direct_f64 => blk: {
            var vb: [16:0]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}", .{std.mem.span(formatControlValue(&vb, normToValue(ctl.*, knob)))}) catch "?";
        },
    };
}

fn setAutoUiImpl(state: *anyopaque, i: usize, knob: ?f32) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (i >= MAX_CONTROLS) return;
    self.ui_auto[i] = knob;
    // Nothing left to override once the lane is gone.
    if (knob == null) self.auto_override[i].store(0, .monotonic);
}

fn setModImpl(state: *anyopaque, i: usize, knob: ?f32) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (i >= self.desc.control_count) return;
    if (knob) |k| {
        const v = if (self.desc.controls[i].kind == .direct_f64) std.math.clamp(k, 0, 1) else k;
        if (!self.mod_on[i] or self.mod_val[i] != v) self.wake_req.store(true, .release);
        self.mod_on[i] = true;
        self.mod_val[i] = v;
        self.mod_shown[i].store(@bitCast(v), .monotonic);
    } else {
        if (self.mod_on[i]) self.wake_req.store(true, .release);
        self.mod_on[i] = false;
        self.mod_shown[i].store(MOD_NONE, .monotonic);
    }
}

fn clearOverridesImpl(state: *anyopaque) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    for (&self.auto_override) |*o| o.store(0, .monotonic);
}

fn takeTouchImpl(state: *anyopaque) ?machine.Touch {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const t = self.touch;
    self.touch = null;
    return t;
}

fn takeAutoRequestImpl(state: *anyopaque) ?machine.AutoRequest {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const r = self.auto_request;
    self.auto_request = null;
    return r;
}

// Host param-set (project load): apply one id→value pair. Same real-value
// convention as presets.
fn setParamImpl(state: *anyopaque, id: []const u8, value: f64) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    applyControlValue(self, id, value);
    self.refreshAntialias();
}

// Dump current control values as a JSON object {"id": realValue, ...} into
// `out`. Real values match the preset convention (Hz/sec/option index), so
// presets and embedded project settings share one representation.
fn writeParamsJsonImpl(state: *anyopaque, out: *std.ArrayList(u8), alloc: std.mem.Allocator) anyerror!void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    try out.append(alloc, '{');
    // Control ids are [a-z0-9-] (no JSON-escaping needed); values are finite.
    var buf: [96]u8 = undefined;
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        const value: f64 = switch (ctl.kind) {
            .switch_sel => @floatFromInt(switchIndex(ctl.*, self.controlNorm(i))),
            .int_range => intRangeValue(ctl.*, self.controlNorm(i)),
            .direct_f64 => normToValue(ctl.*, self.controlNorm(i)),
        };
        const sep: []const u8 = if (i > 0) "," else "";
        const frag = std.fmt.bufPrint(&buf, "{s}\"{s}\":{d}", .{ sep, ctl.idSlice(), value }) catch continue;
        try out.appendSlice(alloc, frag);
    }
    try out.append(alloc, '}');
}

// Serialize the current control values to a JSON preset body:
// {"slab":"preset","schema":1,"machine":"<id>","params":{"id":value,...}}.
// Control ids are [a-z0-9-] so no JSON escaping is needed. Its files are
// named for where the preset goes (docs/25 §Save to Library): a project's
// preset names the package's files relative to it; one saved to the
// library takes copies of the files only the project has.
fn buildPresetContent(self: *FyRawMachine, content: []u8, bank: presets_mod.Bank) ?usize {
    var used: usize = 0;
    {
        const head = std.fmt.bufPrint(content[used..], "{{\"slab\":\"preset\",\"schema\":1,\"machine\":\"{s}\",\"params\":{{", .{self.machineId()}) catch return null;
        used += head.len;
    }
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        const value: f64 = switch (ctl.kind) {
            .switch_sel => @floatFromInt(switchIndex(ctl.*, self.controlNorm(i))),
            .int_range => intRangeValue(ctl.*, self.controlNorm(i)),
            .direct_f64 => normToValue(ctl.*, self.controlNorm(i)),
        };
        const sep: []const u8 = if (i > 0) "," else "";
        const frag = std.fmt.bufPrint(content[used..], "{s}\"{s}\":{d}", .{ sep, ctl.idSlice(), value }) catch return null;
        used += frag.len;
    }
    const close = std.fmt.bufPrint(content[used..], "}}", .{}) catch return null;
    used += close.len;
    // Files loaded over the manifest's default go with the preset.
    var first = true;
    for (self.desc.assets[0..self.desc.asset_count], 0..) |*req, ai| {
        if (!self.asset_loaded[ai]) continue;
        var rb: [storage.MAX_PATH]u8 = undefined;
        var cb: [storage.MAX_PATH]u8 = undefined;
        const path = presetAssetRef(self, &rb, &cb, ai, bank) orelse continue;
        if (path.len == 0 or std.mem.indexOfAny(u8, path, "\"\\") != null) continue;
        const frag = std.fmt.bufPrint(content[used..], "{s}\"{s}\":\"{s}\"", .{ if (first) ",\"assets\":{" else ",", req.nameSlice(), path }) catch return null;
        used += frag.len;
        first = false;
    }
    if (!first) {
        const c2 = std.fmt.bufPrint(content[used..], "}}", .{}) catch return null;
        used += c2.len;
    }
    {
        var zl: std.ArrayList(u8) = .empty;
        defer zl.deinit(self.alloc);
        writeZonesJsonImpl(self, &zl, self.alloc) catch return null;
        if (zl.items.len > 0) {
            const zf = std.fmt.bufPrint(content[used..], ",\"zones\":{s}", .{zl.items}) catch return null;
            used += zf.len;
        }
    }
    // Unison travels with the preset: a supersaw lead is its stack.
    if (self.canUnison() and !self.unison.isDefault()) {
        var ul: std.ArrayList(u8) = .empty;
        defer ul.deinit(self.alloc);
        self.unison.writeJson(&ul, self.alloc) catch return null;
        const uf = std.fmt.bufPrint(content[used..], ",\"unison\":{s}", .{ul.items}) catch return null;
        used += uf.len;
    }
    const tail = std.fmt.bufPrint(content[used..], "}}\n", .{}) catch return null;
    used += tail.len;
    return used;
}

/// How a preset going to `bank` names asset `ai`'s file.
fn presetAssetRef(self: *FyRawMachine, rb: []u8, cb: []u8, ai: usize, bank: presets_mod.Bank) ?[]const u8 {
    const file = self.assetPath(ai);
    const pd = storage.projectDir();
    const in_package = std.mem.endsWith(u8, pd, ".slab") and file.len > pd.len + 1 and
        std.mem.startsWith(u8, file, pd) and file[pd.len] == '/';
    switch (bank) {
        .project => {
            storage.beginProjectSave();
            defer storage.endProjectSave();
            return storage.ref(rb, file);
        },
        .user => if (in_package) {
            // The library can't point into a project: it takes a copy.
            var hb: [storage.MAX_PATH]u8 = undefined;
            const folder = if (self.desc.assets[ai].wavetable) "Wavetables" else "Samples";
            const copy = package.copyInto(self.alloc, cb, storage.home(&hb), folder, file) catch |err| {
                std.log.err("preset: could not copy {s} to the library: {s}", .{ file, @errorName(err) });
                return null;
            };
            return storage.ref(rb, copy);
        },
        .factory => {},
    }
    return storage.ref(rb, file);
}

// Rescan the preset directory and re-find `name` as the current preset.
// Returns its sorted index, or null if it didn't reappear.
fn rescanAndSelect(self: *FyRawMachine, name: []const u8) ?machine.PresetIndex {
    self.presets = presets_mod.scanMachine(self.presetDir(), self.machineId());
    for (self.presets.names[0..self.presets.count], 0..) |*pn, i| {
        if (std.mem.eql(u8, pn.slice(), name)) {
            self.current_preset_idx = @intCast(i);
            refFromControls(self);
            return @intCast(i);
        }
    }
    return null;
}

// Write the current control values to preset `name` in `bank`, rescan,
// and select it. Returns the new sorted index.
fn writePreset(self: *FyRawMachine, name: []const u8, bank: presets_mod.Bank) ?machine.PresetIndex {
    if (self.preset_dir_len == 0) return null;
    var nb: [presets_mod.MAX_NAME + 16]u8 = undefined;
    const full = presets_mod.inBank(&nb, bank, name) orelse return null;
    if (full.len > presets_mod.MAX_NAME) return null;
    var content: [presets_mod.MAX_FILE]u8 = undefined;
    const used = buildPresetContent(self, &content, bank) orelse return null;
    if (!presets_mod.writePreset(self.presetDir(), self.machineId(), full, content[0..used])) return null;
    return rescanAndSelect(self, full);
}

/// Where Save puts a preset: the project's bank when the project is a
/// package, else the home folder's (an unsaved project has nowhere else).
fn defaultBank() presets_mod.Bank {
    return if (std.mem.endsWith(u8, storage.projectDir(), ".slab")) .project else .user;
}

// Save the current control values as `user-N` (first free N) in the
// default bank and rescan so the new preset shows up immediately.
fn savePresetImpl(state: *anyopaque) ?machine.PresetIndex {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.preset_dir_len == 0) return null;
    const bank = defaultBank();
    var name_buf: [presets_mod.MAX_NAME]u8 = undefined;
    var full_buf: [presets_mod.MAX_NAME + 16]u8 = undefined;
    var n: usize = 1;
    const name = blk: while (n < 100) : (n += 1) {
        const candidate = std.fmt.bufPrint(&name_buf, "user-{d}", .{n}) catch return null;
        const full = presets_mod.inBank(&full_buf, bank, candidate) orelse return null;
        if (!self.presets.contains(full)) break :blk candidate;
    } else return null;
    return writePreset(self, name, bank);
}

// Save under a caller-supplied name in the default bank. Sanitizes to the
// preset name limits; an empty/oversized name fails. Overwrites an
// existing preset of the same name.
fn savePresetNamedImpl(state: *anyopaque, name_z: [*:0]const u8) ?machine.PresetIndex {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const name = presetSanitize(std.mem.span(name_z)) orelse return null;
    return writePreset(self, name, defaultBank());
}

// Save to the library (the home folder's User bank), with copies of the
// files only the project has.
fn savePresetLibraryImpl(state: *anyopaque, name_z: [*:0]const u8) ?machine.PresetIndex {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const name = presetSanitize(std.mem.span(name_z)) orelse return null;
    return writePreset(self, name, .user);
}

// Rename preset `index` to `new_name`: rename the file on disk, rescan, and
// keep it selected. Returns the new sorted index.
fn renamePresetImpl(state: *anyopaque, index: machine.PresetIndex, new_name_z: [*:0]const u8) ?machine.PresetIndex {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.preset_dir_len == 0 or index >= self.presets.count) return null;
    const new_name = presetSanitize(std.mem.span(new_name_z)) orelse return null;
    var old_buf: [presets_mod.MAX_NAME]u8 = undefined;
    const old = self.presets.names[index].slice();
    if (old.len > old_buf.len) return null;
    @memcpy(old_buf[0..old.len], old);
    // Factory presets are read-only: only Project and User ones rename.
    var nb: [presets_mod.MAX_NAME * 2]u8 = undefined;
    const full = presets_mod.renameIn(&nb, self.presetDir(), self.machineId(), old_buf[0..old.len], new_name) orelse return null;
    return rescanAndSelect(self, full);
}

// Trim surrounding space and reject empty / oversized / path-bearing names
// (the `/` subdir separator is reserved for factory grouping dirs).
fn presetSanitize(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > presets_mod.MAX_NAME) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '/') != null) return null;
    return trimmed;
}

fn codeHashImpl(state: *anyopaque) u64 {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    return self.code_hash;
}

/// Hash the machine's file and everything it included, in path order.
fn codeHashOf(host: *FyHost, path: []const u8) u64 {
    var paths: [129][]const u8 = undefined;
    var n: usize = 0;
    paths[n] = path;
    n += 1;
    var it = host.fy.file_ns_map.keyIterator();
    while (it.next()) |k| {
        if (n == paths.len) break;
        if (std.mem.endsWith(u8, k.*, path) or std.mem.endsWith(u8, path, k.*)) continue;
        paths[n] = k.*;
        n += 1;
    }
    std.sort.pdq([]const u8, paths[1..n], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var h = std.hash.Wyhash.init(0);
    for (paths[0..n]) |p| {
        h.update(std.fs.path.basename(p));
        var zb: [1024]u8 = undefined;
        const z = std.mem.printSentinel(&zb, "{s}", .{p}, 0) catch continue;
        const fd = std.c.open(z.ptr, .{});
        if (fd < 0) continue;
        defer _ = std.c.close(fd);
        var buf: [16384]u8 = undefined;
        while (true) {
            const got = std.c.read(fd, &buf, buf.len);
            if (got <= 0) break;
            h.update(buf[0..@intCast(got)]);
        }
    }
    return h.final();
}

fn validateWord(host: *FyHost, word: []const u8) !void {
    // Composition (`call:`) words have no value-graph raw body to report —
    // they are validated by compileDsp2CompositionCaller instead.
    if (host.fy.isCompositionWord(word)) return;
    _ = try host.fy.reportDsp2RawWord(word);
}

pub fn normToValue(control: Control, norm: f32) f64 {
    const t = std.math.clamp(@as(f64, norm), 0.0, 1.0);
    return switch (control.curve) {
        .linear => control.min + (control.max - control.min) * t,
        .exp => control.min * @exp(@log(control.max / control.min) * t),
        .pow => control.min + (control.max - control.min) * t * t,
    };
}

fn valueToNorm(control: Control, value: f64) f32 {
    const v = std.math.clamp(value, control.min, control.max);
    const t = switch (control.curve) {
        .linear => (v - control.min) / (control.max - control.min),
        .exp => @log(v / control.min) / @log(control.max / control.min),
        .pow => @sqrt((v - control.min) / (control.max - control.min)),
    };
    return @floatCast(std.math.clamp(t, 0.0, 1.0));
}

fn switchIndex(control: Control, raw: f32) usize {
    if (control.option_count == 0) return 0;
    const r = @round(@as(f64, raw));
    const hi: f64 = @floatFromInt(control.option_count - 1);
    return @intFromFloat(std.math.clamp(r, 0, hi));
}

// Number of selectable steps in an int_range control (max - min + 1).
fn intRangeCount(control: Control) usize {
    return @intFromFloat(@round(control.max - control.min) + 1);
}

// The int_range param value: the stored raw rounded and clamped to [min, max].
fn intRangeValue(control: Control, raw: f32) f64 {
    return std.math.clamp(@round(@as(f64, raw)), control.min, control.max);
}

fn adoptImpl(state: *anyopaque) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    self.adoptAssets();
    self.adoptControls();
    if (self.desc.latency_sel > 0 and self.controls_dirty) {
        // Apply snaps/discrete choices before PDC observes the new version.
        // Zero samples advances no glide; only audio owns these parameters.
        _ = self.advanceSmoothing(0);
        self.syncRawParams(self.synced_sr, self.synced_tempo);
    }
    self.publishDisplay(); // requests are served even when muted/idle
}

fn renderImpl(state: *anyopaque, ctx: *const machine.MachineCtx, l: []f32, r: []f32) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    const frames = @min(@as(usize, @intCast(ctx.block_size)), @min(l.len, @min(r.len, MAX_BLOCK)));
    if (frames == 0) return;

    self.adoptAssets();
    self.adoptControls();
    defer self.publishZoneMeters();
    defer self.publishDisplay();
    // Audio owns state/params; compiled callers are stable while they run.

    self.kctx.beat = ctx.ppq_position;
    self.kctx.frames = @floatFromInt(frames);
    self.kctx.sr = ctx.sample_rate;
    if (self.desc.mode == .voice_sample) syncUnison(self) catch {
        self.failed = true;
        @memset(l[0..frames], 0);
        @memset(r[0..frames], 0);
        return;
    };

    // Steady knobs: one pass. Gliding or automated knobs: sub-blocks with
    // params re-synced between them; prepare still runs once per block (it
    // may reset per-block accumulators such as meters).
    const view: ?*const snapshot.AutoView = if (ctx.automation) |p| @ptrCast(@alignCast(p)) else null;
    const auto = if (view) |v| v.any() else false;
    if (!auto) @memset(self.auto_on[0..], false);
    const gliding = auto or self.anyGliding();
    self.keyed = keyChannels(ctx) != null;
    const chunk: usize = if (gliding) SMOOTH_CHUNK else frames;
    const beats_per_sample = ctx.tempo_bpm / (60.0 * ctx.sample_rate);
    var pos: usize = 0;
    while (pos < frames) : (pos += chunk) {
        const n = @min(chunk, frames - pos);
        // Block-prepare sees the same sub-block clock as automation/audio.
        // Beat-synced effects must not restart at the outer block on every
        // smoothing chunk.
        self.kctx.beat = ctx.ppq_position + @as(f64, @floatFromInt(pos)) * beats_per_sample;
        self.kctx.frames = @floatFromInt(n);
        if (auto) self.evalAutomation(view.?, ctx.ppq_position + @as(f64, @floatFromInt(pos)) * beats_per_sample);
        _ = self.advanceSmoothing(if (gliding) n else frames);
        self.syncRawParams(ctx.sample_rate, ctx.tempo_bpm);
        if (pos == 0) callPrepare(self, ctx.sample_rate) catch {
            self.failed = true;
            @memset(l[0..frames], 0);
            @memset(r[0..frames], 0);
            return;
        };
        var ev_buf: [256]machine.NoteEvent = undefined;
        var ports: [4][*]const f32 = undefined;
        const sub = subCtx(ctx, pos, n, &ev_buf, &ports);
        const ok = switch (self.desc.mode) {
            .voice_sample => renderVoiceSample(self, &sub, l[pos .. pos + n], r[pos .. pos + n]),
            .effect_block => renderEffectBlock(self, &sub, l[pos .. pos + n], r[pos .. pos + n]),
        };
        ok catch {
            self.failed = true;
            @memset(l[0..frames], 0);
            @memset(r[0..frames], 0);
            return;
        };
    }
    if (self.desc.mode == .voice_sample) self.updateIdle();
    if (self.has_scope) {
        var h = self.scope_head.load(.monotonic);
        if (self.stereo_scope) {
            for (l[0..frames], r[0..frames]) |a, b| {
                self.scope_buf[h % SCOPE_LEN] = a;
                self.scope_buf[h % SCOPE_LEN + 1] = b;
                h +%= 2;
            }
        } else for (l[0..frames], r[0..frames]) |a, b| {
            self.scope_buf[h % SCOPE_LEN] = (a + b) * 0.5;
            h +%= 1;
        }
        self.scope_head.store(h, .release);
    }
}

/// A view of `ctx` covering frames [pos, pos+n): events re-based into the
/// window, audio inputs offset. Whole-block calls get `ctx` back unchanged.
fn subCtx(ctx: *const machine.MachineCtx, pos: usize, n: usize, ev_buf: *[256]machine.NoteEvent, ports: *[4][*]const f32) machine.MachineCtx {
    var sub = ctx.*;
    sub.block_size = @intCast(n);
    if (pos == 0 and n == ctx.block_size) return sub;
    var count: usize = 0;
    if (ctx.note_in) |evs| for (evs[0..ctx.note_in_count]) |e| {
        const at: usize = e.sample_offset;
        const last = pos + n == ctx.block_size; // late offsets land in the final window
        if ((at >= pos and at < pos + n) or (last and at >= pos + n)) {
            if (count == ev_buf.len) break;
            ev_buf[count] = e;
            ev_buf[count].sample_offset = @intCast(@min(at, pos + n - 1) - pos);
            count += 1;
        }
    };
    sub.note_in = if (count > 0) ev_buf else null;
    sub.note_in_count = @intCast(count);
    if (ctx.audio_in_count >= 2) if (ctx.audio_in) |p| {
        // In L/R, and the sidechain key L/R when there is one (docs/23).
        const k: usize = @min(ctx.audio_in_count, 4);
        for (ports[0..k], p[0..k]) |*d, src| d.* = src + pos;
        sub.audio_in = ports;
    };
    return sub;
}

fn callPrepare(self: *FyRawMachine, sample_rate: f64) !void {
    const caller = if (self.prepare_caller) |*c_| c_ else return;
    // Prepare runs once per state region: per channel for effects, per
    // voice for polyphonic machines.
    _ = sample_rate; // already in kctx.sr (syncRawParams)
    for (0..self.regionCount()) |reg| _ = try caller.callRealtime(1, &self.entryArgs(reg));
}

fn renderVoiceSample(self: *FyRawMachine, ctx: *const machine.MachineCtx, l: []f32, r: []f32) !void {
    for (self.io[0..l.len]) |*f| {
        f.out_l = 0;
        f.out_r = 0;
    }

    const events = if (ctx.note_in) |p| p[0..ctx.note_in_count] else &[_]machine.NoteEvent{};
    var cursor: usize = 0;
    var event_index: usize = 0;
    while (cursor < l.len) {
        const next_event_sample = if (event_index < events.len)
            @min(@as(usize, @intCast(events[event_index].sample_offset)), l.len)
        else
            l.len;

        if (next_event_sample > cursor) {
            try renderVoiceSegment(self, cursor, next_event_sample);
            cursor = next_event_sample;
        }

        while (event_index < events.len and @min(@as(usize, @intCast(events[event_index].sample_offset)), l.len) == cursor) : (event_index += 1) {
            self.event_clock = self.clock + cursor;
            try applyNoteEvent(self, events[event_index]);
        }
    }
    self.clock += l.len;

    // No clamp: machines have headroom (docs/17 D5); only the master bus
    // soft-clips.
    if (self.desc.stereo or self.uni_panned) {
        for (l, r, self.io[0..l.len]) |*sl, *sr, f| {
            sl.* = @floatCast(f.out_l);
            sr.* = @floatCast(f.out_r);
        }
        return;
    }
    for (l, r, self.io[0..l.len]) |*sl, *sr, f| {
        const y: f32 = @floatCast(f.out_l);
        sl.* = y;
        sr.* = y;
    }
}

fn renderVoiceSegment(self: *FyRawMachine, start: usize, end: usize) !void {
    if (end <= start) return;
    const gated = self.desc.gated_count;
    if (self.shared_caller == null and gated == 0) return renderVoices(self, start, end);
    // A gate set since the last segment (by a note hook) wakes its word;
    // the host takes the gate down.
    var any_gated = false;
    for (0..gated) |k| {
        const gate: *align(1) f64 = @ptrCast(self.shared_mem.ptr + self.desc.gated_gate[k]);
        if (gate.* != 0) {
            gate.* = 0;
            self.gated_awake[k] = true;
        }
        any_gated = any_gated or self.gated_awake[k];
    }
    // Shared state (docs/04): the voices, then the shared words, in steps
    // of shared_period samples.
    // A machine that never idles (`-1.0 tail!`) runs its shared word from
    // the first block: a drone that needs no note.
    const main = self.shared_caller != null and (self.shared_awake or self.desc.tail_s < 0);
    if (!main and !any_gated) return renderVoices(self, start, end);
    const period = self.desc.shared_period;
    var at = start;
    while (at < end) {
        const n = @min(period, end - at);
        try renderVoices(self, at, at + n);
        if (main) try renderShared(self, &self.shared_caller.?, &self.shared_peak, at, at + n);
        for (0..gated) |k| {
            if (self.gated_awake[k]) try renderShared(self, &self.gated_caller[k].?, &self.gated_peak[k], at, at + n);
        }
        at += n;
    }
}

/// The shared word over io[start, end), accumulating like a voice; its
/// contribution is what keeps it awake.
fn renderShared(self: *FyRawMachine, caller: *RawCaller, peak: *f64, start: usize, end: usize) !void {
    const io = self.io[start..end];
    const snap = self.voice_snap[0..io.len];
    for (snap, io) |*d, f| d.* = f.out_l;
    self.kctx.chan = 0;
    // The word sees its step's first sample on ctx.clock, constant over
    // the call, so it can branch on where the step falls (docs/04).
    const block_clock = self.kctx.clock;
    self.kctx.clock = @floatFromInt(self.clock + start);
    defer self.kctx.clock = block_clock;
    const args = [_]Fy.Dsp2RawArg{
        .{ .ptr = @intFromPtr(&io[0]) },              .{ .ptr = @intFromPtr(&self.kctx) },
        .{ .ptr = @intFromPtr(self.shared_mem.ptr) }, .{ .ptr = self.paramsPtr() },
    };
    _ = try caller.callRealtime(@intCast(io.len), &args);
    var pk = peak.*;
    for (snap, io) |b, f| pk = @max(pk, @abs(f.out_l - b));
    peak.* = pk;
}

fn renderVoices(self: *FyRawMachine, start: usize, end: usize) !void {
    const caller = try effectCaller(self);
    // Polyphonic machines render every sounding voice; kernels of
    // multi-voice machines ACCUMULATE into the host-zeroed out buffer, in
    // voice order. In lane mode consecutive sounding voices render in
    // pairs, one per NEON lane, and sum in the same order.
    var active: [MAX_REGIONS]usize = undefined;
    var n_active: usize = 0;
    for (0..self.regionCount()) |voice| if (!self.voice_idle[voice]) {
        active[n_active] = voice;
        n_active += 1;
    };
    if (self.uni_panned) return renderVoicesPanned(self, caller, active[0..n_active], start, end);
    var i: usize = 0;
    if (neon_lanes) if (effectLanesCaller(self)) |lanes| {
        while (i + 1 < n_active) : (i += 2) try renderVoicePair(self, lanes, active[i], active[i + 1], start, end);
    };
    while (i < n_active) : (i += 1) try renderVoice(self, caller, active[i], self.io[start..end]);
}

/// Unison (docs/08 §Unison): each voice renders alone into frames that
/// start at -0.0, then adds into both sides of `io` at its pan gains
/// (lane pairs as ever, each lane its own frames).
fn renderVoicesPanned(self: *FyRawMachine, caller: *RawCaller, active: []const usize, start: usize, end: usize) !void {
    const io = self.io[start..end];
    const fa = self.io_u[0..io.len];
    const fb = self.io_r[0..io.len];
    var i: usize = 0;
    if (neon_lanes) if (effectLanesCaller(self)) |lanes| {
        while (i + 1 < active.len) : (i += 2) {
            freshFrames(fa, io);
            freshFrames(fb, io);
            try renderPairPass(self, lanes, active[i], active[i + 1], fa, fb);
            panVoice(self, active[i], fa, io);
            panVoice(self, active[i + 1], fb, io);
        }
    };
    while (i < active.len) : (i += 1) {
        freshFrames(fa, io);
        try renderVoice(self, caller, active[i], fa);
        panVoice(self, active[i], fa, io);
    }
}

fn freshFrames(dst: []IoFrame, src: []const IoFrame) void {
    for (dst, src) |*d, f| {
        d.* = f;
        d.out_l = -0.0;
        d.out_r = -0.0;
    }
}

/// Add voice `v`'s own frames `y` into `io` at its pan gains; its peak is
/// what it rendered, before gain.
fn panVoice(self: *FyRawMachine, v: usize, y: []const IoFrame, io: []IoFrame) void {
    const g = voiceGains(self, v);
    var pk = self.voice_peak[v];
    for (io, y) |*f, s| {
        const right = if (self.desc.stereo) s.out_r else s.out_l;
        pk = @max(pk, @abs(s.out_l), @abs(right));
        f.out_l += g[0] * s.out_l;
        f.out_r += g[1] * right;
    }
    self.voice_peak[v] = pk;
}

/// Voices `a` then `b` over [start, end), in one lane-mode pass: `a` adds
/// onto the buffer as it would alone; `b` renders into frames starting at
/// -0.0 (x + -0.0 is x, exactly), then the host adds them in. So the sum
/// is (S + ya) + yb, as `a` then `b` alone leave it, and each voice's
/// peak (what idling watches) is measured the same way.
fn renderVoicePair(self: *FyRawMachine, lanes: *RawCaller, a: usize, b: usize, start: usize, end: usize) !void {
    const io = self.io[start..end];
    const io_b = self.io_r[start..end];
    const snap = self.voice_snap[start..end];
    for (snap, io, io_b) |*d, f, *fb| {
        d.* = f.out_l;
        fb.* = f;
        fb.out_l = -0.0;
        fb.out_r = -0.0;
    }
    try renderPairPass(self, lanes, a, b, io, io_b);
    var pk_a = self.voice_peak[a];
    var pk_b = self.voice_peak[b];
    for (io, io_b, snap) |*f, fb, s0| {
        const after_a = f.out_l;
        pk_a = @max(pk_a, @abs(after_a - s0));
        f.out_l = after_a + fb.out_l;
        pk_b = @max(pk_b, @abs(f.out_l - after_a));
        f.out_r += fb.out_r;
    }
    self.voice_peak[a] = pk_a;
    self.voice_peak[b] = pk_b;
}

/// Voices `a` into `io` and `b` into `io_b` in one lane-mode pass, split
/// at both voices' control points.
fn renderPairPass(self: *FyRawMachine, lanes: *RawCaller, a: usize, b: usize, io: []IoFrame, io_b: []IoFrame) !void {
    var at: usize = 0;
    const len = io.len;
    while (at < len) {
        // Both voices' control points split the pass.
        var n = len - at;
        if (self.control_caller) |*ctl| {
            for ([2]usize{ a, b }) |v| if (self.voice_ctl_left[v] == 0) {
                _ = try ctl.callRealtime(1, &self.entryArgs(v));
                self.voice_ctl_left[v] = self.desc.control_period;
            };
            n = @min(n, @min(self.voice_ctl_left[a], self.voice_ctl_left[b]));
        }
        self.kctx.chan = @floatFromInt(a);
        self.kctx_r = self.kctx;
        self.kctx_r.chan = @floatFromInt(b);
        const args = [_]Fy.Dsp2RawArg{
            .{ .ptr = @intFromPtr(&io[at]) },    .{ .ptr = @intFromPtr(&io_b[at]) },
            .{ .ptr = @intFromPtr(&self.kctx) }, .{ .ptr = @intFromPtr(&self.kctx_r) },
            .{ .ptr = self.statePtrCh(a) },      .{ .ptr = self.statePtrCh(b) },
            .{ .ptr = self.paramsPtr() },
        };
        _ = try lanes.callRealtime(@intCast(n), &args);
        if (self.control_caller != null) {
            self.voice_ctl_left[a] -= n;
            self.voice_ctl_left[b] -= n;
        }
        at += n;
    }
}

fn renderVoice(self: *FyRawMachine, caller: *RawCaller, voice: usize, io: []IoFrame) !void {
    const snap = self.voice_snap[0..io.len];
    for (snap, io) |*d, f| d.* = f.out_l;
    const e = self.entryArgs(voice);
    if (self.control_caller) |*ctl| {
        // Slice the render at the voice's control points.
        var at: usize = 0;
        while (at < io.len) {
            if (self.voice_ctl_left[voice] == 0) {
                _ = try ctl.callRealtime(1, &e);
                self.voice_ctl_left[voice] = self.desc.control_period;
            }
            const n = @min(io.len - at, self.voice_ctl_left[voice]);
            const args = [_]Fy.Dsp2RawArg{ .{ .ptr = @intFromPtr(&io[at]) }, e[0], e[1], e[2] };
            _ = try caller.callRealtime(@intCast(n), &args);
            self.voice_ctl_left[voice] -= n;
            at += n;
        }
    } else {
        const args = [_]Fy.Dsp2RawArg{ .{ .ptr = @intFromPtr(&io[0]) }, e[0], e[1], e[2] };
        _ = try caller.callRealtime(@intCast(io.len), &args);
    }
    var pk = self.voice_peak[voice];
    for (snap, io) |b, f| pk = @max(pk, @abs(f.out_l - b));
    // A voice heard through a shared word reports its own level.
    if (self.desc.voice_level_sel > 0) pk = @max(pk, @abs(self.readStateF64(voice, self.desc.voice_level_sel - 1)));
    self.voice_peak[voice] = pk;
}

fn applyNoteEvent(self: *FyRawMachine, ev: machine.NoteEvent) !void {
    self.kctx.clock = @floatFromInt(self.event_clock);
    switch (ev.kind) {
        .note_on => {
            if (ev.velocity <= 0) {
                try noteOffEvent(self, ev);
            } else {
                try noteOnEvent(self, ev);
            }
        },
        .note_off => try noteOffEvent(self, ev),
        .expression => try noteExprEvent(self, ev),
        .reset => {
            self.mono_held_n = 0;
            for (0..self.regionCount()) |voice| {
                self.voice_gate[voice] = false;
                try callNoteOff(self, voice);
            }
        },
        else => {},
    }
}

// Pick a voice: an idle one (oldest first), else the oldest released one
// still ringing, else steal the oldest held one. `taken` voices are out
// (a unison group being filled). A group's voices share an age, so a steal
// takes the oldest group together.
fn allocVoice(self: *FyRawMachine, taken: []const bool) usize {
    const n = self.regionCount();
    const Pass = enum { idle, released, any };
    for ([_]Pass{ .idle, .released, .any }) |pass| {
        var best: ?usize = null;
        var best_age: u64 = std.math.maxInt(u64);
        for (0..n) |v| {
            if (taken[v]) continue;
            const ok = switch (pass) {
                .idle => self.voice_idle[v],
                .released => !self.voice_gate[v],
                .any => true,
            };
            if (ok and self.voice_age[v] < best_age) {
                best = v;
                best_age = self.voice_age[v];
            }
        }
        if (best) |b| return b;
    }
    return 0;
}

/// One note at a time: a mono machine, or a poly one whose pool unison
/// fills with a single note's voices.
fn isMonoMelodic(self: *const FyRawMachine) bool {
    return !self.desc.note_pitch and self.regionCount() / self.uni_count == 1;
}

/// Whether event `ev` refers to a note played as (pitch, id): by id when
/// both sides have one, else by pitch.
fn sameNote(pitch: f32, id: i32, ev: machine.NoteEvent) bool {
    if (ev.note_id >= 0 and id >= 0) return id == ev.note_id;
    return pitch == ev.pitch;
}

fn monoForget(self: *FyRawMachine, ev: machine.NoteEvent) void {
    var w: usize = 0;
    for (self.mono_held[0..self.mono_held_n], self.mono_held_id[0..self.mono_held_n]) |p, id| {
        if (sameNote(p, id, ev)) continue;
        self.mono_held[w] = p;
        self.mono_held_id[w] = id;
        w += 1;
    }
    self.mono_held_n = w;
}

// ── Unison (docs/08 §Unison) ─────────────────────────────────────────

/// Voice k of n spread over -1..1 (lowest to highest pitch); 0 alone.
fn uniPos(k: usize, n: usize) f64 {
    if (n <= 1) return 0;
    return 2.0 * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - 1)) - 1.0;
}

/// Uniform 0..1 from the instance's generator (deterministic renders).
fn uniRand(self: *FyRawMachine) f64 {
    var x = self.uni_rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    self.uni_rng = x;
    return @as(f64, @floatFromInt(x >> 11)) * (1.0 / 9007199254740992.0);
}

/// Voice `v`'s pitch offset in cents across DETUNE. Places bend outward
/// (|p|^1.5: the inner voices close, the outer ones far, as the JP-8000
/// spaces its seven saws) so the beat rates don't form an even ladder, and
/// each note nudges its voices by up to a fifth of an even step so the
/// beating never repeats exactly.
fn uniCents(self: *const FyRawMachine, v: usize) f64 {
    const n = self.voice_uni_n[v];
    if (n <= 1) return 0;
    const det: f64 = self.uni_detune;
    if (self.uni_wide) {
        const place = machine.Unison.placement(self.voice_uni_k[v], n, 0, 1, true, false);
        return 0.5 * det * place.pitch;
    }
    const p = uniPos(self.voice_uni_k[v], n);
    const bent = std.math.copysign(std.math.pow(f64, @abs(p), 1.5), p);
    return 0.5 * det * bent + 0.2 * @as(f64, self.voice_jit[v]) * det / @as(f64, @floatFromInt(n - 1));
}

fn voiceHz(self: *const FyRawMachine, v: usize, pitch: f32) f64 {
    if (self.voice_uni_n[v] <= 1) return midiToHz(pitch);
    return midiToHz(pitch) * @exp2(uniCents(self, v) / 1200.0);
}

/// Left and right gain of voice `v`: the centre voice (or two) at 1, the
/// sides at BLEND, the group's power at one voice's; outer pairs panned
/// across SPREAD, alternating sides from one pair to the next so pitch
/// and place don't line up. Equal power, 1/1 in the middle.
///
/// WALL changes two things, after measuring a Virus TI's unison: the stack
/// is not held at one voice's power but grows as n^0.42 in amplitude
/// (+4 dB at 3 voices, +6 at 5, +7.6 at 8; the hardware reads +3.8, +6.4,
/// +6.9), and the voices pan in pitch order, the lowest hard left and the
/// highest hard right at full SPREAD, so each channel beats at its own rate.
fn voiceGains(self: *const FyRawMachine, v: usize) [2]f64 {
    const n: usize = self.voice_uni_n[v];
    if (n <= 1) return .{ 1, 1 };
    const k: usize = self.voice_uni_k[v];
    const pos = machine.Unison.placement(k, n, self.uni_spread, self.uni_blend, self.uni_wide, self.uni_wall);
    const pan = pos.pan;
    const g = pos.gain;
    const th = (pan + 1.0) * (std.math.pi / 4.0);
    return .{ g * std.math.sqrt2 * @cos(th), g * std.math.sqrt2 * @sin(th) };
}

/// Block start: adopt the UI's unison settings. A shrinking pool stops the
/// voices it drops; a DETUNE move retunes sounding groups through the
/// machine's note-expr word.
fn syncUnison(self: *FyRawMachine) !void {
    if (!self.canUnison()) return;
    const u = &self.unison;
    const pool: usize = u.poolSize();
    if (pool < self.pool) for (pool..self.pool) |v| {
        self.voice_gate[v] = false;
        self.voice_idle[v] = true;
        self.voice_peak[v] = 0;
    };
    self.pool = pool;
    self.uni_count = @min(u.voices(), pool);
    self.uni_spread = u.spread();
    self.uni_blend = u.blend();
    self.uni_wall = u.isWall();
    const det = u.detune();
    const wide = u.isWide();
    if (det != self.uni_detune or wide != self.uni_wide) {
        self.uni_wide = wide;
        self.uni_detune = det;
        if (self.note_expr_caller) |*caller| for (0..pool) |v| {
            if (self.voice_idle[v] or self.voice_uni_n[v] <= 1) continue;
            const e = self.voice_expr[v];
            self.kctx.pitch = e[0];
            self.kctx.hz = voiceHz(self, v, @floatCast(e[0]));
            self.kctx.pressure = e[1];
            self.kctx.slide = e[2];
            self.kctx.gain = e[3];
            _ = try caller.callRealtime(1, &self.entryArgs(v));
        };
    }
    var grouped = self.uni_count > 1;
    for (0..pool) |v| {
        if (!self.voice_idle[v] and self.voice_uni_n[v] > 1) grouped = true;
    }
    self.uni_panned = grouped;
}

/// (Re)start voice `v` as place k of an n-voice group playing `ev`.
fn startVoice(self: *FyRawMachine, v: usize, k: usize, n: usize, ev: machine.NoteEvent) !void {
    self.voice_age[v] = self.age_counter;
    self.voice_on_clock[v] = self.event_clock;
    self.voice_pitch[v] = ev.pitch;
    self.voice_note_id[v] = ev.note_id;
    self.voice_gate[v] = true;
    self.voice_idle[v] = false;
    self.voice_peak[v] = 0;
    self.shared_awake = self.shared_caller != null;
    self.voice_ctl_left[v] = 0; // control runs before the note's first sample
    self.voice_uni_k[v] = @intCast(k);
    self.voice_uni_n[v] = @intCast(n);
    self.voice_jit[v] = if (n > 1) @floatCast(uniRand(self) * 2 - 1) else 0;
    self.voice_expr[v] = .{ ev.pitch, 0.5, 0, 1 };
    self.kctx.uni = uniPos(k, n);
    self.kctx.phase = if (n > 1) uniRand(self) else 0;
    // note-pitch machines (drums) address slots by raw MIDI pitch.
    const note_arg = if (self.desc.note_pitch) @as(f64, ev.pitch) else voiceHz(self, v, ev.pitch);
    self.kctx.pitch = ev.pitch;
    try callNoteOn(self, v, note_arg, ev.velocity);
    self.kctx.uni = 0;
    self.kctx.phase = 0;
}

fn noteOnEvent(self: *FyRawMachine, ev: machine.NoteEvent) !void {
    const mono = isMonoMelodic(self);
    if (mono) {
        monoForget(self, ev);
        if (self.mono_held_n == self.mono_held.len) {
            std.mem.copyForwards(f32, self.mono_held[0 .. self.mono_held.len - 1], self.mono_held[1..]);
            std.mem.copyForwards(i32, self.mono_held_id[0 .. self.mono_held_id.len - 1], self.mono_held_id[1..]);
            self.mono_held_n -= 1;
        }
        self.mono_held[self.mono_held_n] = ev.pitch;
        self.mono_held_id[self.mono_held_n] = ev.note_id;
        self.mono_held_n += 1;
    }
    if (!mono) if (polyLegatoVoice(self, ev)) |v| return legatoOnto(self, v, ev);
    // Legato: a note arriving while the voice is still held (mono slide).
    self.kctx.legato = if (mono and self.voice_gate[0]) 1 else 0;
    // The note's voices: a mono group is always the first regions.
    const n = self.uni_count;
    var group: [MAX_REGIONS]usize = undefined;
    var taken: [MAX_REGIONS]bool = @splat(false);
    for (0..n) |k| {
        group[k] = if (mono) k else allocVoice(self, &taken);
        taken[group[k]] = true;
    }
    self.age_counter += 1;
    for (group[0..n], 0..) |v, k| try startVoice(self, v, k, n, ev);
    self.kctx.legato = 0;
}

/// The shortest gap between a held note and one that plays legato from it:
/// notes closer together are a chord or a strum.
const LEGATO_GAP_S = 0.03;

/// Poly legato (manifest `legato-span!`): the voice a note takes over when
/// it starts while exactly one note is held, within the span of it, and
/// LEGATO_GAP_S or more after it. A string: the finger hammers on or pulls
/// off on the string that is ringing instead of plucking another. Null
/// when the note gets a voice of its own.
fn polyLegatoVoice(self: *const FyRawMachine, ev: machine.NoteEvent) ?usize {
    if (self.desc.legato_span <= 0 or self.uni_count != 1 or self.desc.note_pitch) return null;
    var held: ?usize = null;
    for (0..self.regionCount()) |v| if (self.voice_gate[v]) {
        if (held != null) return null;
        held = v;
    };
    const h = held orelse return null;
    const d = @abs(ev.pitch - self.voice_pitch[h]);
    if (d == 0 or d > self.desc.legato_span) return null;
    const gap: f64 = @floatFromInt(self.event_clock -| self.voice_on_clock[h]);
    if (gap < LEGATO_GAP_S * self.synced_sr) return null;
    return h;
}

/// Voice `v` plays `ev` legato: the note-on runs with ctx.legato = 1 and
/// the voice now answers to the new note, so the old note's note-off
/// passes it by.
fn legatoOnto(self: *FyRawMachine, v: usize, ev: machine.NoteEvent) !void {
    self.voice_pitch[v] = ev.pitch;
    self.voice_note_id[v] = ev.note_id;
    self.voice_on_clock[v] = self.event_clock;
    self.voice_expr[v] = .{ ev.pitch, 0.5, 0, 1 };
    self.kctx.legato = 1;
    self.kctx.pitch = ev.pitch;
    try callNoteOn(self, v, voiceHz(self, v, ev.pitch), ev.velocity);
    self.kctx.legato = 0;
}

// A note-off releases the newest gated voice playing its note (sameNote:
// by id, or by pitch for held keys) and its unison group. Mono machines
// fall back to the newest note still held, else release every voice.
fn noteOffEvent(self: *FyRawMachine, ev: machine.NoteEvent) !void {
    const n = self.regionCount();
    if (isMonoMelodic(self)) {
        monoForget(self, ev);
        // Releasing a note that isn't sounding just forgets it.
        if (!self.voice_gate[0] or !sameNote(self.voice_pitch[0], self.voice_note_id[0], ev)) return;
        if (self.mono_held_n > 0) {
            // Fall back to the newest held note, legato.
            const back = self.mono_held[self.mono_held_n - 1];
            const back_id = self.mono_held_id[self.mono_held_n - 1];
            self.kctx.legato = 1;
            self.kctx.pitch = back;
            for (0..self.uni_count) |v| {
                self.voice_pitch[v] = back;
                self.voice_note_id[v] = back_id;
                self.voice_expr[v] = .{ back, 0.5, 0, 1 };
                self.kctx.uni = uniPos(self.voice_uni_k[v], self.voice_uni_n[v]);
                try callNoteOn(self, v, voiceHz(self, v, back), self.kctx.vel);
            }
            self.kctx.uni = 0;
            self.kctx.legato = 0;
            return;
        }
        for (0..n) |v| if (self.voice_gate[v]) {
            self.voice_gate[v] = false;
            try callNoteOff(self, v);
        };
        return;
    }
    if (n == 1) {
        self.voice_gate[0] = false;
        try callNoteOff(self, 0);
        return;
    }
    var found: ?usize = null;
    var newest: u64 = 0;
    for (0..n) |v| {
        if (!self.voice_gate[v]) continue;
        if (!sameNote(self.voice_pitch[v], self.voice_note_id[v], ev)) continue;
        if (self.voice_age[v] >= newest) {
            newest = self.voice_age[v];
            found = v;
        }
    }
    if (found) |f| for (0..n) |v| {
        if (!self.voice_gate[v] or self.voice_age[v] != self.voice_age[f]) continue;
        if (!sameNote(self.voice_pitch[v], self.voice_note_id[v], ev)) continue;
        self.voice_gate[v] = false;
        try callNoteOff(self, v);
    };
}

/// Per-note expression (docs/22 §Note expression): retune the voice that
/// plays `ev.note_id` to `ev.pitch` through the machine's `note-expr`
/// word, each unison voice keeping its detune. Machines without one
/// ignore it.
fn noteExprEvent(self: *FyRawMachine, ev: machine.NoteEvent) !void {
    const caller = if (self.note_expr_caller) |*c_| c_ else return;
    if (ev.note_id < 0 or self.desc.note_pitch) return;
    for (0..self.regionCount()) |v| {
        if (self.voice_note_id[v] != ev.note_id) continue;
        self.kctx.pitch = ev.pitch;
        self.kctx.hz = voiceHz(self, v, ev.pitch);
        self.kctx.pressure = ev.pressure;
        self.kctx.slide = ev.slide;
        self.kctx.gain = std.math.pow(f64, 10, @as(f64, ev.value) / 20);
        self.voice_expr[v] = .{ ev.pitch, self.kctx.pressure, self.kctx.slide, self.kctx.gain };
        _ = try caller.callRealtime(1, &self.entryArgs(v));
    }
}

fn callNoteOn(self: *FyRawMachine, voice: usize, hz: f64, velocity: f64) !void {
    const caller = if (self.note_on_caller) |*c_| c_ else return;
    self.kctx.hz = hz;
    self.kctx.vel = velocity;
    _ = try caller.callRealtime(1, &self.entryArgs(voice));
}

fn callNoteOff(self: *FyRawMachine, voice: usize) !void {
    const caller = if (self.note_off_caller) |*c_| c_ else return;
    _ = try caller.callRealtime(1, &self.entryArgs(voice));
}

/// The render word for this block (effects and voices): the lite one when the machine declares
/// it and its selector param is exactly 0 (block-prepare has run, so a
/// derived selector is current; knob glides snap to their target, so a
/// knob turned to 0 gets there).
fn effectCaller(self: *FyRawMachine) !*RawCaller {
    if (self.render_lite_caller) |*lite| {
        const sel: *align(1) const f64 = @ptrCast(&self.params_buf[self.desc.render_lite_sel]);
        if (sel.* == 0) return lite;
    }
    return if (self.render_caller) |*c_| c_ else error.UnknownWord;
}

/// effectCaller's lane-mode twin, null when that word has none.
fn effectLanesCaller(self: *FyRawMachine) ?*RawCaller {
    if (self.render_lite_caller != null) {
        const sel: *align(1) const f64 = @ptrCast(&self.params_buf[self.desc.render_lite_sel]);
        if (sel.* == 0) return if (self.render_lite_lanes_caller) |*c_| c_ else null;
    }
    return if (self.render_lanes_caller) |*c_| c_ else null;
}

fn renderEffectBlock(self: *FyRawMachine, ctx: *const machine.MachineCtx, l: []f32, r: []f32) !void {
    const caller = try effectCaller(self);
    const in_l, const in_r = inputChannels(ctx);
    const key = keyChannels(ctx);
    const io = self.io[0..l.len];
    for (io, 0..) |*f, i| {
        f.in_l = if (in_l) |p| p[i] else 0;
        f.in_r = if (in_r) |p| p[i] else f.in_l;
        // A sidechain key drives the detector instead of the input.
        f.sc_l = if (key) |kp| kp[0][i] else f.in_l;
        f.sc_r = if (key) |kp| kp[1][i] else f.in_r;
        f.det = @max(@abs(f.sc_l), @abs(f.sc_r));
    }
    if (self.conv_audio) |cv| for (io) |*f| {
        f.cv_l, f.cv_r = cv.process(f.in_l, f.in_r);
    };
    if (self.desc.stereo) {
        // True stereo: one pass sees both inputs and writes both outputs.
        const e = self.entryArgs(0);
        const args = [_]Fy.Dsp2RawArg{ .{ .ptr = @intFromPtr(&io[0]) }, e[0], e[1], e[2] };
        _ = try caller.callRealtime(l.len, &args);
        if (self.tail_trace) |*trace| {
            if (trace.remaining > 0) {
                trace.push(&self.scope_buf, io, self.readParamF64(trace.mix_offset), ctx.tempo_bpm / (60 * ctx.sample_rate));
                trace.remaining -|= io.len;
                if (trace.remaining == 0) trace.clear(&self.scope_buf);
            }
        }
        for (l, r, io) |*dl, *dr, f| {
            dl.* = @floatCast(f.out_l);
            dr.* = @floatCast(f.out_r);
        }
        return;
    }
    // Both channels at once, one per NEON lane: the right's frames are the
    // left's with the inputs swapped, as the second scalar pass sees them.
    if (neon_lanes) if (effectLanesCaller(self)) |lanes| {
        const io_r = self.io_r[0..l.len];
        for (io_r, io) |*fr, f| {
            fr.* = f;
            std.mem.swap(f64, &fr.in_l, &fr.in_r);
        }
        self.kctx.chan = 0;
        self.kctx_r = self.kctx;
        self.kctx_r.chan = 1;
        const args = [_]Fy.Dsp2RawArg{
            .{ .ptr = @intFromPtr(&io[0]) },     .{ .ptr = @intFromPtr(&io_r[0]) },
            .{ .ptr = @intFromPtr(&self.kctx) }, .{ .ptr = @intFromPtr(&self.kctx_r) },
            .{ .ptr = self.statePtrCh(0) },      .{ .ptr = self.statePtrCh(1) },
            .{ .ptr = self.paramsPtr() },
        };
        _ = try lanes.callRealtime(l.len, &args);
        for (l, io) |*d, f| d.* = @floatCast(f.out_l);
        for (r, io_r) |*d, f| d.* = @floatCast(f.out_l);
        return;
    };
    // Dual-mono lanes: each channel pass sees its input in in_l and writes
    // out_l, against its own state region (ctx.chan = channel).
    const outs = [2][]f32{ l, r };
    for (outs, 0..) |dst, ch| {
        if (ch == 1) for (io) |*f| std.mem.swap(f64, &f.in_l, &f.in_r);
        const e = self.entryArgs(ch);
        const args = [_]Fy.Dsp2RawArg{ .{ .ptr = @intFromPtr(&io[0]) }, e[0], e[1], e[2] };
        _ = try caller.callRealtime(l.len, &args);
        for (dst, io) |*d, f| d.* = @floatCast(f.out_l); // no clamp (D5)
    }
}

/// The sidechain key pair (ports 2 and 3), when the host sent one.
fn keyChannels(ctx: *const machine.MachineCtx) ?[2][*]const f32 {
    if (ctx.audio_in_count >= 4) if (ctx.audio_in) |ports| return .{ ports[2], ports[3] };
    return null;
}

fn inputChannels(ctx: *const machine.MachineCtx) struct { ?[*]const f32, ?[*]const f32 } {
    if (ctx.audio_in_count >= 2) {
        if (ctx.audio_in) |ports| return .{ ports[0], ports[1] };
    }
    return .{ null, null };
}

fn resetImpl(state: *anyopaque) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.tail_trace) |*trace| trace.clear(&self.scope_buf);
    defer self.publishDisplay();
    self.adoptAssets();
    self.adoptZoneEdits();
    self.adoptControls();
    for (0..self.regionCount()) |reg| {
        @memset(self.stateRegion(reg), 0);
    }
    @memset(self.shared_mem, 0);
    if (self.conv_audio) |cv| cv.reset();
    self.shared_awake = false;
    self.shared_peak = 0;
    self.gated_awake = @splat(false);
    self.gated_peak = @splat(0);
    @memset(self.voice_gate[0..], false);
    @memset(self.voice_pitch[0..], -1);
    @memset(self.voice_note_id[0..], -1);
    @memset(self.voice_idle[0..], true);
    self.mono_held_n = 0;
    @memset(self.params_buf[0..self.desc.params_size], 0);
    for (self.buffer_mem[0..self.desc.buffer_count]) |rings| {
        for (rings) |mem| @memset(mem, 0);
    }
    self.injectBuffers();
    self.injectAssets(); // params were memset; restore the asset pointers
    self.failed = false;
    self.syncRawParams(self.synced_sr, self.synced_tempo);
}

fn deinitImpl(state: *anyopaque, alloc: std.mem.Allocator) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    if (self.display_telemetry.load(.monotonic)) |t| {
        alloc.free(t.graphic_storage);
        alloc.destroy(t);
    }
    self.freeBuffersUpTo(alloc, self.desc.buffer_count);
    if (self.big_state.len > 0) alloc.free(self.big_state);
    if (self.shared_mem.len > 0) alloc.free(self.shared_mem);
    self.freeAssets(alloc);
    // derive-data is libc-malloc'd by fy's `alloc`; fy doesn't track it.
    if (self.desc.derive_data != 0) std.c.free(@ptrFromInt(self.desc.derive_data));
    releaseHost(alloc, self.host, self.host_source);
    alloc.destroy(self);
}

// Generic machine panel body on the new UI core (docs/06, docs/15): packed
// module strips laid out from the descriptor. The bay draws the title bar
// (host_titlebar = true), so `rect` is the body below it. The whole panel
// uses one knob size tier: the largest at which every strip fits.
fn drawPanelImpl(state: *anyopaque, ui: *Ui, rect: Rect) void {
    const self: *FyRawMachine = @ptrCast(@alignCast(state));
    self.requestDisplay();
    self.asset_retired.collect(self, FyRawMachine.disposeAsset);
    self.readZoneMeters();
    defer self.publishZoneEdits();
    if (rect.empty()) return;
    ui.pushId(self);
    defer ui.popId();
    if (self.desc.control_count == 0) {
        drawFixtureInfo(self, ui, rect);
        return;
    }
    if (self.wt_editing) |ai| {
        drawTableEditor(self, ui, rect, ai);
        return;
    }
    const tier = chooseTier(self, ui, rect);
    @memcpy(self.mod_prev[0..self.mod_target_n], self.mod_targets[0..self.mod_target_n]);
    self.mod_prev_n = self.mod_target_n;
    self.mod_target_n = 0;
    self.mod_hot = self.mod_hot_next;
    self.mod_hot_next = 0;
    _ = walkPanel(self, ui, rect, .{ .draw = tier });
    modDragTick(self, ui);
    autoMenuTick(self);
    // a stored rate moved: re-filter once the knob is let go
    if (ui.active == 0) self.refreshAntialias();
}

fn drawFixtureInfo(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    var body = ui.plate(r, .{}).insetXY(4, 2);
    const mode_text: []const u8 = switch (self.desc.mode) {
        .voice_sample => "RAW VOICE/SAMPLE",
        .effect_block => "RAW EFFECT/BLOCK",
    };
    _ = ui.engraved(&ui.fonts.legend, body.x, body.cutTop(14).y, mode_text, ui_style.text_dim);
    const name = self.desc.nameSlice();
    const detail: []const u8 = if (std.mem.eql(u8, name, "raw-osc"))
        "saw osc  note in"
    else if (std.mem.eql(u8, name, "raw-sat"))
        "rational tanh  drive 1.35"
    else if (std.mem.eql(u8, name, "raw-silence"))
        "zero output"
    else
        "dsp fixture";
    _ = ui.text(&ui.fonts.body, body.x, body.cutTop(18).y, detail, ui_style.text);
    ui_ctl.display(ui, body.cutTop(ui_ctl.displayHeight(false)).takeLeft(@min(body.w, 160)), if (self.display().failed) "FAILED" else "LIVE", .{ .color = if (self.display().failed) ui_style.rec else ui_style.vfd });
}

const StripView = struct {
    title: []const u8,
    module: []const u8,
    cols: usize,
};

// Strips come from descriptor `strip` declarations if present, else are
// derived as one column per distinct module in control order.
fn collectStrips(self: *FyRawMachine, out: *[MAX_STRIPS]StripView) usize {
    if (self.desc.strip_count > 0) {
        for (self.desc.strips[0..self.desc.strip_count], 0..) |*s, i| {
            out[i] = .{ .title = s.moduleSlice(), .module = s.moduleSlice(), .cols = s.cols };
        }
        return self.desc.strip_count;
    }
    var n: usize = 0;
    for (self.desc.controls[0..self.desc.control_count]) |*ctl| {
        const m = ctl.moduleSlice();
        var found = false;
        for (out[0..n]) |ex| {
            if (std.mem.eql(u8, ex.module, m)) {
                found = true;
                break;
            }
        }
        if (!found and n < MAX_STRIPS) {
            out[n] = .{ .title = m, .module = m, .cols = 1 };
            n += 1;
        }
    }
    return n;
}

fn stripViewAt(self: *const FyRawMachine, idx: usize) StripView {
    const s = &self.desc.strips[idx];
    return .{ .title = s.moduleSlice(), .module = s.moduleSlice(), .cols = s.cols };
}

fn controlNormByLabel(self: *const FyRawMachine, module: []const u8, label: []const u8) ?f32 {
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (std.mem.eql(u8, ctl.moduleSlice(), module) and
            std.mem.eql(u8, ctl.label[0..ctl.label_len], label))
            return self.shownNorm(i);
    }
    return null;
}

// Capacitor charge/discharge easing toward a target: fast then slow, used for
// every ADSR segment (matches the cap-discharge envelope). shape(0)=0, shape(1)=1.
fn capShape(t: f32) f32 {
    const k: f32 = 4.0;
    return (1.0 - @exp(-k * t)) / (1.0 - @exp(-k));
}

// ── Layout: one walk for fitting and drawing ─────────────────────────

const PanelPass = union(enum) {
    /// Check whether every strip fits at this tier; draws nothing.
    fit: ui_ctl.Size,
    draw: ui_ctl.Size,

    fn tier(p: PanelPass) ui_ctl.Size {
        return switch (p) {
            inline else => |t| t,
        };
    }
};

const TAB_BAR_H: i32 = 20;
const STRIP_HEAD: i32 = 14; // legend line + 2px, see ui_ctl.strip
const STRIP_PAD: i32 = 4; // between the strip title and its controls
const ROW_GAP: i32 = 4; // between rows of a strip's controls

/// Largest tier at which every strip's control grid fits its rect.
fn chooseTier(self: *FyRawMachine, ui: *Ui, body: Rect) ui_ctl.Size {
    for ([_]ui_ctl.Size{ .l, .m, .s }) |t| {
        if (walkPanel(self, ui, body, .{ .fit = t })) return t;
    }
    return .s;
}

/// Pages → tab bar + that page's rows; a row tree → rows; else strips side
/// by side. Returns false (fit pass) as soon as a strip doesn't fit.
fn walkPanel(self: *FyRawMachine, ui: *Ui, body: Rect, pass: PanelPass) bool {
    var area = body;
    if (self.desc.page_count > 0) {
        if (self.ui_tab >= self.desc.page_count) self.ui_tab = 0;
        const bar = area.cutTop(TAB_BAR_H);
        if (pass == .draw) drawTabBar(self, ui, bar);
        const pg = &self.desc.pages[self.ui_tab];
        return walkRows(self, ui, pg.rows[0..pg.row_count], area, pass);
    }
    if (self.desc.row_count > 0) return walkRows(self, ui, self.desc.rows[0..self.desc.row_count], area, pass);

    // No row tree: strips side by side, natural widths plus an equal share
    // of the slack.
    var strips: [MAX_STRIPS]StripView = undefined;
    const n = collectStrips(self, &strips);
    const tier = pass.tier();
    var sum_w: i32 = 0;
    for (strips[0..n]) |sv| {
        const nat = stripNatural(self, ui, sv, tier);
        sum_w += nat[0];
        if (pass == .fit and nat[1] > area.h) return false;
    }
    if (pass == .fit) return sum_w <= area.w;
    var used: i32 = 0;
    for (strips[0..n], 0..) |sv, i| {
        const w = portion(area.w, sum_w, stripNatural(self, ui, sv, tier)[0], 1, @floatFromInt(n), i + 1 == n, used);
        _ = walkStrip(self, ui, Rect.xywh(area.x + used, area.y, w, area.h), sv, pass);
        used += w;
    }
    return true;
}

// Natural-size box layout (docs/15 §Tiers and natural size): every row,
// cell and stacked item first gets its natural size at the tier; only the
// space beyond that is shared out by weight. A tier fits when the natural
// sizes fit the body.

/// Displays have no intrinsic size; they take weight-shared space above a
/// floor that keeps a curve readable.
const DISPLAY_MIN = [2]i32{ 40, 32 };
/// An operator graph needs room for its widest and tallest algorithm.
const ALGO_MIN = [2]i32{ 112, 96 };
/// A graphic EQ's analyser needs height for both its scales.
const GRAPHIC_MIN = [2]i32{ 128, 72 };
/// A wavetable's frames in depth beside the played cycle.
const WAVETABLE_MIN = [2]i32{ 200, 84 };
/// The dock: one row of source chips.
const DOCK_MIN = [2]i32{ 120, 24 };

fn stripNatural(self: *const FyRawMachine, ui: *const Ui, view: StripView, tier: ui_ctl.Size) [2]i32 {
    const t = stripTable(self, ui, view, tier);
    if (t.rows == 0) return .{ 0, STRIP_HEAD + 3 };
    // Plate: right/bottom seam + 1px bevel all round, then the header.
    return .{ t.width() + 3, t.height() + 3 + STRIP_HEAD + STRIP_PAD };
}

fn itemNatural(self: *const FyRawMachine, ui: *const Ui, it: machine_desc.LayoutItem, tier: ui_ctl.Size) [2]i32 {
    if (!it.is_display) return stripNatural(self, ui, stripViewAt(self, it.index), tier);
    return switch (self.desc.displays[it.index].kind) {
        .algo => ALGO_MIN,
        .graphic => GRAPHIC_MIN,
        .wavetable => WAVETABLE_MIN,
        .dock => DOCK_MIN,
        .matrix => MATRIX_MIN,
        .chorus, .sideband => .{ 180, 32 },
        .tuning => .{ 200, 72 },
        .sweep => .{ 200, 60 },
        .heads => .{ 360, 52 },
        .tape => .{ 304, 44 },
        .kit => .{ 456, 48 },
        .rc_env, .jp_env, .cb_env => .{ 152, 52 },
        .drums => .{ 420, 50 },
        .amp => .{ 420, 84 },
        .stereo_scope => .{ 220, 100 },
        .pitch => .{ 184, 60 },
        .rotor => .{ 200, 68 },
        .taps => .{ 188, 64 },
        .decay => .{ 208, 112 },
        else => DISPLAY_MIN,
    };
}

/// A cell stacks its items: width = widest, height = sum.
fn cellNatural(self: *const FyRawMachine, ui: *const Ui, cc: *const machine_desc.LayoutCell, tier: ui_ctl.Size) [2]i32 {
    var n = [2]i32{ 0, 0 };
    for (cc.items[0..cc.item_count]) |it| {
        const s = itemNatural(self, ui, it, tier);
        n[0] = @max(n[0], s[0]);
        n[1] += s[1];
    }
    return n;
}

/// A row places cells side by side: width = sum, height = tallest.
fn rowNatural(self: *const FyRawMachine, ui: *const Ui, r: *const machine_desc.LayoutRow, tier: ui_ctl.Size) [2]i32 {
    var n = [2]i32{ 0, 0 };
    for (r.cells[0..r.cell_count]) |*cc| {
        const s = cellNatural(self, ui, cc, tier);
        n[0] += s[0];
        n[1] = @max(n[1], s[1]);
    }
    return n;
}

/// Size of part `i` along one axis: its natural size plus a weighted share
/// of the slack; the last part takes the remainder so the parts tile.
fn portion(total: i32, sum_nat: i32, nat: i32, w: f32, sum_w: f32, last: bool, used: i32) i32 {
    if (last) return @max(0, total - used);
    const slack = @max(0, total - sum_nat);
    const extra: i32 = if (sum_w > 0) @intFromFloat(@floor(@as(f32, @floatFromInt(slack)) * w / sum_w)) else 0;
    return nat + extra;
}

fn walkRows(self: *FyRawMachine, ui: *Ui, rows: []const machine_desc.LayoutRow, body: Rect, pass: PanelPass) bool {
    const tier = pass.tier();
    var sum_h: i32 = 0;
    var sum_rw: f32 = 0;
    for (rows) |*r| {
        const n = rowNatural(self, ui, r, tier);
        if (pass == .fit and n[0] > body.w) return false;
        sum_h += n[1];
        sum_rw += r.weight;
    }
    if (pass == .fit) return sum_h <= body.h;

    var used_h: i32 = 0;
    for (rows, 0..) |*r, ri| {
        const rh = portion(body.h, sum_h, rowNatural(self, ui, r, tier)[1], r.weight, sum_rw, ri + 1 == rows.len, used_h);
        const row = Rect.xywh(body.x, body.y + used_h, body.w, rh);
        used_h += rh;

        var sum_w: i32 = 0;
        var sum_cw: f32 = 0;
        for (r.cells[0..r.cell_count]) |*cc| {
            sum_w += cellNatural(self, ui, cc, tier)[0];
            sum_cw += cc.weight;
        }
        var used_w: i32 = 0;
        for (r.cells[0..r.cell_count], 0..) |*cc, ci| {
            const cw = portion(row.w, sum_w, cellNatural(self, ui, cc, tier)[0], cc.weight, sum_cw, ci + 1 == r.cell_count, used_w);
            const col = Rect.xywh(row.x + used_w, row.y, cw, row.h);
            used_w += cw;

            var sum_ih: i32 = 0;
            var sum_iw: f32 = 0;
            for (cc.items[0..cc.item_count]) |it| {
                sum_ih += itemNatural(self, ui, it, tier)[1];
                sum_iw += it.weight;
            }
            var used_s: i32 = 0;
            for (cc.items[0..cc.item_count], 0..) |it, ii| {
                const sh = portion(col.h, sum_ih, itemNatural(self, ui, it, tier)[1], it.weight, sum_iw, ii + 1 == cc.item_count, used_s);
                const item = Rect.xywh(col.x, col.y + used_s, col.w, sh);
                used_s += sh;
                if (it.is_display) {
                    drawDisplay(self, ui, item, &self.desc.displays[it.index]);
                } else _ = walkStrip(self, ui, item, stripViewAt(self, it.index), pass);
            }
        }
    }
    return true;
}

fn walkStrip(self: *FyRawMachine, ui: *Ui, r: Rect, view: StripView, pass: PanelPass) bool {
    // Fitting is decided on natural sizes (walkRows / walkPanel); here we
    // only draw.
    if (pass == .draw) drawStrip(self, ui, r, view, pass.draw);
    return true;
}

fn drawTabBar(self: *FyRawMachine, ui: *Ui, bar: Rect) void {
    const n = @min(self.desc.page_count, 16);
    var names: [16][]const u8 = undefined;
    for (self.desc.pages[0..n], 0..) |*pg, i| names[i] = std.mem.span(pg.nameZ());
    var tab: u8 = @intCast(self.ui_tab);
    if (ui_ctl.segmentedFlush(ui, bar, "tabs", &tab, names[0..n])) self.ui_tab = tab;
}

fn drawStrip(self: *FyRawMachine, ui: *Ui, r: Rect, view: StripView, tier: ui_ctl.Size) void {
    const body = ui_ctl.strip(ui, r, view.title);
    const t = stripTable(self, ui, view, tier);
    if (t.rows == 0 or body.empty()) return;
    ui.clip(body);
    defer ui.unclip();
    var grid = body;
    _ = grid.cutTop(STRIP_PAD);
    // Horizontal slack is shared evenly between columns; rows stack from
    // the top at their natural pitch, so rows of equal height line up
    // across strips. A control keeps its natural size, centred across its
    // column and at the top of its row. Below the smallest tier the strip
    // clips instead of overlapping controls (docs/06 §Sizing).
    const cols: i32 = @intCast(t.cols);
    const slack_w = @max(0, grid.w - t.width());
    var col_x: [MAX_CONTROLS + 1]i32 = undefined;
    col_x[0] = grid.x;
    for (0..t.cols) |ci| {
        const k: i32 = @intCast(ci);
        col_x[ci + 1] = col_x[ci] + t.col_w[ci] + @divFloor(slack_w * (k + 1), cols) - @divFloor(slack_w * k, cols);
    }
    var row_y: [MAX_CONTROLS + 1]i32 = undefined;
    row_y[0] = grid.y;
    for (0..t.rows) |ri| row_y[ri + 1] = row_y[ri] + t.row_h[ri] + ROW_GAP;
    var spans: usize = 0;
    var local_i: usize = 0;
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, gi| {
        if (!std.mem.eql(u8, ctl.moduleSlice(), view.module)) continue;
        const pos = t.slot(ctl.span_rows, &spans, &local_i);
        const nat = controlCell(ui, ctl, tier);
        const cell_w = col_x[pos.col + 1] - col_x[pos.col];
        drawAutomatable(self, ui, Rect.xywh(col_x[pos.col] + @divFloor(cell_w - nat[0], 2), row_y[pos.row], nat[0], nat[1]), gi, ctl, tier);
    }
}

/// A strip's controls as a table: `cols` per row, each column as wide as
/// its widest control and each row as tall as its tallest, at the tier's
/// natural sizes.
const StripTable = struct {
    col_w: [MAX_CONTROLS]i32 = @splat(0),
    row_h: [MAX_CONTROLS]i32 = @splat(0),
    cols: usize = 0,
    rows: usize = 0,
    /// Leading columns taken whole by `span-rows` controls; the grid of
    /// the others is `cols - spans` wide, beside them.
    spans: usize = 0,

    fn width(t: *const StripTable) i32 {
        var w: i32 = 0;
        for (t.col_w[0..t.cols]) |cw| w += cw;
        return w;
    }

    fn height(t: *const StripTable) i32 {
        var h: i32 = 0;
        for (t.row_h[0..t.rows]) |rh| h += rh;
        return h + ROW_GAP * @as(i32, @intCast(t.rows -| 1));
    }

    /// The next control's column and row: spanning ones take the leading
    /// columns in order, the rest fill the grid row by row.
    fn slot(t: *const StripTable, span: bool, spans: *usize, grid_i: *usize) struct { col: usize, row: usize } {
        if (span) {
            spans.* += 1;
            return .{ .col = spans.* - 1, .row = 0 };
        }
        const gcols = @max(t.cols - t.spans, 1);
        const i = grid_i.*;
        grid_i.* += 1;
        return .{ .col = t.spans + i % gcols, .row = i / gcols };
    }
};

fn stripTable(self: *const FyRawMachine, ui: *const Ui, view: StripView, tier: ui_ctl.Size) StripTable {
    var t = StripTable{};
    var spans: usize = 0;
    var n: usize = 0;
    for (self.desc.controls[0..self.desc.control_count]) |*ctl| {
        if (!std.mem.eql(u8, ctl.moduleSlice(), view.module)) continue;
        if (ctl.span_rows) spans += 1 else n += 1;
    }
    if (spans + n == 0) return t;
    const gcols: usize = @max(@max(view.cols, 1) -| spans, 1);
    t.spans = spans;
    t.cols = spans + @min(n, gcols);
    t.rows = @max((n + gcols - 1) / gcols, 1);
    var span_h: i32 = 0;
    var si: usize = 0;
    var gi: usize = 0;
    for (self.desc.controls[0..self.desc.control_count]) |*ctl| {
        if (!std.mem.eql(u8, ctl.moduleSlice(), view.module)) continue;
        const nat = controlCell(ui, ctl, tier);
        const pos = t.slot(ctl.span_rows, &si, &gi);
        t.col_w[pos.col] = @max(t.col_w[pos.col], nat[0]);
        if (ctl.span_rows) span_h = @max(span_h, nat[1]) else t.row_h[pos.row] = @max(t.row_h[pos.row], nat[1]);
    }
    // A spanning control taller than the grid stretches its last row.
    const short = span_h - t.height();
    if (short > 0) t.row_h[t.rows - 1] += short;
    return t;
}

// Four SM-24 indices remain addressable by old files and automation.
// The front panel offers just the current three circuits. An old patch
// lights its corresponding family without changing the saved value.
fn recallPrefix(ctl: *const Control) usize {
    return if (ctl.option_count == 7 and ctl.widgetFor() == .list and std.mem.eql(u8, ctl.idSlice(), "lpf-mode")) 4 else 0;
}

fn panelOption(ctl: *const Control, raw: usize) u8 {
    const prefix = recallPrefix(ctl);
    if (raw < prefix) return switch (raw) {
        2 => 0,
        3 => 1,
        else => 2,
    };
    return @intCast(raw - prefix);
}

fn optionSlices(ctl: *const Control, buf: *[MAX_OPTS][]const u8) []const []const u8 {
    for (0..ctl.option_count) |i| buf[i] = std.mem.span(ctl.optionLabelZ(i));
    return buf[0..ctl.option_count];
}

/// Integer-range labels for a display select, "min".."max".
const IntLabels = struct {
    text: [machine_desc.MAX_DISPLAY_STEPS][6]u8 = undefined,
    slices: [machine_desc.MAX_DISPLAY_STEPS][]const u8 = undefined,

    fn fill(l: *IntLabels, ctl: *const Control) []const []const u8 {
        const lo: i64 = @intFromFloat(@round(ctl.min));
        const n = @min(intRangeCount(ctl.*), machine_desc.MAX_DISPLAY_STEPS);
        for (0..n) |i| l.slices[i] = std.fmt.bufPrint(&l.text[i], "{d}", .{lo + @as(i64, @intCast(i))}) catch "?";
        return l.slices[0..n];
    }
};

/// Natural cell of a control's widget at a tier.
fn controlCell(ui: *const Ui, ctl: *const Control, tier: ui_ctl.Size) [2]i32 {
    var ob: [MAX_OPTS][]const u8 = undefined;
    const opts = optionSlices(ctl, &ob)[recallPrefix(ctl)..];
    const label = ctl.label[0..ctl.label_len];
    return switch (ctl.widgetFor()) {
        .auto, .knob => ui_ctl.knobCell(tier, false),
        .fader => ui_ctl.faderCell(ui, tier, label),
        .lever => ui_ctl.toggleCell(ui, .{ .positions = @intCast(opts.len), .label = label, .marks = opts }),
        .slide => ui_ctl.slideCell(ui, .{ .positions = @intCast(opts.len), .label = label, .marks = opts }),
        .list => ui_ctl.listCell(ui, opts),
        .radio, .vradio => |w| ui_ctl.radioCell(ui, opts, .{ .size = tier, .label = label, .vertical = w == .vradio }),
        .button => ui_ctl.latchCell(ui, .{ .size = tier, .label = label }),
        .display => blk: {
            var il: IntLabels = .{};
            break :blk ui_ctl.displayFieldCell(ui, if (ctl.kind == .int_range) il.fill(ctl) else opts);
        },
    };
}

/// One control plus its automation state (docs/22 §Automated controls): it
/// draws the automated value, a hand change overrides the lane (held drags
/// until release, other edits until the transport starts), and the LED at
/// the end of its legend shows the state; clicking a hollow LED re-enables.
fn drawAutomatable(self: *FyRawMachine, ui: *Ui, kr: Rect, gi: usize, ctl: *const Control, tier: ui_ctl.Size) void {
    const base_before = self.controlNorm(gi);
    const was_pressed = ui.in.pressed;
    drawControl(self, ui, kr, gi, ctl, tier);
    modTarget(self, kr, gi);
    if (ui.map_mode) ui.bevel(kr.inset(1), ui_style.accent.alpha(160), ui_style.accent.alpha(160));
    if (kr.contains(ui.in.ix(), ui.in.iy())) {
        if (modDestFor(self, gi)) |m| self.mod_hot_next = m.index;
    }
    const wid = ui.id(gi);
    if (ui.active == wid) self.touch = .{ .control = @intCast(gi), .knob = self.controlNorm(gi) };
    // Right-click a control (any widget: the whole cell): the automation
    // menu, ticked in drawPanelImpl.
    if (ui.in.right_pressed and kr.contains(ui.in.ix(), ui.in.iy()) and !ui_menu.active()) {
        self.ctx_control = gi;
        ui_menu.openAt(autoMenuKey(self), ui.in.ix(), ui.in.iy());
    }
    if (self.modShown(gi) != null) {
        // A macro sets it: the lit LED marks it mapped.
        if (ui.isHot(wid) and ui.touch.time == ui.in.time) ui.touch.automated = true;
        const at = ui_ctl.autoLedPos(ui, kr, ctl.label[0..ctl.label_len]);
        _ = ui_ctl.autoLed(ui, at[0], at[1], .{ "auto", gi }, false);
        return;
    }
    if (self.ui_auto[gi] == null) return;
    // The title display's value channel says the value isn't all yours.
    if (ui.isHot(wid) and ui.touch.time == ui.in.time) ui.touch.automated = true;
    const ov = &self.auto_override[gi];
    const held = ui.active == wid;
    if (self.controlNorm(gi) != base_before) {
        ov.store(if (held and !was_pressed) 1 else 2, .monotonic);
    } else if (ov.load(.monotonic) == 1 and !held) {
        ov.store(0, .monotonic);
    }
    const overridden = ov.load(.monotonic) != 0;
    const led_at = ui_ctl.autoLedPos(ui, kr, ctl.label[0..ctl.label_len]);
    if (ui_ctl.autoLed(ui, led_at[0], led_at[1], .{ "auto", gi }, overridden)) {
        if (overridden) ov.store(0, .monotonic) else self.auto_request = .{ .control = @intCast(gi), .action = .show };
    }
}

fn autoMenuKey(self: *const FyRawMachine) u64 {
    return @as(u64, @intFromPtr(self)) ^ 0xA070_A070_0000_0001;
}

const AUTO_SHOW: u32 = 1;
const AUTO_CLEAR: u32 = 2;
const AUTO_REENABLE: u32 = 3;

/// Items past this id remove matrix slot `id - AUTO_UNMOD`.
const AUTO_UNMOD: u32 = 100;
const MENU_SLOTS = 16;

/// The per-control context menu: automation, and for a modulation
/// destination one "Remove" per slot that routes to it.
fn autoMenuTick(self: *FyRawMachine) void {
    const key = autoMenuKey(self);
    if (!ui_menu.isOpen(key)) return;
    const gi = self.ctx_control;
    const automated = self.ui_auto[gi] != null;
    const overridden = self.auto_override[gi].load(.monotonic) != 0;
    var items: [4 + MENU_SLOTS]ui_menu.Item = undefined;
    items[0] = .{ .label = "Show automation", .id = AUTO_SHOW };
    items[1] = .{ .label = "Clear automation", .id = AUTO_CLEAR, .enabled = automated };
    items[2] = .{ .label = "Re-enable automation", .id = AUTO_REENABLE, .enabled = overridden };
    var n: usize = 3;
    var labels: [MENU_SLOTS][48]u8 = undefined;
    if (modDestFor(self, gi)) |dm| {
        for (0..@min(self.desc.matrix_slots, MENU_SLOTS)) |s| {
            const src = slotOption(self, s, "src");
            if (src == 0 or slotOption(self, s, "dst") != dm.index) continue;
            if (n == 3) {
                items[n] = .{ .separator = true };
                n += 1;
            }
            const name = if (modSource(self, src)) |m| m.nameSlice() else "?";
            items[n] = .{ .label = std.fmt.bufPrint(&labels[s], "Remove {s} modulation", .{name}) catch "Remove modulation", .id = AUTO_UNMOD + @as(u32, @intCast(s)) };
            n += 1;
        }
    }
    const picked = ui_menu.pick(key, items[0..n]) orelse return;
    switch (picked) {
        AUTO_SHOW => self.auto_request = .{ .control = @intCast(gi), .action = .show },
        AUTO_CLEAR => self.auto_request = .{ .control = @intCast(gi), .action = .clear },
        AUTO_REENABLE => self.auto_override[gi].store(0, .monotonic),
        else => if (picked >= AUTO_UNMOD) clearSlot(self, picked - AUTO_UNMOD),
    }
}

/// One control in its natural rect, drawn as its widget.
fn drawControl(self: *FyRawMachine, ui: *Ui, kr: Rect, gi: usize, ctl: *const Control, tier: ui_ctl.Size) void {
    const label = ctl.label[0..ctl.label_len];
    var ob: [MAX_OPTS][]const u8 = undefined;
    const opts = optionSlices(ctl, &ob)[recallPrefix(ctl)..];
    switch (ctl.widgetFor()) {
        .auto, .knob => drawKnob(self, ui, kr, gi, ctl, tier),
        .fader => {
            var value = self.shownNorm(gi);
            var vbuf: [16:0]u8 = undefined;
            const readout = std.mem.span(formatControlValue(&vbuf, normToValue(ctl.*, value)));
            if (ui_ctl.slider(ui, kr, gi, &value, .{
                .kind = ui_ctl.faderKind(tier),
                .label = label,
                .readout = readout,
                .show_readout = false,
                .bipolar = ctl.bipolar(),
                .default = valueToNorm(ctl.*, ctl.default),
            })) self.setControlNorm(gi, value);
        },
        .button => {
            var on = switchIndex(ctl.*, self.shownNorm(gi)) == 1;
            if (ui_ctl.latch(ui, kr, gi, &on, .{ .size = tier, .label = label })) self.setControlRaw(gi, if (on) 1 else 0);
        },
        .display => {
            var il: IntLabels = .{};
            if (ctl.kind == .int_range) {
                const labels = il.fill(ctl);
                const lo: i64 = @intFromFloat(@round(ctl.min));
                const cur: i64 = @intFromFloat(intRangeValue(ctl.*, self.shownNorm(gi)));
                var idx: u8 = @intCast(std.math.clamp(cur - lo, 0, @as(i64, @intCast(labels.len - 1))));
                if (ui_ctl.displayField(ui, kr, gi, &idx, labels, label)) self.setControlRaw(gi, @floatFromInt(lo + idx));
            } else {
                var idx: u8 = @intCast(switchIndex(ctl.*, self.shownNorm(gi)));
                if (ui_ctl.displayField(ui, kr, gi, &idx, opts, label)) pickOption(self, gi, idx);
            }
        },
        .lever, .slide, .list, .radio, .vradio => |w| {
            const raw = switchIndex(ctl.*, self.shownNorm(gi));
            var idx = panelOption(ctl, raw);
            const n: u8 = @intCast(opts.len);
            const changed = switch (w) {
                .lever => ui_ctl.toggle(ui, kr, gi, &idx, .{ .positions = n, .label = label, .marks = opts }),
                .slide => ui_ctl.slide(ui, kr, gi, &idx, .{ .positions = n, .label = label, .marks = opts }),
                .list => ui_ctl.list(ui, kr, gi, &idx, opts, label),
                else => ui_ctl.radio(ui, kr, gi, &idx, opts, .{ .size = tier, .label = label, .vertical = w == .vradio }),
            };
            // Clicking the lit family also upgrades a recalled legacy patch.
            const first = recallPrefix(ctl);
            if (changed or (raw < first and ui.active == ui.id(gi) and ui.in.pressed))
                pickOption(self, gi, idx + first);
        },
    }
}

fn drawKnob(self: *FyRawMachine, ui: *Ui, kr: Rect, gi: usize, ctl: *const Control, tier: ui_ctl.Size) void {
    const label = ctl.label[0..ctl.label_len];
    switch (ctl.kind) {
        .switch_sel => {
            const n = ctl.option_count;
            if (n == 0) return;
            const idx = switchIndex(ctl.*, self.shownNorm(gi));
            var v: f32 = if (n > 1) @as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(n - 1)) else 0;
            const readout = std.mem.span(ctl.optionLabelZ(idx));
            if (ui_ctl.knob(ui, kr, gi, &v, .{ .size = tier, .variant = .stepped, .steps = @intCast(n), .label = label, .readout = readout, .show_readout = false })) {
                const ni: usize = @intFromFloat(@round(v * @as(f32, @floatFromInt(n - 1))));
                if (ni != idx) pickOption(self, gi, ni);
            }
        },
        .int_range => {
            const n_steps = @max(intRangeCount(ctl.*), 1);
            const lo: i64 = @intFromFloat(@round(ctl.min));
            const cur: i64 = @intFromFloat(intRangeValue(ctl.*, self.shownNorm(gi)));
            const idx = std.math.clamp(cur - lo, 0, @as(i64, @intCast(n_steps - 1)));
            const steps_f: f32 = @floatFromInt(@max(n_steps - 1, 1));
            var v: f32 = @as(f32, @floatFromInt(idx)) / steps_f;
            var nb: [12]u8 = undefined;
            const readout = std.fmt.bufPrint(&nb, "{d}", .{cur}) catch "?";
            // Detents only render for small counts; wide ranges are a
            // plain knob that still snaps to integers.
            const stepped = n_steps <= 24;
            if (ui_ctl.knob(ui, kr, gi, &v, .{ .size = tier, .variant = if (stepped) .stepped else .plain, .steps = @intCast(@min(n_steps, 255)), .label = label, .readout = readout, .show_readout = false })) {
                const ni: i64 = @intFromFloat(@round(v * steps_f));
                self.setControlRaw(gi, @floatFromInt(lo + ni));
            }
        },
        .direct_f64 => {
            var value = self.shownNorm(gi);
            var vbuf: [16:0]u8 = undefined;
            const readout = std.mem.span(formatControlValue(&vbuf, normToValue(ctl.*, value)));
            const ring = modRing(self, gi, ctl);
            if (ring != null) ui.animate();
            if (ui_ctl.knob(ui, kr, gi, &value, .{
                .size = tier,
                .variant = if (ctl.bipolar()) .bipolar else .plain,
                .label = label,
                .readout = readout,
                .show_readout = false,
                .default = valueToNorm(ctl.*, ctl.default),
                .mod = ring,
            })) self.setControlNorm(gi, value);
        },
    }
}

// ── Displays ─────────────────────────────────────────────────────────

/// Display pens: VFD amber-orange, OLED white, periwinkle.
const PENS = [_]ui_style.Color{ ui_style.vfd, ui_style.Color.hex(0xdcecff), ui_style.mod };

fn drawDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    switch (disp.kind) {
        .adsr => {
            const field = ui.well(r, ui_style.well);
            ui.clip(field);
            defer ui.unclip();
            var it = std.mem.splitScalar(u8, disp.sourceSlice(), ',');
            var idx: usize = 0;
            while (it.next()) |raw| : (idx += 1) {
                drawAdsrCurve(self, ui, field, std.mem.trim(u8, raw, " "), PENS[idx % PENS.len], idx);
            }
        },
        .waveform => drawWaveformDisplay(self, ui, r, disp.sourceSlice()),
        .segments => drawSegmentDisplay(self, ui, r, disp.sourceSlice()),
        .meter => drawMeterDisplay(self, ui, r, disp),
        .response => drawResponseDisplay(self, ui, r),
        .kit => drawKitDisplay(self, ui, r),
        .dynamics => drawDynamicsDisplay(self, ui, r, disp),
        .tape, .rotor, .heads, .sideband, .tuning, .sweep => drawEffectReadout(self, ui, r, disp),
        .chorus => drawChorusDisplay(self, ui, r, disp.sourceSlice()),
        .taps => drawTapsDisplay(self, ui, r, disp),
        .decay => drawDecayDisplay(self, ui, r, disp),
        .graphic => drawGraphicDisplay(self, ui, r, disp),
        .algo => drawAlgoDisplay(self, ui, r, disp),
        .eg4, .fm_env => drawEg4Display(self, ui, r, disp),
        .zones => drawZoneDisplay(self, ui, r, disp.sourceSlice()),
        .wavetable => drawWavetableDisplay(self, ui, r, disp),
        .filter => drawFilterDisplay(self, ui, r, disp),
        .lfo => drawLfoDisplay(self, ui, r, disp),
        .pitch => drawPitchDisplay(self, ui, r, disp),
        .drums => drawDrumDisplay(self, ui, r, disp),
        .env, .rc_env, .jp_env, .cb_env => drawEnvDisplay(self, ui, r, disp),
        .dock => drawDockDisplay(self, ui, r),
        .amp => {
            const pre = disp.sourceSlice();
            const mic = prefixedCtl(self, pre, "-mic") orelse return;
            const distance = prefixedCtl(self, pre, "-distance") orelse return;
            const v = self.display();
            const env = @max(self.uiStateF64(0, disp.offsets[0]), self.uiStateF64(1, disp.offsets[0]));
            const result = amp_display.draw(ui, r, &v.amp, v.sr, env, @intFromFloat(std.math.clamp(prefixedValue(self, pre, "-voice", 1), 0, 5)), @intFromFloat(std.math.clamp(prefixedValue(self, pre, "-cab", 1), 0, 5)), self.shownNorm(mic), self.shownNorm(distance));
            if (result) |values| {
                self.beginControlEdit();
                defer self.endControlEdit();
                for ([_]usize{ mic, distance }, values) |i, x| {
                    if (self.controlNorm(i) == x and self.shownNorm(i) == x) continue;
                    self.setControlNorm(i, x);
                    if (self.ui_auto[i] != null) self.auto_override[i].store(2, .monotonic);
                    self.touch = .{ .control = @intCast(i), .knob = x };
                }
            }
        },
        .stereo_scope => drawStereoScope(self, ui, r),
        .scope => drawScopeDisplay(self, ui, r),
        .matrix => drawMatrixDisplay(self, ui, r),
    }
}

// ── Modulation and the newest voice (docs/15 §Modulation) ────────────
//
// A voice machine's displays follow its newest sounding voice: the
// wavetable lights the frame it plays, the filter where its cutoff is,
// LFOs and envelopes ride a dot, and knobs a `mod-dest` names show a
// ring at the value the voice has. Sources in the dock drag onto those
// knobs, or onto a matrix slot's SRC, to route them.

const MOD_TARGETS = 48;
const SCOPE_LEN = 4096;
const NO_SLOT = std.math.maxInt(usize);

/// A place a dragged source can land: a destination knob, or a slot.
const ModTarget = struct { r: Rect, dst: usize = 0, slot: usize = NO_SLOT };

/// Audio only: select the newest sounding voice for telemetry (a unison
/// group's first). UI reads the published selection through newestVoice.
fn newestAudioVoice(self: *const FyRawMachine) ?usize {
    if (self.desc.mode != .voice_sample) return null;
    var best: ?usize = null;
    var age: u64 = 0;
    for (0..self.regionCount()) |v| {
        if (self.voice_idle[v]) continue;
        if (best == null or self.voice_age[v] > age) {
            best = v;
            age = self.voice_age[v];
        }
    }
    return best;
}

// UI view: selected voice and state are from the same completed render.
fn newestVoice(self: *const FyRawMachine) ?usize {
    return self.display().voice;
}

/// The newest voice's state f64 at `off`, null when nothing sounds.
fn liveF64(self: *const FyRawMachine, off: usize) ?f64 {
    const view = self.display();
    if (view.voice == null or off + @sizeOf(f64) > @min(MAX_STATE, self.desc.state_size)) return null;
    const p: *align(1) const f64 = @ptrCast(&view.selected_state[off]);
    return p.*;
}

fn prefixedCtl(self: *const FyRawMachine, prefix: []const u8, suffix: []const u8) ?usize {
    var buf: [64]u8 = undefined;
    const id = std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, suffix }) catch return null;
    return controlIndexById(self, id);
}

/// A switch's option index and name, by id prefix + suffix.
fn prefixedOption(self: *const FyRawMachine, prefix: []const u8, suffix: []const u8) ?struct { index: usize, label: []const u8 } {
    const i = prefixedCtl(self, prefix, suffix) orelse return null;
    const ctl = &self.desc.controls[i];
    if (ctl.kind != .switch_sel) return null;
    const idx = switchIndex(ctl.*, self.shownNorm(i));
    return .{ .index = idx, .label = std.mem.span(ctl.optionLabelZ(idx)) };
}

/// Matrix slot `s`'s control `-src`, `-dst` or `-amt`.
fn matrixCtl(self: *const FyRawMachine, s: usize, suffix: []const u8) ?usize {
    if (self.desc.matrix_len == 0) return null;
    var buf: [64]u8 = undefined;
    const id = std.fmt.bufPrint(&buf, "{s}{d}-{s}", .{ self.desc.matrixPrefix(), s + 1, suffix }) catch return null;
    return controlIndexById(self, id);
}

fn slotOption(self: *const FyRawMachine, s: usize, suffix: []const u8) usize {
    const i = matrixCtl(self, s, suffix) orelse return 0;
    return switchIndex(self.desc.controls[i], self.controlNorm(i));
}

/// Some slot routes a source to destination `dst`.
fn routedTo(self: *const FyRawMachine, dst: usize) bool {
    for (0..self.desc.matrix_slots) |s| {
        if (slotOption(self, s, "src") != 0 and slotOption(self, s, "dst") == dst) return true;
    }
    return false;
}

fn modDestFor(self: *const FyRawMachine, gi: usize) ?*const machine_desc.Mod {
    for (self.desc.mods[0..self.desc.mod_count]) |*m| {
        if (m.kind == .dest and m.control == gi) return m;
    }
    return null;
}

/// A destination knob's ring: where the newest voice has it, while
/// something routes to it or it sits off the knob.
fn modRing(self: *const FyRawMachine, gi: usize, ctl: *const Control) ?f32 {
    const m = modDestFor(self, gi) orelse return null;
    const live = liveF64(self, m.offset) orelse return null;
    const ring = std.math.clamp(valueToNorm(ctl.*, live), 0, 1);
    if (!routedTo(self, m.index) and @abs(ring - self.shownNorm(gi)) < 0.004) return null;
    return ring;
}

/// Record control `gi`'s cell as a drop target if it is a destination or
/// a slot's SRC.
fn modTarget(self: *FyRawMachine, r: Rect, gi: usize) void {
    if (self.desc.mod_count == 0 or self.mod_target_n == MOD_TARGETS) return;
    var t = ModTarget{ .r = r };
    if (modDestFor(self, gi)) |m| {
        t.dst = m.index;
    } else {
        t.slot = for (0..self.desc.matrix_slots) |s| {
            if (matrixCtl(self, s, "src") == gi) break s;
        } else return;
    }
    self.mod_targets[self.mod_target_n] = t;
    self.mod_target_n += 1;
}

/// Set slot `s` to `src` (and `dst`), giving it half the amount if it
/// had none.
fn setSlot(self: *FyRawMachine, s: usize, src: usize, dst: ?usize) void {
    if (matrixCtl(self, s, "src")) |i| if (src < self.desc.controls[i].option_count) pickOption(self, i, src);
    if (dst) |d| if (matrixCtl(self, s, "dst")) |i| if (d < self.desc.controls[i].option_count) pickOption(self, i, d);
    if (matrixCtl(self, s, "amt")) |i| {
        const ctl = self.desc.controls[i];
        if (ctl.kind == .direct_f64 and normToValue(ctl, self.controlNorm(i)) == 0) self.setControlNorm(i, valueToNorm(ctl, ctl.max * 0.5));
    }
}

/// Route `src` to a target: a slot takes the source; a destination reuses
/// the slot that already joins the two, else the first free one.
fn routeSource(self: *FyRawMachine, src: usize, t: ModTarget) void {
    const s = dropSlot(self, src, t) orelse return;
    if (t.slot != NO_SLOT) return setSlot(self, s, src, null);
    if (slotOption(self, s, "src") == src and slotOption(self, s, "dst") == t.dst) return;
    setSlot(self, s, src, t.dst);
}

/// The slot a drop of `src` on `t` fills.
fn dropSlot(self: *const FyRawMachine, src: usize, t: ModTarget) ?usize {
    if (t.slot != NO_SLOT) return t.slot;
    for (0..self.desc.matrix_slots) |s| {
        if (slotOption(self, s, "src") == src and slotOption(self, s, "dst") == t.dst) return s;
    }
    for (0..self.desc.matrix_slots) |s| {
        if (slotOption(self, s, "src") == 0 or slotOption(self, s, "dst") == 0) return s;
    }
    return null;
}

/// Empty slot `s`: no source, no destination, no amount.
fn clearSlot(self: *FyRawMachine, s: usize) void {
    if (matrixCtl(self, s, "src")) |i| pickOption(self, i, 0);
    if (matrixCtl(self, s, "dst")) |i| pickOption(self, i, 0);
    if (matrixCtl(self, s, "amt")) |i| {
        const ctl = self.desc.controls[i];
        if (ctl.kind == .direct_f64) self.setControlNorm(i, valueToNorm(ctl, 0));
    }
}

/// The source whose option index is `src`.
fn modSource(self: *const FyRawMachine, src: usize) ?*const machine_desc.Mod {
    for (self.desc.mods[0..self.desc.mod_count]) |*m| {
        if (m.kind == .source and m.index == src) return m;
    }
    return null;
}

const MATRIX_MIN = [2]i32{ 480, 104 };
/// The matrix display adds a column of rows per this much width (to 3).
const MATRIX_COL_MIN: i32 = 300;

fn matrixSlotRow(self: *FyRawMachine, ui: *Ui, row: Rect, s: usize, drop: usize, srcs: []const []const u8, dsts: []const []const u8) void {
    const src = slotOption(self, s, "src");
    const dst = slotOption(self, s, "dst");
    const ai = matrixCtl(self, s, "amt");
    // The row takes a dropped source.
    if (self.mod_target_n < MOD_TARGETS) {
        self.mod_targets[self.mod_target_n] = .{ .r = row, .slot = s };
        self.mod_target_n += 1;
    }
    const m = modSource(self, src);
    const e = synth_views.matrixSlot(ui, row, .{ "mx", s }, s + 1, .{
        .src = @intCast(src),
        .dst = @intCast(dst),
        .amt = if (ai) |i| self.shownNorm(i) else 0.5,
        .src_val = if (m) |mm| sourceValue(self, mm) else 0,
        .src_bipolar = if (m) |mm| mm.bipolar else false,
        .lit = self.mod_hot != 0 and src != 0 and dst == self.mod_hot,
        .drop = drop == s,
    }, srcs, dsts);
    if (e.src) |v| if (matrixCtl(self, s, "src")) |i| pickOption(self, i, v);
    if (e.dst) |v| if (matrixCtl(self, s, "dst")) |i| pickOption(self, i, v);
    if (e.amt) |v| if (ai) |i| self.setControlNorm(i, v);
    if (e.clear) clearSlot(self, s);
}

/// A built-in route's row: its amount is its knob.
fn matrixFixedRow(self: *FyRawMachine, ui: *Ui, row: Rect, f: *const machine_desc.Mod, srcs: []const []const u8, dsts: []const []const u8) void {
    const ctl = &self.desc.controls[f.control];
    const m = modSource(self, f.index);
    const e = synth_views.matrixSlot(ui, row, .{ "mxf", f.control }, 0, .{
        .src = @intCast(f.index),
        .dst = @intCast(f.dst),
        .amt = self.shownNorm(f.control),
        .src_val = if (m) |mm| sourceValue(self, mm) else 0,
        .src_bipolar = if (m) |mm| mm.bipolar else false,
        .lit = self.mod_hot != 0 and f.dst == self.mod_hot,
        .fixed = true,
        .unipolar = ctl.min >= 0,
        .amt_name = ctl.module[0..ctl.module_len],
    }, srcs, dsts);
    if (e.amt) |v| self.setControlNorm(f.control, v);
}

/// The matrix on one display (matrix-display): a row per slot, two
/// columns of them when there's room.
fn drawMatrixDisplay(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    const n = self.desc.matrix_slots;
    const si = matrixCtl(self, 0, "src") orelse return;
    const di = matrixCtl(self, 0, "dst") orelse return;
    var sb: [MAX_OPTS][]const u8 = undefined;
    var db: [MAX_OPTS][]const u8 = undefined;
    const srcs = optionSlices(&self.desc.controls[si], &sb);
    const dsts = optionSlices(&self.desc.controls[di], &db);
    // A drop in flight: the slot it would fill.
    var drop: usize = NO_SLOT;
    if (self.mod_drag != 0 and self.mod_drag <= self.desc.mod_count) {
        const src = self.desc.mods[self.mod_drag - 1].index;
        for (self.mod_prev[0..self.mod_prev_n]) |t| {
            if (t.r.contains(ui.in.ix(), ui.in.iy())) {
                drop = dropSlot(self, src, t) orelse NO_SLOT;
                break;
            }
        }
    }
    // Rows: the slots, then the built-in routes, in up to three columns.
    var fixed: [machine_desc.MAX_MODS]*const machine_desc.Mod = undefined;
    var nf: usize = 0;
    for (self.desc.mods[0..self.desc.mod_count]) |*m| {
        if (m.kind == .fixed) {
            fixed[nf] = m;
            nf += 1;
        }
    }
    const total = n + nf;
    const g = synth_views.matrixBegin(ui, r);
    const ncol: usize = std.math.clamp(@as(usize, @intCast(@divFloor(g.w, MATRIX_COL_MIN))), 1, @min(3, total));
    const per = (total + ncol - 1) / ncol;
    const cw = @divFloor(g.w, @as(i32, @intCast(ncol)));
    for (0..ncol) |ci| {
        var col = Rect.xywh(g.x + @as(i32, @intCast(ci)) * cw, g.y + 2, cw, g.h - 2);
        if (ci > 0) ui.rect(Rect.xywh(col.x, col.y + 2, 1, col.h - 6), ui_style.vfd.alpha(30));
        const header = col.cutTop(16);
        if (ci * per >= n) {
            ui.textIn(&ui.fonts.legend, header.insetXY(6, 0), "BUILT-IN ROUTES     DRAG AMOUNT", ui_style.text_dim, .left, false);
        } else synth_views.matrixHeader(ui, header, srcs, dsts);
        for (ci * per..@min(total, (ci + 1) * per)) |ri| {
            const row = col.cutTop(synth_views.MATRIX_ROW);
            if (ri < n) matrixSlotRow(self, ui, row, ri, drop, srcs, dsts) else matrixFixedRow(self, ui, row, fixed[ri - n], srcs, dsts);
        }
    }
    synth_views.matrixEnd(ui, g);
}

fn sourceValue(self: *const FyRawMachine, m: *const machine_desc.Mod) f32 {
    return @floatCast(liveF64(self, m.offset) orelse 0);
}

/// End of the panel: the dragged chip follows the pointer, the target
/// under it lights, and letting go routes the source.
fn modDragTick(self: *FyRawMachine, ui: *Ui) void {
    if (self.mod_drag == 0 or self.mod_drag > self.desc.mod_count) {
        self.mod_drag = 0;
        return;
    }
    const src = &self.desc.mods[self.mod_drag - 1];
    const over: ?ModTarget = for (self.mod_prev[0..self.mod_prev_n]) |t| {
        if (t.r.contains(ui.in.ix(), ui.in.iy())) break t;
    } else null;
    if (over) |t| ui.bevel(t.r.inset(-1), ui_style.mod, ui_style.mod);
    if (ui.in.down) {
        synth_views.dragChip(ui, src.nameSlice(), sourceValue(self, src), src.bipolar);
        ui.animate();
        return;
    }
    if (over) |t| routeSource(self, src.index, t);
    self.mod_drag = 0;
}

/// The dock: a chip per source with its live value, then the voice the
/// panel follows.
fn drawDockDisplay(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    var body = ui.plate(r, .{});
    _ = ui.engraved(&ui.fonts.legend, body.x + 3, body.y + @divFloor(body.h - 12, 2), "MOD", ui_style.text_dim);
    _ = body.cutLeft(28);
    for (self.desc.mods[0..self.desc.mod_count], 0..) |*m, i| {
        if (m.kind != .source or body.w < 64) continue;
        if (synth_views.modChip(ui, body.cutLeft(68).insetXY(2, 3), .{ "modsrc", i }, m.nameSlice(), sourceValue(self, m), m.bipolar, self.mod_drag == i + 1)) {
            self.mod_drag = i + 1;
        }
    }
    var buf: [32]u8 = undefined;
    const s = if (newestVoice(self)) |v| blk: {
        ui.animate();
        const k: u8 = @intFromFloat(std.math.clamp(@round(self.display().pitch), 0, 127));
        const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
        break :blk std.fmt.bufPrint(&buf, "VOICE {d} {s}{d}", .{ v + 1, names[k % 12], @as(i32, k / 12) - 1 }) catch "";
    } else "";
    if (body.w >= 316) {
        const hint = if (self.mod_drag != 0) "DROP ON A RING OR MATRIX SLOT" else "DRAG A SOURCE TO A KNOB";
        ui.textIn(&ui.fonts.legend, body.cutLeft(206).insetXY(8, 0), hint, ui_style.text_dim, .left, false);
    }
    if (body.w > 16) ui_ctl.display(ui, body.insetXY(4, 3), s, .{ .align_ = .right });
}

/// An oscillator's wavetable (wavetable-display): the bank table or the
/// USER file its TABLE switch picks, at the newest voice's position.
fn drawWavetableDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var it = std.mem.splitScalar(u8, disp.sourceSlice(), ',');
    const prefix = it.next() orelse return;
    const bank = it.next() orelse "";
    const user = it.next() orelse "";
    const sel = prefixedOption(self, prefix, "-table") orelse return;
    const is_user = std.mem.eql(u8, sel.label, "USER");
    var table = synth_views.Table{};
    if (self.assetIndexByName(if (is_user) user else bank)) |ai| {
        const t = &self.asset_wt[ai];
        table.data = t.data;
        if (is_user) {
            table.count = t.frames;
        } else {
            const per = disp.wtOffset(.frames);
            table.first = sel.index * per;
            table.count = @min(per, t.frames -| table.first);
        }
    }
    const knob_pos: f32 = @floatCast(prefixedValue(self, prefix, "-pos", 0));
    const warp = if (prefixedOption(self, prefix, "-warp")) |w| w.index else 0;
    const amt: f32 = @floatCast(prefixedValue(self, prefix, "-wamt", 0));
    const on = prefixedValue(self, prefix, "-on", 1) > 0.5;
    const live_pos = liveF64(self, disp.wtOffset(.pos));
    if (live_pos != null) ui.animate();
    // A USER table names its file; LOAD sits in the view's corner.
    const user_ai = if (is_user) self.assetIndexByName(user) else null;
    var nbuf: [64]u8 = undefined;
    var name: []const u8 = sel.label;
    if (user_ai) |ai| {
        // An edited table not yet written to a file wears a star.
        const lab = self.asset_label[ai][0..@min(self.asset_label_len[ai], nbuf.len - 2)];
        name = std.ascii.upperString(&nbuf, lab);
        if (self.wt_unsaved[ai]) {
            nbuf[lab.len] = ' ';
            nbuf[lab.len + 1] = '*';
            name = nbuf[0 .. lab.len + 2];
        }
    }
    synth_views.wavetableView(ui, r, .{
        .table = table,
        .name = name,
        .pos = if (live_pos) |p| @floatCast(p) else knob_pos,
        .base_pos = knob_pos,
        .warp = @fromBackingInt(@intCast(@min(warp, 4))),
        .amt = if (liveF64(self, disp.wtOffset(.warp))) |w| @floatCast(w) else amt,
        .dim = !on,
    });
    if (user_ai) |ai| {
        if (ui_ctl.button(ui, Rect.xywh(r.right() - 44, r.y, 44, 18), .{ "wtload", ai }, null, .{ .label = "LOAD" })) {
            if (native_dialog.openAudioFile(self.alloc) catch null) |path| {
                defer self.alloc.free(path);
                _ = self.loadAssetRuntime(ai, path);
            }
        }
    }
    // EDIT opens the editor on the USER table; a bank table is copied
    // into it and the oscillator switched to USER.
    const uai = self.assetIndexByName(user) orelse return;
    if (!self.desc.assets[uai].wavetable) return;
    const edit_x = r.right() - if (user_ai != null) @as(i32, 88) else 44;
    if (ui_ctl.button(ui, Rect.xywh(edit_x, r.y, 44, 18), .{ "wtedit", uai }, null, .{ .label = "EDIT" })) {
        var ob: [32]u8 = undefined;
        const dn = disp.nameSlice();
        const osc = std.ascii.upperString(&ob, dn[0..@min(if (std.mem.endsWith(u8, dn, " VIEW")) dn.len - 5 else dn.len, ob.len)]);
        if (is_user) {
            openTableEditor(self, uai, osc, null, "");
        } else {
            openTableEditor(self, uai, osc, table, sel.label);
            if (prefixedCtl(self, prefix, "-table")) |ti| {
                const ctl = &self.desc.controls[ti];
                for (0..ctl.option_count) |oi| {
                    if (std.mem.eql(u8, std.mem.span(ctl.optionLabelZ(oi)), "USER")) pickOption(self, ti, oi);
                }
            }
        }
    }
}

/// A filter's response (filter-display), lit where the newest voice has
/// its cutoff and resonance.
fn drawFilterDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const prefix = disp.sourceSlice();
    const mode = prefixedOption(self, prefix, "-mode");
    const label = if (mode) |m| m.label else "";
    const knob = [2]f32{ @floatCast(prefixedValue(self, prefix, "-cut", 1000)), @floatCast(prefixedValue(self, prefix, "-res", 0)) };
    var live: ?[2]f32 = null;
    if (liveF64(self, disp.liveOffset(.a))) |hz| {
        live = .{ @floatCast(@max(hz, 1)), @floatCast(liveF64(self, disp.liveOffset(.b)) orelse knob[1]) };
        ui.animate();
    }
    synth_views.filterView(ui, r, synth_views.filterKind(label), label, knob, live);
}

/// An LFO (lfo-display), with the newest voice's phase and value.
fn drawLfoDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const prefix = disp.sourceSlice();
    const shape = if (prefixedOption(self, prefix, "-shape")) |o| synth_views.lfoShape(o.label) else .sine;
    const uni = prefixedValue(self, prefix, "-uni", 0) > 0.5;
    var buf: [32]u8 = undefined;
    const mode = if (prefixedOption(self, prefix, "-mode")) |o| o.label else "";
    const sync = prefixedOption(self, prefix, "-sync");
    const rate = if (prefixedCtl(self, prefix, "-rate")) |i| blk: {
        if (modDestFor(self, i)) |dest| {
            if (liveF64(self, dest.offset)) |hz| break :blk hz;
        }
        break :blk prefixedValue(self, prefix, "-rate", 1);
    } else 1;
    const caption = if (sync != null and sync.?.index > 0)
        std.fmt.bufPrint(&buf, "{s}  {s}  SYNC", .{ sync.?.label, mode }) catch ""
    else
        std.fmt.bufPrint(&buf, "{d:.2} Hz  {s}", .{ rate, mode }) catch "";
    var live: ?[2]f32 = null;
    if (liveF64(self, disp.liveOffset(.a))) |ph| {
        live = .{ @floatCast(ph), @floatCast(liveF64(self, disp.liveOffset(.b)) orelse 0) };
        ui.animate();
    }
    synth_views.lfoView(ui, r, shape, uni, caption, live);
}

// The pitch envelope reaches one percent at TIME. Plot a fixed +/-48
// semitone range and show the actual excursion of the latest voice.
fn drawPitchDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var area = ui.well(r, ui_style.well).inset(4);
    if (area.w < 152 or area.h < 28) return;
    const pre = disp.sourceSlice();
    const amt = prefixedValue(self, pre, "-amt", 0);
    const time = prefixedValue(self, pre, "-time", 0.05);
    const header = area.cutTop(15);
    var buf: [32]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "PITCH  {d:.1} st", .{amt}) catch "";
    ui.textIn(&ui.fonts.legend, header, title, ui_style.vfd, .left, false);
    const length = std.fmt.bufPrint(&buf, "{d:.0} ms", .{time * 1000}) catch "";
    ui.textIn(&ui.fonts.legend, header, length, ui_style.text_dim, .right, false);
    const mid = area.y + @divFloor(area.h, 2);
    const base: f32 = @floatFromInt(mid);
    const h: f32 = @floatCast(amt * @as(f64, @floatFromInt(area.h - 4)) / 96);
    ui.rect(Rect.xywh(area.x, mid, area.w, 1), ui_style.text_mute);
    const width: f32 = @floatFromInt(area.w - 6);
    const x: f32 = @floatFromInt(area.x);
    var px = x;
    var py = base - h;
    for (1..33) |i| {
        const t = @as(f32, @floatFromInt(i)) / 32;
        const nx = x + width * t;
        const ny = base - h * @exp(-4.60517 * t);
        ui.line(px, py, nx, ny, ui_style.vfd);
        px = nx;
        py = ny;
    }
    if (liveF64(self, disp.offsets[0])) |pe| {
        const y: i32 = @intFromFloat(base - h * @as(f32, @floatCast(std.math.clamp(pe, 0, 1))));
        ui.rect(Rect.xywh(area.right() - 4, y - 1, 4, 3), ui_style.text);
    }
}

const EnvStage = enum { delay, attack, hold, decay, sustain, release };

fn envelopeStage(rc: bool, stage: f64, gate: f64, timer: f64, level: f64, sustain: f64) EnvStage {
    if (rc and timer > 0) return if (gate > 0.5) .delay else .hold;
    if (stage < 0.5) return .release;
    if (stage < 1.5) return .attack;
    if (!rc and stage < 2.5) return .hold;
    return if (@abs(level - sustain) < 0.005) .sustain else .decay;
}

test "envelope displays distinguish delayed gates, key-up hold and digital peak hold" {
    try testing.expectEqual(EnvStage.delay, envelopeStage(true, 0, 1, 0.1, 0, 0.5));
    try testing.expectEqual(EnvStage.hold, envelopeStage(true, 2, 0, 0.1, 0.6, 0.5));
    try testing.expectEqual(EnvStage.decay, envelopeStage(true, 2, 1, 0, 0.6, 0.5));
    try testing.expectEqual(EnvStage.hold, envelopeStage(false, 2, 0, 0, 1, 0.5));
    try testing.expectEqual(EnvStage.sustain, envelopeStage(false, 3, 0, 0, 0.5, 0.5));
}

// Relative stage lengths use knob travel so millisecond attacks stay legible.
// The strip at right reads the voice directly, including early releases.
fn drawEnvDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var area = ui.well(r, ui_style.well).inset(3);
    if (area.w < 72 or area.h < 26) return;
    const rc = disp.kind != .env;
    const jp = disp.kind == .jp_env;
    const cb = disp.kind == .cb_env;
    const module = disp.sourceSlice();
    const names = [_][]const u8{ "DLY", "ATK", "HOLD", "DEC", "SUS", "REL" };
    const legends = if (cb or jp) [_][]const u8{ "DLY", "A", "HOLD", "D", "S", "R" } else names;
    var norm: [6]f32 = @splat(0);
    var value: [6]f64 = @splat(0);
    var initial: f32 = 0;
    var peak: f32 = 1;
    const bipolar = cb and std.mem.startsWith(u8, module, "VCF");
    var inverse = false;
    var follow = false;
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (!std.mem.eql(u8, ctl.moduleSlice(), module)) continue;
        const label = ctl.label[0..ctl.label_len];
        if (bipolar and std.mem.eql(u8, label, "IL")) initial = 0.5 - self.shownNorm(i) * 0.5;
        if (bipolar and std.mem.eql(u8, label, "AL")) peak = 0.5 + self.shownNorm(i) * 0.5;
        if (jp and std.mem.eql(u8, label, "KEY")) follow = self.shownNorm(i) > 0;
        if (jp and std.mem.eql(u8, label, "POL")) inverse = self.shownNorm(i) > 0;
        for (legends, 0..) |name, j| {
            if (!std.mem.eql(u8, label, name)) continue;
            norm[j] = self.shownNorm(i);
            value[j] = normToValue(ctl.*, norm[j]);
            break;
        }
    }

    if (jp or cb) value[4] = norm[4];
    if (follow) {
        const rate = liveF64(self, disp.offsets[2]) orelse 1;
        if (rate > 0) {
            for ([_]usize{ 1, 3, 5 }) |j| value[j] /= rate;
        }
    }
    const raw = liveF64(self, disp.offsets[0]);
    const level = std.math.clamp(if (bipolar) (raw orelse 0) * 0.1 + 0.5 else raw orelse 0, 0, 1);
    const stage = liveF64(self, disp.offsets[1]) orelse 0;
    const gate = if (disp.kind == .rc_env) liveF64(self, disp.offsets[2]) orelse 0 else 0;
    const timer = if (disp.kind == .rc_env) liveF64(self, disp.offsets[3]) orelse 0 else 0;
    const active: ?EnvStage = if (raw != null and (@abs(level - initial) > 0.0001 or stage > 0 or timer > 0))
        envelopeStage(rc, stage, gate, timer, level, if (bipolar) 0.5 else value[4])
    else
        null;
    const pen = if (std.mem.startsWith(u8, module, "VCA") or std.mem.eql(u8, module, "ENV-2") or std.mem.startsWith(u8, module, "AMP") or std.mem.startsWith(u8, module, "A ") or std.mem.startsWith(u8, module, "L ")) ui_style.mod else ui_style.vfd;
    const font = &ui.fonts.legend;
    const header = area.cutTop(13);
    const title = if (std.mem.eql(u8, module, "ENV")) "ENVELOPE" else disp.nameSlice();
    var heading: [32]u8 = undefined;
    const caption = if (jp) std.fmt.bufPrint(&heading, "{s}{s}{s}", .{ title, if (inverse) " INV" else "", if (follow) " KEY" else "" }) catch title else if (cb) module else title;
    ui.textIn(font, header, caption, pen, .left, false);
    var buf: [32]u8 = undefined;
    if (active) |a| {
        const txt = if (bipolar)
            std.fmt.bufPrint(&buf, "{s} {d:.1}V", .{ if (a == .sustain) "ZERO" else names[@backingInt(a)], raw.? }) catch ""
        else
            std.fmt.bufPrint(&buf, "{s} {d:.0}%", .{ names[@backingInt(a)], level * (if (inverse) @as(f64, -100) else 100) }) catch "";
        if (font.measure(caption) + font.measure(txt) + 4 <= header.w) ui.textIn(font, header, txt, ui_style.text, .right, false);
    }
    const bar = area.cutRight(4);
    ui.rect(bar, pen.alpha(33));
    const height: i32 = @intFromFloat(@round(level * @as(f64, @floatFromInt(bar.h))));
    const zero = if (bipolar) @divFloor(bar.h, 2) else 0;
    if (raw != null) ui.rect(Rect.xywh(bar.x, if (inverse) bar.y else bar.bottom() - @max(zero, height), bar.w, @intCast(@abs(height - zero))), pen);
    _ = area.cutRight(4);
    const order: [6]EnvStage = if (rc) .{ .delay, .attack, .decay, .sustain, .hold, .release } else .{ .delay, .attack, .hold, .decay, .sustain, .release };
    var widths: [6]f32 = .{ norm[0], norm[1], norm[2], norm[3], 0.4, norm[5] };
    var total: f32 = 0;
    var count: i32 = 0;
    for (&widths, 0..) |*w, i| {
        if ((i == 0 or i == 2) and w.* == 0) continue;
        w.* += 0.18;
        total += w.*;
        count += 1;
    }
    const show_values = area.w >= count * 36 and area.h >= 32;
    var footer = area.cutBottom(if (show_values) 13 else 0);
    const plot = area.inset(2);
    const base: f32 = @floatFromInt(plot.bottom());
    const h: f32 = @floatFromInt(plot.h);
    const sus = if (bipolar) 0.5 else if (inverse) 1 - norm[4] else norm[4];
    if (inverse) {
        initial = 1;
        peak = 0;
    }
    ui.rect(Rect.xywh(plot.x, @intFromFloat(base - sus * h), plot.w, 1), pen.alpha(50));
    var x: f32 = @floatFromInt(plot.x);
    var y: f32 = initial;
    for (order) |part| {
        const i = @backingInt(part);
        if (widths[i] == 0) continue;
        const end = x + widths[i] / total * @as(f32, @floatFromInt(plot.w));
        const target: f32 = switch (part) {
            .attack => peak,
            .decay => sus,
            .release => initial,
            else => y,
        };
        const left: i32 = @intFromFloat(@round(x));
        const lit = active == part;
        ui.rect(Rect.xywh(left, plot.y, 1, plot.h), pen.alpha(48));
        if (lit) ui.rect(Rect.xywh(left, plot.y, @as(i32, @intFromFloat(@round(end))) - left, plot.h), pen.alpha(38));
        const steps: usize = if (target == y or (!rc and part == .attack)) 1 else 16;
        var px = x;
        var py = base - y * h;
        for (1..steps + 1) |j| {
            const t = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(steps));
            const k: f32 = if (part == .attack) 1.7917595 else 4.60517;
            const f = if (j == steps) 1 else 1 - @exp(-k * t);
            const nx = x + (end - x) * t;
            const ny = base - (y + (target - y) * (if (part == .attack and j != steps) f * 1.2 else f)) * h;
            ui.line(px, py, nx, ny, if (lit) ui_style.text else pen);
            px = nx;
            py = ny;
        }
        ui.rect(Rect.xywh(@as(i32, @intFromFloat(@round(end))) - 1, @as(i32, @intFromFloat(@round(py))) - 1, 3, 3), if (lit) ui_style.text else pen);
        if (show_values) {
            const v = value[i];
            const slot = footer.cutLeft(@divFloor(footer.w, count));
            const tag = switch (part) {
                .delay => "DL",
                .attack => "A",
                .hold => "H",
                .decay => "D",
                .sustain => "S",
                .release => "R",
            };
            const txt = if (bipolar and part == .sustain) "0V" else if (part == .sustain)
                std.fmt.bufPrint(&buf, "{s}{d:.0}%", .{ tag, v * 100 }) catch ""
            else if (v >= 1)
                std.fmt.bufPrint(&buf, "{s}{d:.1}s", .{ tag, v }) catch ""
            else if (v < 0.001)
                std.fmt.bufPrint(&buf, "{s}{d:.1}ms", .{ tag, v * 1000 }) catch ""
            else
                std.fmt.bufPrint(&buf, "{s}{d:.0}ms", .{ tag, v * 1000 }) catch "";
            ui.textIn(font, slot, if (font.measure(txt) >= slot.w) txt[tag.len..] else txt, if (lit) ui_style.text else ui_style.text_dim, .center, false);
            count -= 1;
        }
        x = end;
        y = target;
    }
}

/// Stereo pairs live in the existing snapshot ring. Read the full window
/// for correlation, and draw a bounded subset in mid/side coordinates.
fn drawStereoScope(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    var box = ui.well(r, ui_style.well).insetXY(6, 4);
    if (box.h < 44 or box.w < 110) return;
    const bar = box.cutBottom(16);
    const snap = self.display();
    const samples = &snap.scope;
    var ll: f64 = 0;
    var rr: f64 = 0;
    var lr: f64 = 0;
    var peak: f64 = 0.02;
    for (0..SCOPE_LEN / 2) |i| {
        const l: f64 = samples[i * 2];
        const right: f64 = samples[i * 2 + 1];
        ll += l * l;
        rr += right * right;
        lr += l * right;
        peak = @max(peak, @abs(l) + @abs(right));
    }
    const cx = box.x + @divFloor(box.w, 2);
    const cy = box.y + @divFloor(box.h, 2);
    const radius = @divFloor(@min(box.w, box.h), 2) - 2;
    const dim = ui_style.vfd.alpha(54);
    ui.rect(Rect.xywh(cx, cy - radius, 1, 2 * radius), dim);
    ui.rect(Rect.xywh(cx - radius, cy, 2 * radius, 1), dim);
    for ([_]i32{ -1, 1 }) |sign| {
        ui.line(@floatFromInt(cx - radius), @floatFromInt(cy - sign * radius), @floatFromInt(cx + radius), @floatFromInt(cy + sign * radius), dim);
    }
    const font = &ui.fonts.legend;
    ui.textIn(font, box.takeTop(14), "L", ui_style.text_dim, .left, false);
    ui.textIn(font, box.takeTop(14), "R", ui_style.text_dim, .right, false);
    const scale = @as(f64, @floatFromInt(radius)) / peak;
    if (ll + rr > 1e-8 and std.math.isFinite(ll + rr)) {
        ui.animate();
        for (0..512) |i| {
            const j = (snap.scope_head +% (i * 8)) % SCOPE_LEN;
            const l: f64 = samples[j];
            const right: f64 = samples[j + 1];
            const x = cx + @as(i32, @intFromFloat(@round((right - l) * scale)));
            const y = cy - @as(i32, @intFromFloat(@round((right + l) * scale)));
            ui.rect(Rect.xywh(x, y, 2, 2), ui_style.vfd.alpha(@intCast(48 + i / 3)));
        }
    }
    var meter = bar;
    const value = meter.cutRight(48);
    const center = meter.x + @divFloor(meter.w, 2);
    ui.rect(Rect.xywh(meter.x, meter.y + 6, meter.w, 4), ui_style.well_hi);
    ui.rect(Rect.xywh(center, meter.y + 3, 1, 10), ui_style.text_mute);
    const den = @sqrt(ll * rr);
    if (den > 1e-8 and std.math.isFinite(den)) {
        const corr = std.math.clamp(lr / den, -1, 1);
        const dx: i32 = @intFromFloat(@round(corr * @as(f64, @floatFromInt(@divFloor(meter.w, 2)))));
        ui.rect(Rect.xywh(@min(center, center + dx), meter.y + 6, @intCast(@abs(dx)), 4), ui_style.vfd);
        var buf: [16]u8 = undefined;
        ui.textIn(font, value, std.fmt.bufPrint(&buf, "{d:.2}", .{corr}) catch "", ui_style.vfd_hi, .right, false);
    } else ui.textIn(font, value, "--", ui_style.text_mute, .right, false);
}

/// The machine's output (scope-display): two cycles of the newest
/// voice's note, from a rising zero crossing, scaled to fit.
fn drawScopeDisplay(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    const inner = ui.well(r, ui_style.well);
    if (inner.w < 8 or inner.h < 8) return;
    ui.clip(inner);
    defer ui.unclip();
    const mid = inner.y + @divFloor(inner.h, 2);
    ui.rect(Rect.xywh(inner.x, mid, inner.w, 1), ui_style.vfd.alpha(30));
    const v = newestVoice(self);
    if (v != null) ui.animate();
    const pitch = self.display().pitch;
    const hz = 440.0 * std.math.pow(f64, 2, (pitch - 69) / 12);
    const cycle: usize = @intFromFloat(std.math.clamp(self.display().sr / hz, 16, SCOPE_LEN / 6));
    const span = 2 * cycle;
    const head = self.display().scope_head;
    if (head < span + cycle) return;
    const buf = &self.display().scope;
    // The newest rising zero crossing that leaves a whole span after it.
    var start = head - span;
    var back: usize = 0;
    while (back < cycle) : (back += 1) {
        const i = head - span - back;
        if (buf[(i - 1) % SCOPE_LEN] < 0 and buf[i % SCOPE_LEN] >= 0) {
            start = i;
            break;
        }
    }
    var peak: f32 = 0.05;
    for (0..span) |k| peak = @max(peak, @abs(buf[(start + k) % SCOPE_LEN]));
    const g = (@as(f32, @floatFromInt(inner.h)) / 2 - 2) / peak;
    const pen = if (v != null) ui_style.vfd_hi else ui_style.vfd.alpha(90);
    var prev: [2]f32 = undefined;
    var px: i32 = 0;
    while (px <= inner.w) : (px += 1) {
        const k: usize = @intCast(@divFloor(px * @as(i32, @intCast(span)), @max(inner.w, 1)));
        const y = buf[(start + @min(k, span - 1)) % SCOPE_LEN];
        const pt = [2]f32{ @floatFromInt(inner.x + px), @as(f32, @floatFromInt(mid)) - y * g };
        if (px > 0) ui.line(prev[0], prev[1], pt[0], pt[1], pen);
        prev = pt;
    }
}

// ── Operator routing graph (FM algorithms) ────────────────────────────
//
// Reads the selected row of the machine's derive-data routing table and
// lays it out as a tidy tree: carriers on the bottom row feeding the output
// bus, each modulator above the operator it feeds first. Leaves take
// successive columns; a parent sits over the mean of its children.
// Modulators feeding more than one operator draw their extra edges as
// diagonals, feedback as a loop over the box.

const AlgoGraph = struct {
    n: usize = 0,
    edge: [machine_desc.MAX_ALGO_OPS][machine_desc.MAX_ALGO_OPS]bool = undefined, // [mod][car]
    carrier: [machine_desc.MAX_ALGO_OPS]bool = undefined,
    feedback: [machine_desc.MAX_ALGO_OPS]bool = undefined,
    parent: [machine_desc.MAX_ALGO_OPS]?usize = undefined,
    placed: [machine_desc.MAX_ALGO_OPS]bool = undefined,
    x: [machine_desc.MAX_ALGO_OPS]f32 = undefined,
    depth: [machine_desc.MAX_ALGO_OPS]usize = undefined,
    slots: usize = 0,
    max_depth: usize = 0,

    fn place(g: *AlgoGraph, node: usize, depth: usize) void {
        g.placed[node] = true;
        g.depth[node] = depth;
        g.max_depth = @max(g.max_depth, depth);
        var sum: f32 = 0;
        var kids: f32 = 0;
        for (0..g.n) |ch| {
            if (g.parent[ch] != node or g.placed[ch] or depth >= g.n) continue;
            g.place(ch, depth + 1);
            sum += g.x[ch];
            kids += 1;
        }
        if (kids > 0) {
            g.x[node] = sum / kids;
        } else {
            g.x[node] = @floatFromInt(g.slots);
            g.slots += 1;
        }
    }
};

fn algoGraph(self: *const FyRawMachine, disp: *const Display) ?AlgoGraph {
    const base = self.desc.derive_data;
    if (base == 0) return null;
    const sel = controlIndexById(self, disp.sourceSlice()) orelse return null;
    const ctl = &self.desc.controls[sel];
    const row: usize = @intFromFloat(intRangeValue(ctl.*, self.controlNorm(sel)) - ctl.min);
    const cells: [*]const f64 = @ptrFromInt(base);
    const r = cells + row * disp.algoOffset(.stride);
    var g = AlgoGraph{ .n = disp.algoOffset(.ops) };
    for (0..g.n) |i| {
        g.carrier[i] = r[disp.algoOffset(.carriers) + i] > 0.5;
        g.feedback[i] = r[disp.algoOffset(.feedback) + i] > 0.5;
        g.placed[i] = false;
        g.parent[i] = null;
        for (0..g.n) |car| g.edge[i][car] = r[disp.algoOffset(.matrix) + car * g.n + i] > 0.5;
    }
    // Tree parent: the first operator a modulator feeds.
    for (0..g.n) |m| {
        if (g.carrier[m]) continue;
        for (0..g.n) |car| if (g.edge[m][car] and car != m) {
            g.parent[m] = car;
            break;
        };
    }
    for (0..g.n) |ci| if (g.carrier[ci]) g.place(ci, 0);
    return g;
}

fn controlIndexById(self: *const FyRawMachine, id: []const u8) ?usize {
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (std.mem.eql(u8, ctl.idSlice(), id)) return i;
    }
    return null;
}

fn drawAlgoDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const field = ui.well(r, ui_style.well);
    const g = algoGraph(self, disp) orelse return;
    if (g.slots == 0) return;
    ui.clip(field);
    defer ui.unclip();
    const BOX: i32 = 13;
    const pitch_x: i32 = @min(24, @divFloor(field.w - 8, @as(i32, @intCast(g.slots))));
    const rows: i32 = @intCast(g.max_depth + 1);
    const pitch_y: i32 = @min(22, @divFloor(field.h - 14, rows));
    const graph_w = pitch_x * @as(i32, @intCast(g.slots));
    const x0 = field.x + @divFloor(field.w - graph_w, 2) + @divFloor(pitch_x - BOX, 2);
    const bus_y = field.y + @divFloor(field.h + rows * pitch_y, 2) - 2;
    const col = ui_style.vfd;
    const dim = ui_style.vfd.alpha(150);

    const Box = struct { x: i32, y: i32 };
    var boxes: [machine_desc.MAX_ALGO_OPS]Box = undefined;
    for (0..g.n) |i| {
        if (!g.placed[i]) continue;
        boxes[i] = .{
            .x = x0 + @as(i32, @intFromFloat(@round(g.x[i] * @as(f32, @floatFromInt(pitch_x))))),
            .y = bus_y - 4 - (@as(i32, @intCast(g.depth[i])) + 1) * pitch_y + (pitch_y - BOX),
        };
    }
    // Output bus under the carriers.
    var bus_l: i32 = std.math.maxInt(i32);
    var bus_r: i32 = std.math.minInt(i32);
    for (0..g.n) |i| if (g.placed[i] and g.carrier[i]) {
        const cx = boxes[i].x + @divFloor(BOX, 2);
        ui.rect(Rect.xywh(cx, boxes[i].y + BOX, 1, bus_y - boxes[i].y - BOX), dim);
        bus_l = @min(bus_l, cx);
        bus_r = @max(bus_r, cx);
    };
    if (bus_r >= bus_l) ui.rect(Rect.xywh(bus_l, bus_y, bus_r - bus_l + 1, 1), dim);
    // Modulation edges: modulator's bottom to the fed operator's top.
    for (0..g.n) |m| for (0..g.n) |car| {
        if (!g.edge[m][car] or m == car or !g.placed[m] or !g.placed[car]) continue;
        const ax: f32 = @floatFromInt(boxes[m].x + @divFloor(BOX, 2));
        const bx: f32 = @floatFromInt(boxes[car].x + @divFloor(BOX, 2));
        ui.line(ax + 0.5, @as(f32, @floatFromInt(boxes[m].y + BOX)) + 0.5, bx + 0.5, @as(f32, @floatFromInt(boxes[car].y)) + 0.5, dim);
    };
    // Operators: carriers lit, modulators outlined; feedback loops over.
    for (0..g.n) |i| {
        if (!g.placed[i]) continue;
        const b = Rect.xywh(boxes[i].x, boxes[i].y, BOX, BOX);
        var nb: [2]u8 = undefined;
        const label = std.fmt.bufPrint(&nb, "{d}", .{i + 1}) catch "?";
        if (g.carrier[i]) {
            ui.rect(b, col);
            ui.textIn(&ui.fonts.legend, b, label, ui_style.well, .center, false);
        } else {
            ui.rect(b, ui_style.well);
            ui.bevel(b, col, col);
            ui.textIn(&ui.fonts.legend, b, label, col, .center, false);
        }
        if (g.feedback[i]) {
            const rx = b.right() + 2;
            const cx = b.x + @divFloor(BOX, 2);
            ui.rect(Rect.xywh(b.right(), b.y + @divFloor(BOX, 2), 3, 1), col);
            ui.rect(Rect.xywh(rx, b.y - 3, 1, @divFloor(BOX, 2) + 4), col);
            ui.rect(Rect.xywh(cx, b.y - 3, rx - cx, 1), col);
            ui.rect(Rect.xywh(cx, b.y - 3, 1, 3), col);
        }
    }
    _ = ui.text(&ui.fonts.legend, field.x + 2, field.y, disp.nameSlice(), dim);
}

// ── Four-rate / four-level envelope (DX style) ────────────────────────
//
// Levels L1..L4, rates R1..R4 in level-per-sample. Attack runs from L4 to
// L1 at R1, then L2 at R2, L3 at R3 (held while the key is down), release
// back to L4 at R4. Segment widths follow each segment's duration on a
// compressed (log) scale so fast and slow segments both stay readable.

fn drawEg4Display(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const module = disp.sourceSlice();
    var field = ui.well(r, ui_style.well).inset(3);
    if (field.w < 72 or field.h < 32) return;
    const stage = if (disp.kind == .fm_env) liveF64(self, disp.offsets[0]) orelse -1 else -1;
    const held = stage == 3 and (liveF64(self, disp.offsets[1]) orelse 0) > 0.5;
    const pitch = std.mem.eql(u8, module, "PEG");
    const col = if (pitch) ui_style.mod else ui_style.vfd;
    const font = &ui.fonts.legend;
    const header = field.cutTop(14);
    ui.textIn(font, header, module, col, .left, false);
    const stages = [_][]const u8{ "STAGE 1", "STAGE 2", "STAGE 3", "RELEASE" };
    const status = if (held) "HOLD L3" else if (stage >= 0 and stage < 4) stages[@intFromFloat(stage)] else "";
    ui.textIn(font, header, status, ui_style.text, .right, false);
    const details = field.w >= 280 and field.h >= 42;
    var footer = field.cutBottom(if (details) 15 else 0);
    // DX7 units: rates and levels 0..99. A pitch EG [module "PEG"] centres
    // at level 50.
    var rate: [4]f64 = undefined;
    var level: [4]f64 = undefined;
    inline for (0..4) |k| {
        var lb: [2]u8 = undefined;
        lb = .{ 'R', '1' + k };
        rate[k] = integerByLabel(self, module, &lb) orelse 50;
        lb = .{ 'L', '1' + k };
        level[k] = (integerByLabel(self, module, &lb) orelse 50) / 99.0;
    }
    const x0: f32 = @as(f32, @floatFromInt(field.x)) + 2.5;
    const w: f32 = @as(f32, @floatFromInt(field.w)) - 5;
    const top: f32 = @as(f32, @floatFromInt(field.y)) + 2.5;
    const h: f32 = @as(f32, @floatFromInt(field.h)) - 5;
    if (w <= 1 or h <= 1) return;
    const base = top + h;
    // Segment starts/ends: L4→L1, L1→L2, L2→L3, [hold L3], L3→L4.
    const from = [4]f64{ level[3], level[0], level[1], level[2] };
    const to = [4]f64{ level[0], level[1], level[2], level[3] };
    var seg_w: [4]f32 = undefined;
    for (0..4) |k| {
        // A full sweep takes ~40 s at rate 0 and a few ms at 99, roughly
        // halving every 6 steps; drawn on a log scale.
        const full = 40.0 * std.math.pow(f64, 2.0, -rate[k] / 6.0);
        const secs = @abs(to[k] - from[k]) * full;
        seg_w[k] = @floatCast(@log(1.0 + secs / 0.01) + 0.15);
    }
    const hold: f32 = 1.2;
    const total = seg_w[0] + seg_w[1] + seg_w[2] + hold + seg_w[3];
    for ([_]f32{ 0.25, 0.5, 0.75 }) |line| {
        ui.rect(Rect.xywh(field.x, @intFromFloat(base - h * line), field.w, 1), col.alpha(if (pitch and line == 0.5) 100 else 30));
    }
    var x = x0;
    for (0..4) |k| {
        if (k == 3) {
            const hx = x + w * hold / total;
            const ly = base - @as(f32, @floatCast(level[2])) * h;
            ui.line(x, ly, hx, ly, if (held) ui_style.text else col.alpha(125));
            x = hx;
        }
        const nx = x + w * seg_w[k] / total;
        const lit = !held and stage == @as(f64, @floatFromInt(k));
        const y = base - @as(f32, @floatCast(to[k])) * h;
        const edge: i32 = @intFromFloat(nx);
        if (lit) ui.rect(Rect.xywh(@intFromFloat(x), field.y, edge - @as(i32, @intFromFloat(x)), field.h), col.alpha(44));
        ui.rect(Rect.xywh(edge, field.y, 1, field.h), col.alpha(54));
        ui.line(x, base - @as(f32, @floatCast(from[k])) * h, nx, y, if (lit) ui_style.text else col);
        ui.rect(Rect.xywh(edge - 1, @as(i32, @intFromFloat(y)) - 1, 3, 3), col);
        x = nx;
    }
    if (details) {
        for (0..4) |k| {
            const slot = footer.cutLeft(@divFloor(footer.w, @as(i32, @intCast(4 - k))));
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "R{d} {d:.0} L{d} {d:.0}", .{ k + 1, rate[k], k + 1, level[k] * 99 }) catch "";
            ui.textIn(font, slot, text, if ((held and k == 2) or (!held and stage == @as(f64, @floatFromInt(k)))) col else ui_style.text_dim, .center, false);
        }
    }
}

fn integerByLabel(self: *const FyRawMachine, module: []const u8, label: []const u8) ?f64 {
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (std.mem.eql(u8, ctl.moduleSlice(), module) and std.mem.eql(u8, ctl.label[0..ctl.label_len], label))
            return intRangeValue(ctl.*, self.shownNorm(i));
    }
    return null;
}

// ── Frequency-response curve (parametric EQ) ──────────────────────────
//
// Recomputes the composite biquad magnitude from the machine's own band
// controls (read on the UI thread from the same norms the audio thread
// turns into params) and draws it as a 1 px polyline over a log-frequency
// axis. The audio truth stays in fy (kernels/07-effects/eq.fy); this curve
// is a cosmetic mirror, so a fixed 48 kHz display rate is fine.

const EQ_DB_RANGE: f64 = 18.0; // half-range; the field spans ±18 dB

const Biquad = struct { b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64 };

fn rbjPeak(fc: f64, db: f64, q: f64, sr: f64) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const sw = @sin(w);
    const a = std.math.pow(f64, 10.0, db / 40.0);
    const alpha = sw / (2.0 * q);
    return .{ .b0 = 1 + alpha * a, .b1 = -2 * cw, .b2 = 1 - alpha * a, .a0 = 1 + alpha / a, .a1 = -2 * cw, .a2 = 1 - alpha / a };
}

fn rbjLowShelf(fc: f64, db: f64, sr: f64) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const sw = @sin(w);
    const a = std.math.pow(f64, 10.0, db / 40.0);
    const beta = 2.0 * @sqrt(a) * (sw / 2.0) * std.math.sqrt2;
    const ap1 = a + 1.0;
    const am1 = a - 1.0;
    return .{
        .b0 = a * (ap1 - am1 * cw + beta),
        .b1 = 2 * a * (am1 - ap1 * cw),
        .b2 = a * (ap1 - am1 * cw - beta),
        .a0 = ap1 + am1 * cw + beta,
        .a1 = -2 * (am1 + ap1 * cw),
        .a2 = ap1 + am1 * cw - beta,
    };
}

fn rbjHighShelf(fc: f64, db: f64, sr: f64) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const sw = @sin(w);
    const a = std.math.pow(f64, 10.0, db / 40.0);
    const beta = 2.0 * @sqrt(a) * (sw / 2.0) * std.math.sqrt2;
    const ap1 = a + 1.0;
    const am1 = a - 1.0;
    return .{
        .b0 = a * (ap1 + am1 * cw + beta),
        .b1 = -2 * a * (am1 + ap1 * cw),
        .b2 = a * (ap1 + am1 * cw - beta),
        .a0 = ap1 - am1 * cw + beta,
        .a1 = 2 * (am1 - ap1 * cw),
        .a2 = ap1 - am1 * cw - beta,
    };
}

fn rbjHpf(fc: f64, q: f64, sr: f64) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const sw = @sin(w);
    const alpha = sw / (2.0 * q);
    const omc = 1.0 + cw;
    return .{ .b0 = omc / 2.0, .b1 = -omc, .b2 = omc / 2.0, .a0 = 1 + alpha, .a1 = -2 * cw, .a2 = 1 - alpha };
}

fn biquadMagDb(bq: Biquad, f: f64, sr: f64) f64 {
    const w = 2.0 * std.math.pi * f / sr;
    const cw = @cos(w);
    const c2w = @cos(2.0 * w);
    const num = bq.b0 * bq.b0 + bq.b1 * bq.b1 + bq.b2 * bq.b2 + 2.0 * (bq.b0 * bq.b1 + bq.b1 * bq.b2) * cw + 2.0 * bq.b0 * bq.b2 * c2w;
    const den = bq.a0 * bq.a0 + bq.a1 * bq.a1 + bq.a2 * bq.a2 + 2.0 * (bq.a0 * bq.a1 + bq.a1 * bq.a2) * cw + 2.0 * bq.a0 * bq.a2 * c2w;
    return 10.0 * std.math.log10(@max(num / @max(den, 1e-12), 1e-12));
}

fn controlValueById(self: *const FyRawMachine, id: []const u8) ?f64 {
    for (self.desc.controls[0..self.desc.control_count], 0..) |*ctl, i| {
        if (std.mem.eql(u8, ctl.idSlice(), id)) {
            return switch (ctl.kind) {
                .direct_f64 => normToValue(ctl.*, self.controlNorm(i)),
                .switch_sel => ctl.option_values[switchIndex(ctl.*, self.controlNorm(i))],
                .int_range => intRangeValue(ctl.*, self.controlNorm(i)),
            };
        }
    }
    return null;
}

const DYN_LO_DB: f64 = -48.0; // the curve's axes run DYN_LO_DB .. 0 dBFS
const DYN_GR_RANGE: f64 = 24.0;

/// The value of control `<prefix><suffix>` ("comp" ++ "-thresh"), or `def`.
fn prefixedValue(self: *const FyRawMachine, prefix: []const u8, suffix: []const u8, def: f64) f64 {
    const i = prefixedCtl(self, prefix, suffix) orelse return def;
    const ctl = self.desc.controls[i];
    const norm = self.shownNorm(i);
    return switch (ctl.kind) {
        .direct_f64 => normToValue(ctl, norm),
        .switch_sel => ctl.option_values[switchIndex(ctl, norm)],
        .int_range => intRangeValue(ctl, norm),
    };
}

/// A compressor's static gain (dB, <= 0) at input level `in` (dB): soft
/// knee of width `knee` around `thr` (the kernel's gain computer).
fn dynGainDb(in: f64, thr: f64, ratio: f64, knee: f64) f64 {
    const l = in - thr;
    const w = @max(knee, 1e-6);
    const slope = 1.0 / @max(ratio, 1.0) - 1.0;
    if (2 * l < -w) return 0;
    if (2 * @abs(l) <= w) return slope * (l + w / 2) * (l + w / 2) / (2 * w);
    return slope * l;
}

// Match mb-band in multi.fy, including the floor fade and OTT cap.
fn upwardDb(input: f64, thr: f64, up: f64) f64 {
    const cap = 12 * (1 + 2 * @max(0, up - 1));
    return @max(0, @min(cap, input + 60, (thr - 10 - input) * up * 0.5));
}

test "Multi display follows UP slope, cap and floor" {
    try std.testing.expectEqual(@as(f64, 0), upwardDb(-36, -18, 0));
    try std.testing.expectEqual(@as(f64, 4), upwardDb(-36, -18, 1));
    try std.testing.expectEqual(@as(f64, 12), upwardDb(-44, 0, 1));
    try std.testing.expectEqual(@as(f64, 2), upwardDb(-58, -18, 1.5));
}

/// Transfer curve (docs/24): input dB across, output dB up, both
/// DYN_LO_DB..0; unity dim, the curve in the display pen, THRESH marked,
/// the detector level as a dot at the gain now applied (so attack and
/// release show as the dot leaving and rejoining the curve), and a GR
/// bar down the right edge.
fn drawDynamicsDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const field = ui.well(r, ui_style.well);
    if (field.w < 24 or field.h < 24) return;
    const pre = disp.sourceSlice();
    const thr = prefixedValue(self, pre, "-thresh", -18);
    const ratio = prefixedValue(self, pre, "-ratio", 4);
    // A mode-dependent knee comes from state (char2); bus2 fixes it at 4.
    const knee_off = disp.dynOffset(.knee);
    const knee = if (knee_off != 0) self.uiStateF64(0, knee_off) else prefixedValue(self, pre, "-knee", 4);
    const gr = self.uiStateF64(0, disp.dynOffset(.gr));
    const lvl = self.uiStateF64(0, disp.dynOffset(.lvl));
    const multi = std.mem.eql(u8, pre, "mlo") or std.mem.eql(u8, pre, "mmid") or std.mem.eql(u8, pre, "mhi");
    const up = if (multi) prefixedValue(self, "multi", "-up", 0) else 0;
    const lifting = gr < -0.05;
    const pen = if (lifting) ui_style.mod else ui_style.vfd;
    var area = field.inset(3);
    const header = area.cutTop(14);
    var buf: [32]u8 = undefined;
    const meter = std.fmt.bufPrint(&buf, "{s} {d:.1} dB", .{ if (lifting) "UP" else "GR", @abs(gr) }) catch "";
    ui.textIn(&ui.fonts.legend, header, meter, pen, .left, false);
    if (header.w >= 116) {
        const label = if (multi) blk: {
            const lo = @round(prefixedValue(self, "multi", "-xlo", 120));
            const hi = @round(prefixedValue(self, "multi", "-xhi", 2500));
            if (std.mem.eql(u8, pre, "mlo")) break :blk std.fmt.bufPrint(&buf, "<{d:.0} Hz", .{lo}) catch "";
            if (std.mem.eql(u8, pre, "mhi")) break :blk std.fmt.bufPrint(&buf, ">{d:.0} Hz", .{hi}) catch "";
            break :blk std.fmt.bufPrint(&buf, "{d:.0}-{d:.0} Hz", .{ lo, hi }) catch "";
        } else std.fmt.bufPrint(&buf, "T {d:.1}", .{thr}) catch "";
        ui.textIn(&ui.fonts.legend, header, label, ui_style.text_dim, .right, false);
    }
    const bar = area.cutRight(5);
    _ = area.cutRight(3);
    const plot_r = area;
    const sy: f32 = @floatFromInt(plot_r.h - 1);
    const px: f32 = @floatFromInt(plot_r.x);
    const py: f32 = @floatFromInt(plot_r.y);
    const ps: f32 = @floatFromInt(plot_r.w - 1);
    const X = struct {
        fn of(db: f64, o: f32, s: f32) f32 {
            return o + @as(f32, @floatCast(std.math.clamp((db - DYN_LO_DB) / -DYN_LO_DB, 0, 1))) * s;
        }
    };
    const grid = ui_style.vfd.alpha(26);
    ui.clip(field);
    defer ui.unclip();
    inline for (.{ -36.0, -24.0, -12.0 }) |g| {
        const gx: i32 = @intFromFloat(X.of(g, px, ps));
        const gy: i32 = @intFromFloat(py + sy - (X.of(g, 0, sy)));
        ui.rect(Rect.xywh(gx, plot_r.y, 1, plot_r.h), grid);
        ui.rect(Rect.xywh(plot_r.x, gy, plot_r.w, 1), grid);
    }
    ui.line(px, py + sy, px + ps, py, ui_style.vfd.alpha(48)); // unity
    // THRESH: a dim tick up the plot.
    ui.rect(Rect.xywh(@intFromFloat(X.of(thr, px, ps)), plot_r.y, 1, plot_r.h), ui_style.vfd.alpha(60));
    const N: usize = 96;
    var prev: [2]f32 = .{ 0, 0 };
    for (0..N) |i| {
        const in = DYN_LO_DB * (1 - @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(N - 1)));
        const lift = upwardDb(in, thr, up);
        const out = in + dynGainDb(in, thr, ratio, knee) + lift;
        const p = [2]f32{ X.of(in, px, ps), py + sy - (X.of(out, 0, sy)) };
        if (i > 0) ui.line(prev[0], prev[1], p[0], p[1], if (lift > 0) ui_style.mod else ui_style.vfd);
        prev = p;
    }
    // The detector level at the gain now applied.
    const lvl_db = 20 * std.math.log10(@max(lvl, 1e-6));
    if (lvl_db > DYN_LO_DB) {
        const dx: i32 = @intFromFloat(X.of(lvl_db, px, ps));
        const dy: i32 = @intFromFloat(py + sy - (X.of(lvl_db - gr, 0, sy)));
        ui.rect(Rect.xywh(dx - 1, dy - 1, 3, 3), ui_style.text);
    }
    // Reduction falls from the top, lift rises from the bottom.
    ui.rect(bar, ui_style.vfd.alpha(18));
    const gh: i32 = @intFromFloat(@round(std.math.clamp(@abs(gr) / DYN_GR_RANGE, 0, 1) * @as(f64, @floatFromInt(bar.h))));
    if (gh > 0) ui.rect(Rect.xywh(bar.x, if (lifting) bar.bottom() - gh else bar.y, bar.w, gh), pen);
}

fn headTimesMs(length: f64, speed: f64) [4]f64 {
    const quarter = std.math.clamp(length / speed, 0.02, 8) * 250;
    return .{ quarter, 2 * quarter, 3 * quarter, 4 * quarter };
}

fn tuningName(buf: []u8, hz: f64) []const u8 {
    const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    const pitch = 69 + 12 * @log2(std.math.clamp(hz, 30, 2000) / 440);
    const key: i32 = @intFromFloat(@round(pitch));
    const cents: i32 = @intFromFloat(@round((pitch - @round(pitch)) * 100));
    return std.fmt.bufPrint(buf, "{s}{d}  {s}{d} ct", .{ names[@intCast(@mod(key, 12))], @divFloor(key, 12) - 1, if (cents > 0) "+" else "", cents }) catch "";
}

test "effect readouts: tape head spacing and concert tuning" {
    try std.testing.expectEqual([4]f64{ 125, 250, 375, 500 }, headTimesMs(1, 2));
    try std.testing.expectEqual(8000, headTimesMs(12, 0.5)[3]);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("A2  0 ct", tuningName(&buf, 110));
    try std.testing.expectEqualStrings("C4  0 ct", tuningName(&buf, 261.625565));
}

fn unitPhase(raw: f64) f64 {
    return if (std.math.isFinite(raw)) raw - @floor(raw) else 0;
}

fn drawRotor(ui: *Ui, r: Rect, phase: f64, col: ui_style.Color) void {
    const cx = r.x + @divFloor(r.w, 2);
    const cy = r.y + @divFloor(r.h, 2);
    const radius: f64 = @floatFromInt(@min(12, @divFloor(r.h, 2) - 3));
    if (radius < 3) return;
    inline for (0..16) |i| {
        const a = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 16;
        ui.rect(Rect.xywh(cx + @as(i32, @intFromFloat(@round(radius * @cos(a)))), cy + @as(i32, @intFromFloat(@round(radius * @sin(a)))), 1, 1), col.alpha(160));
    }
    const a = 2 * std.math.pi * unitPhase(phase);
    const x = cx + @as(i32, @intFromFloat(@round(radius * @sin(a))));
    const y = cy - @as(i32, @intFromFloat(@round(radius * @cos(a))));
    ui.line(@floatFromInt(cx), @floatFromInt(cy), @floatFromInt(x), @floatFromInt(y), col);
    ui.rect(Rect.xywh(x - 2, y - 2, 4, 4), col);
}

fn sweepY(r: Rect, phase: f64, tri: bool) i32 {
    const t = unitPhase(phase);
    const wave = if (tri) 4 * @abs(t - 0.5) - 1 else @sin(2 * std.math.pi * t);
    return r.y + @as(i32, @intFromFloat(@round((1 - wave) * 0.5 * @as(f64, @floatFromInt(r.h - 1)))));
}

// Frequency ratio along the ruler, decay time relative to the fundamental
// vertically. Match rs-coef's material series, stretch and Nyquist guard.
fn modalComb(self: *FyRawMachine, ui: *Ui, r: Rect, pre: []const u8, hz: f64) void {
    const material = prefixedValue(self, pre, "-material", 1);
    const stretch = prefixedValue(self, pre, "-inharm", 0);
    const damp = prefixedValue(self, pre, "-damp", 0);
    const plate = [_]f64{ 1, 1.593, 2.136, 2.296, 2.653, 2.918, 3.598, 4.101 };
    const area = r.insetXY(6, 2);
    for (0..6) |i| ui.rect(Rect.xywh(rulerX(area, @floatFromInt(i), 5), area.y, 1, area.h), ui_style.text_mute.alpha(70));
    ui.rect(Rect.xywh(area.x, area.bottom() - 1, area.w, 1), ui_style.text_mute);
    for (plate, 0..) |ratio, i| {
        const k: f64 = @floatFromInt(i);
        const base = if (material < 0.5) k + 1 else if (material > 1.5) 2 * k + 1 else ratio;
        const rel = base * (1 + 0.015 * stretch * k * k);
        if (hz * rel >= self.display().sr * 0.45) break;
        const x = rulerX(area, @log2(rel), 5);
        const h: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(area.h)) / (1 + 0.7 * damp * k)));
        ui.rect(Rect.xywh(x - 1, area.bottom() - h, 3, h), if (i == 0) ui_style.vfd else ui_style.mod);
    }
}

// The 404 runs all six triggers in one state. Read the actual envelopes,
// including both snare components and the closed hat choking the open hat.
fn drawDrumDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var field = ui.well(r, ui_style.well).inset(3);
    const notes = self.desc.noteLabels();
    if (notes.len != 6 or field.h < 32) return;
    for (notes, 0..) |note, i| {
        var pad = field.cutLeft(@divFloor(field.w, @as(i32, @intCast(6 - i)))).insetXY(2, 0);
        const body = self.uiStateF64(0, disp.offsets[i]);
        const env = if (i == 1) @max(body, self.uiStateF64(0, disp.offsets[6])) else body;
        const level = tailHeight(@floatCast(env), 16);
        const pen = if (i == 3 or i == 5) ui_style.mod else ui_style.vfd;
        const header = pad.cutTop(16);
        var buf: [24]u8 = undefined;
        const name = switch (note.pitch) {
            42 => "CLOSED HAT",
            46 => "OPEN HAT",
            else => note.labelSlice(),
        };
        const key = std.fmt.bufPrint(&buf, "{d}  {s}", .{ note.pitch, name }) catch "";
        ui.textIn(&ui.fonts.legend, header, key, if (level > 0) pen else ui_style.text_dim, .center, false);
        for (0..16) |k| {
            const step: i32 = @intCast(k);
            const seg = pad.cutLeft(@divFloor(pad.w, 16 - step));
            ui.rect(Rect.xywh(seg.x, seg.y + 2, seg.w - 1, seg.h - 4), if (step < level) pen else pen.alpha(32));
        }
    }
}

fn drawKitDisplay(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    const field = ui.well(r, ui_style.well).inset(3);
    const notes = self.desc.noteLabels();
    const count: i32 = @intCast(@min(16, notes.len));
    if (count == 0 or field.h < 32) return;
    const hits = self.display().kit_hits;
    for (notes[0..@intCast(count)], 0..) |note, i| {
        const col: i32 = @intCast(i);
        const x = @divFloor(col * field.w, count);
        const w = @divFloor((col + 1) * field.w, count) - x;
        var pad = Rect.xywh(field.x + x + 1, field.y, w - 2, field.h);
        const lit = hits & (@as(u16, 1) << @intCast(i)) != 0;
        ui.rect(pad, if (lit) ui_style.vfd.alpha(50) else ui_style.text.alpha(12));
        ui.rect(pad.cutTop(3), if (lit) ui_style.vfd else ui_style.text_mute.alpha(95));
        var buf: [4]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{d}", .{note.pitch}) catch "";
        ui.textIn(&ui.fonts.legend, pad.cutTop(@divFloor(pad.h, 2)), key, if (lit) ui_style.vfd else ui_style.text_dim, .center, false);
        ui.textIn(&ui.fonts.legend, pad, note.labelSlice(), if (lit) ui_style.vfd else ui_style.text, .center, false);
    }
}

fn drawEffectReadout(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var area = ui.well(r, ui_style.well).inset(4);
    if (area.w < 100 or area.h < 12) return;
    const font = &ui.fonts.legend;
    const pre = disp.sourceSlice();
    var buf: [48]u8 = undefined;
    switch (disp.kind) {
        .sweep => {
            const tri = prefixedValue(self, pre, "-shape", 0) > 0.5;
            const sync = prefixedValue(self, pre, "-sync", 0) > 0.5;
            const div = @max(0.001, prefixedValue(self, pre, "-div", 1));
            const phase = unitPhase(if (sync) self.uiStateF64(0, disp.offsets[1]) / div else self.uiStateF64(0, disp.offsets[0]));
            const spread = prefixedValue(self, pre, "-spread", 0) / 360;
            const hz = if (sync) (ui.panel_tempo orelse self.display().tempo) / 60 / div else prefixedValue(self, pre, "-rate", 0.3);
            var legend = area.cutLeft(76);
            const rate = std.fmt.bufPrint(&buf, "{d:.2} Hz", .{hz}) catch "";
            ui.textIn(font, legend.cutTop(16), rate, ui_style.text, .left, false);
            ui.textIn(font, legend.cutTop(16), "L", PENS[0], .left, false);
            const text = std.fmt.bufPrint(&buf, "R {d:.0} deg", .{spread * 360}) catch "";
            ui.textIn(font, legend, text, PENS[2], .left, false);
            const plot = area.inset(4);
            timeGrid(ui, plot);
            for (0..2) |ch| {
                const offset = if (ch == 0) @as(f64, 0) else spread;
                const col = PENS[ch * 2];
                var x0 = plot.x;
                var y0 = sweepY(plot, offset, tri);
                for (1..65) |i| {
                    const pos = @as(f64, @floatFromInt(i)) / 64;
                    const x = rulerX(plot, pos, 1);
                    const y = sweepY(plot, pos + offset, tri);
                    ui.line(@floatFromInt(x0), @floatFromInt(y0), @floatFromInt(x), @floatFromInt(y), col.alpha(180));
                    x0 = x;
                    y0 = y;
                }
                ui.rect(Rect.xywh(rulerX(plot, phase, 1) - 2, sweepY(plot, phase + offset, tri) - 2, 5, 5), col);
            }
        },
        .tape => {
            // Nominal targets from tape-derive, available even with audio stopped.
            const m: usize = @intFromFloat(std.math.clamp(prefixedValue(self, pre, "-mode", 0), 0, 4));
            const w = prefixedValue(self, pre, "-wear", 0.2);
            const bias = prefixedValue(self, pre, "-bias", 0.6);
            const hiss = prefixedValue(self, pre, "-hiss", 0.5);
            const band = [_]f64{ 12, 15, 17, 8, 20 };
            const freq = [_]u8{ 80, 80, 70, 100, 60 };
            const bump = [_]f64{ 2, 2, 1.5, 1, 0 };
            const noise = [_]f64{ -52, -57, -60, -44, -78 };
            const cutoff = @min(20, band[m] * (1 - w * @as(f64, if (m == 4) 0.25 else 0.6)) * (1.15 - bias * 0.3));
            const gain = bump[m] + w * @as(f64, if (m == 4) 0.5 else 1.5);
            const top = area.cutTop(16);
            ui.textIn(font, top, std.fmt.bufPrint(&buf, "HEAD BUMP  {d} Hz  +{d:.1} dB", .{ freq[m], gain }) catch "", ui_style.vfd, .left, false);
            ui.textIn(font, top, if (m == 3) "MONO" else "STEREO", ui_style.text_dim, .right, false);
            const bottom = area.cutBottom(16);
            ui.textIn(font, bottom, std.fmt.bufPrint(&buf, "BAND  {d:.1} kHz", .{cutoff}) catch "", ui_style.text, .left, false);
            ui.textIn(font, bottom, if (hiss <= 0) "HISS OFF" else std.fmt.bufPrint(&buf, "HISS  {d:.1} dB", .{noise[m] + (hiss - 0.5) * 24 + 10 * w}) catch "", ui_style.text_dim, .right, false);
            if (area.h >= 5) {
                const y = area.y + @divFloor(area.h, 2);
                const x = rulerX(area, cutoff, 20);
                ui.rect(Rect.xywh(area.x, y, area.w, 1), ui_style.text_mute);
                ui.rect(Rect.xywh(area.x, y, x - area.x, 1), ui_style.vfd);
                ui.rect(Rect.xywh(x - 1, y - 2, 2, 5), ui_style.vfd);
            }
        },
        .heads => {
            const beat = 60 / std.math.clamp(ui.panel_tempo orelse self.display().tempo, 20, 999);
            const length = if (prefixedValue(self, pre, "-sync", 0) > 0.5) beat * prefixedValue(self, pre, "-div", 2) else prefixedValue(self, pre, "-length", 0.42);
            const times = headTimesMs(length, prefixedValue(self, pre, "-speed", 1));
            const tape = area.cutTop(20);
            const y = tape.y + 8;
            ui.rect(Rect.xywh(tape.x, y, tape.w, 3), ui_style.text_mute);
            const splice = rulerX(tape, unitPhase(self.uiStateF64(0, disp.offsets[0])), 1);
            ui.rect(Rect.xywh(splice - 1, y - 6, 3, 14), ui_style.text);
            const width = @divFloor(area.w, 4);
            for ([_][]const u8{ "-h1", "-h2", "-h3", "-h4" }, 0..) |id, i| {
                var cell = area.cutLeft(width);
                const on = prefixedValue(self, pre, id, 0) > 0.5;
                const col = if (on) ui_style.vfd else ui_style.text_dim;
                ui.rect(Rect.xywh(cell.right() - 8, y - 3, 8, 9), col);
                ui.rect(Rect.xywh(cell.right() - 6, y - 1, 4, 5), ui_style.well);
                const label = std.fmt.bufPrint(&buf, "H{d}", .{i + 1}) catch "";
                ui.textIn(font, cell.cutLeft(24), label, col, .center, false);
                const value = std.fmt.bufPrint(&buf, "{d:.0} ms", .{times[i]}) catch "";
                ui.textIn(&ui.fonts.body, cell.insetXY(8, 0), value, col, .right, false);
                if (i < 3) ui.rect(Rect.xywh(cell.right() - 1, cell.y, 1, cell.h), ui_style.edge);
            }
        },
        .sideband => {
            const hz = prefixedValue(self, pre, "-hz", 0);
            const half = prefixedValue(self, pre, "-spread", 0) / 2;
            const ring = prefixedValue(self, pre, "-mode", 0) > 0.5;
            for ([_]f64{ hz - half, hz + half }, 0..) |f, i| {
                const cell = area.cutLeft(if (i == 0) @divFloor(area.w, 2) else area.w);
                const value = std.fmt.bufPrint(&buf, "{s}  {d:.1} Hz", .{ if (i == 0) "L" else "R", if (ring) @abs(f) else f }) catch "";
                ui.textIn(font, cell, value, PENS[i * 2], .center, false);
            }
        },
        .tuning => {
            const hz = prefixedValue(self, pre, "-hz", 110);
            var title = area.cutTop(20);
            modalComb(self, ui, area, pre, hz);
            const value = std.fmt.bufPrint(&buf, "{d:.1} Hz", .{hz}) catch "";
            ui.textIn(&ui.fonts.body, title.cutLeft(@divFloor(title.w, 2)).insetXY(6, 0), value, ui_style.vfd, .left, false);
            ui.textIn(&ui.fonts.body, title.insetXY(6, 0), tuningName(&buf, hz), ui_style.text, .right, false);
        },
        .rotor => {
            const mode = prefixedValue(self, pre, "-speed", 1);
            const target = if (mode < 0.5) 0 else if (mode < 1.5) prefixedValue(self, pre, "-slow", 0.8) else prefixedValue(self, pre, "-fast", 6.8);
            const h = @divFloor(area.h, 2);
            for ([_][]const u8{ "HORN", "DRUM" }, 0..) |name, i| {
                var row = area.cutTop(h);
                const col = PENS[i * 2];
                drawRotor(ui, row.cutLeft(36), self.uiStateF64(0, disp.offsets[i + 2]), col);
                const hz = self.uiStateF64(0, disp.offsets[i]) * self.display().sr;
                const rpm = std.math.clamp(if (std.math.isFinite(hz)) hz else 0, 0, 10) * 60;
                const goal = target * 60 * @as(f64, if (i == 0) 1 else 0.87);
                ui.textIn(font, row.cutLeft(36), name, col, .left, false);
                const txt = std.fmt.bufPrint(&buf, "{d:.0} RPM", .{rpm}) catch "";
                ui.textIn(font, row.cutRight(56), txt, col, .right, false);
                const track = row.center(row.w, 4);
                ui.rect(track, col.alpha(40));
                ui.rect(Rect.xywh(track.x, track.y, rulerX(track, rpm, 600) - track.x, 4), col);
                ui.rect(Rect.xywh(rulerX(track, goal, 600), track.y - 4, 2, 12), ui_style.text);
            }
        },
        else => unreachable,
    }
}

// Nominal triangle sweep, before the BBD's delay limits.
fn drawChorusDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, pre: []const u8) void {
    var field = ui.well(r, ui_style.well).inset(4);
    if (field.w < 120 or field.h < 12) return;
    const mode = prefixedValue(self, pre, "-mode", 0);
    const hz = prefixedValue(self, pre, "-rate", 1) * @as(f64, if (mode < 0.5) 0.513 else if (mode < 1.5) 0.863 else 9.75);
    const depth = prefixedValue(self, pre, "-depth", 1) * @as(f64, if (mode < 1.5) 1.8 else 0.2);
    var buf: [48]u8 = undefined;
    const txt = std.fmt.bufPrint(&buf, "{d:.3} Hz   +/-{d:.2} ms", .{ hz, depth }) catch return;
    ui.textIn(&ui.fonts.legend, field.cutLeft(80), "BBD SWEEP", ui_style.text_dim, .left, false);
    ui.textIn(&ui.fonts.legend, field, txt, ui_style.vfd, .right, false);
}

// Each display uses a linear ruler. The delay keeps the same width when
// TIME changes. Verb steps up in octaves to accommodate very long tails.
fn rulerX(r: Rect, time: f64, span: f64) i32 {
    return r.x + @as(i32, @intFromFloat(@round(std.math.clamp(time / span, 0, 1) * @as(f64, @floatFromInt(r.w - 1)))));
}

fn timeGrid(ui: *Ui, r: Rect) void {
    for (0..17) |i| {
        const x = rulerX(r, @floatFromInt(i), 16);
        ui.rect(Rect.xywh(x, r.y, 1, r.h), ui_style.vfd.alpha(if (i % 4 == 0) 76 else 22));
    }
}

fn firstRight(tl: f64, tr: f64, mode: f64) f64 {
    return if (mode >= 0.5 and mode < 1.5) tl + tr else tr;
}

test "delay display: first arrival follows the ping feedback path" {
    try std.testing.expectEqual(0.75, firstRight(0.375, 0.375, 1));
    try std.testing.expectEqual(0.25, firstRight(0.375, 0.25, 0));
    try std.testing.expectEqual(0.25, firstRight(0.375, 0.25, 2));
    try std.testing.expectEqual(0.625, firstRight(0.375, 0.25, 1));
}

fn drawTapsDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const field = ui.well(r, ui_style.well);
    if (field.w < 24 or field.h < 16) return;
    // From the controls, as the kernel's block-prepare derives them, so it
    // shows the settings while the transport is stopped too.
    const pre = disp.sourceSlice();
    const tempo = std.math.clamp(ui.panel_tempo orelse self.display().tempo, 20, 999);
    const beat = 60 / tempo;
    const tl = if (prefixedValue(self, pre, "-sync", 0) >= 0.5)
        std.math.clamp(beat * prefixedValue(self, pre, "-div", 0.5), 0.02, 1.5)
    else
        prefixedValue(self, pre, "-time", 0.36);
    const tr = @max(tl * prefixedValue(self, pre, "-ratio", 1) + prefixedValue(self, pre, "-offset", 0), 0.0001);
    const fb_knob = prefixedValue(self, pre, "-fb", 0.45);
    const digital_clean = prefixedValue(self, pre, "-char", 0) < 0.5 and prefixedValue(self, pre, "-drive", 0) <= 0;
    const fb = std.math.clamp(if (digital_clean) @min(fb_knob, 0.99) else fb_knob, 0, 1.1);
    const mode = prefixedValue(self, pre, "-mode", 0);
    const frozen = prefixedValue(self, pre, "-freeze", 0) >= 0.5;
    const sync = prefixedValue(self, pre, "-sync", 0) >= 0.5;
    const span = if (sync) beat * 4 else 2.0;
    var area = field.inset(4);
    if (area.w < 140 or area.h < 40) return;
    const header = area.cutTop(16);
    const font = &ui.fonts.legend;
    ui.textIn(font, header, if (frozen) "FROZEN" else "FIRST", ui_style.text_dim, .left, false);
    ui.textIn(font, header, if (sync) "4 BEATS" else "2000 ms", ui_style.vfd, .right, false);
    const labels = area.cutLeft(68);
    timeGrid(ui, area);
    for (0..2) |ch| {
        const right = ch == 1;
        const col = if (right) PENS[2] else PENS[0];
        const first = if (!right) tl else if (frozen) tr else firstRight(tl, tr, mode);
        const ping = mode >= 0.5 and mode < 1.5;
        const step = if (ping) tl + tr else if (right and mode < 0.5) tr else tl;
        var gain: f64 = if (right and ping) fb else 1;
        const h = @divFloor(area.h, 2);
        const y = area.y + if (right) h else 0;
        var buf: [24]u8 = undefined;
        const txt = if (!frozen and gain == 0) "R --" else std.fmt.bufPrint(&buf, "{s} {d:.0}ms", .{ if (right) "R" else "L", first * 1000 }) catch "";
        ui.textIn(font, Rect.xywh(labels.x, y, labels.w, h), txt, col, .left, false);
        const base = y + h - 3;
        ui.rect(Rect.xywh(area.x, base, area.w, 1), col.alpha(70));
        if (frozen) {
            ui.rect(Rect.xywh(area.x, base - 4, area.w, 2), col);
            continue;
        }
        if (first > span and gain > 0) ui.textIn(font, Rect.xywh(area.x, y, area.w, h), ">", col, .right, false);
        var t = first;
        // Bound work even for near-zero right delay or runaway feedback.
        for (0..128) |_| {
            if (t > span or gain < 0.01) break;
            const height = @max(1, @as(i32, @intFromFloat(@min(1, gain) * @as(f64, @floatFromInt(h - 5)))));
            ui.rect(Rect.xywh(rulerX(area, t, span), base - height, 2, height), col);
            gain *= if (ping) fb * fb else fb;
            t += step;
        }
    }
}

// Reuse the scope storage for four quarter notes of input and return
// peaks. Each bin covers 1/64 of a beat, including tempo changes.
const TailTrace = struct {
    const bins = 256;
    const size = bins * 3;
    mix_offset: usize,
    head: usize = 0,
    fraction: f64 = 0,
    remaining: usize = 0,

    fn clear(t: *TailTrace, buf: []f32) void {
        t.head = 0;
        t.fraction = 0;
        @memset(buf[0..size], 0);
    }

    fn push(t: *TailTrace, buf: []f32, io: []const IoFrame, mix: f64, bps: f64) void {
        const dry = 1 - mix;
        for (io) |f| {
            const base = t.head * 3;
            const input = @max(@abs(f.in_l), @abs(f.in_r));
            // Verb's final blend is dry * input + mix * stereo return.
            // Keep the wet contribution at its actual level, even at MIX 0.
            buf[base] = @max(buf[base], @as(f32, @floatCast(input)));
            buf[base + 1] = @max(buf[base + 1], @as(f32, @floatCast(@abs(f.out_l - dry * f.in_l))));
            buf[base + 2] = @max(buf[base + 2], @as(f32, @floatCast(@abs(f.out_r - dry * f.in_r))));
            t.fraction += 64 * bps;
            if (t.fraction >= 1) {
                t.fraction -= 1;
                t.head = (t.head + 1) % bins;
                @memset(buf[t.head * 3 ..][0..3], 0);
            }
        }
    }
};

test "Verb tail history isolates post-mix wet channels and wraps at four beats" {
    var trace = TailTrace{ .mix_offset = 0 };
    var buf: [TailTrace.size]f32 = @splat(0);
    const frame = IoFrame{ .in_l = 1, .in_r = -0.5, .out_l = 0.75, .out_r = 0.125 };
    trace.push(&buf, &.{frame}, 0.25, 1.0 / 128.0);
    try testing.expectEqualSlices(f32, &.{ 1, 0, 0.5 }, buf[0..3]);
    const silent = [_]IoFrame{.{}};
    for (0..511) |_| trace.push(&buf, &silent, 0, 1.0 / 128.0);
    try testing.expectEqual(0, trace.head);
    try testing.expectEqual(0, trace.fraction);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0 }, buf[0..3]);
}

fn tailHeight(peak: f32, height: i32) i32 {
    if (!std.math.isFinite(peak) or peak <= 0.0001) return 0;
    // -80..0 dBFS, shared across channels. A long quiet tail remains visible.
    return @intFromFloat(@round(@as(f32, @floatFromInt(height)) * std.math.clamp(1 + @log10(peak) * 0.25, 0, 1)));
}

fn drawTail(ui: *Ui, field: Rect, snap: *const DisplaySnapshot, pre: f64, rt: f64, beat: f64, gated: bool, hold: f64) void {
    var area = field.inset(4);
    if (area.h < 60 or area.w < 140) return;
    const font = &ui.fonts.legend;
    const footer = area.cutBottom(16);
    var buf: [48]u8 = undefined;
    const predelay = std.fmt.bufPrint(&buf, "PRE {d:.0}ms", .{pre * 1000}) catch "";
    ui.textIn(font, footer, predelay, ui_style.text_dim, .left, false);
    const length = std.fmt.bufPrint(&buf, "{s} {d:.2} beats", .{ if (gated) "HOLD" else "RT60", (if (gated) hold else rt) / beat }) catch "";
    ui.textIn(font, footer, length, ui_style.vfd, .right, false);
    const labels = area.cutLeft(18);
    const input = area.cutTop(@min(20, @divFloor(area.h, 4)));
    _ = area.cutTop(4);
    const half = @divFloor(area.h - 2, 2);
    const mid = area.y + half;
    ui.textIn(font, Rect.xywh(labels.x, input.y, 18, input.h), "IN", ui_style.text, .left, false);
    ui.textIn(font, Rect.xywh(labels.x, area.y, 18, half), "L", PENS[0], .left, false);
    ui.textIn(font, Rect.xywh(labels.x, mid, 18, half), "R", PENS[2], .left, false);
    for (0..16) |i| {
        const x = area.x + @divFloor(area.w * @as(i32, @intCast(i)), 16);
        ui.rect(Rect.xywh(x, input.y, 1, area.bottom() - input.y), ui_style.text.alpha(if (i % 4 == 0) 60 else 18));
    }
    const w: usize = @intCast(area.w);
    for (0..w) |col| {
        var levels: [3]f32 = @splat(0);
        const first = col * TailTrace.bins / w;
        const end = @max(first + 1, (col + 1) * TailTrace.bins / w);
        for (first..end) |i| {
            const idx = ((snap.scope_head + 1 + i) % TailTrace.bins) * 3;
            for (&levels, 0..) |*v, j| v.* = @max(v.*, snap.scope[idx + j]);
        }
        const x = area.x + @as(i32, @intCast(col));
        const hi = tailHeight(levels[0], input.h);
        if (hi > 0) ui.rect(Rect.xywh(x, input.bottom() - hi, 1, hi), ui_style.text.alpha(180));
        for (0..2) |ch| {
            const h = tailHeight(levels[ch + 1], half);
            if (h == 0) continue;
            const color = PENS[ch * 2];
            const y = if (ch == 0) mid - h else mid + 1;
            ui.rect(Rect.xywh(x, y, 1, h), color.alpha(105));
            ui.rect(Rect.xywh(x, if (ch == 0) y else y + h - 1, 1, 1), color);
        }
    }
    ui.rect(Rect.xywh(area.x, mid, area.w, 1), ui_style.text_mute);
}

// Estimated RT60 per band, derived from the reverb's loop lengths.
// Mirrors kernels/07-effects/reverb.fy: the plate's half-loops (10645 and
// 10944 samples at 29761 Hz) and the FDN's mean line at 48 kHz.
const VERB_PLATE_HALF_LOOP: f64 = 10794.5;
const VERB_ROOM_LINE: f64 = 900.25;
const VERB_HALL_LINE: f64 = 2602.75;
/// |H| in dB of the kernels' one-pole lowpass (cutoff `fc`) at `f`.
fn onePoleDb(fc: f64, f: f64, sr: f64) f64 {
    const a = 1 - @exp(-2 * std.math.pi * fc / sr);
    const w = 2 * std.math.pi * f / sr;
    const b = 1 - a;
    return 20 * std.math.log10(a / @sqrt(@max(1 - 2 * b * @cos(w) + b * b, 1e-12)));
}

fn drawDecayDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    var face = r;
    if (self.tail_trace != null) {
        var tabs = face.cutTop(20);
        if (ui_ctl.button(ui, tabs.cutLeft(@divFloor(tabs.w, 2)), "tail-view", null, .{ .label = "TAIL  4 BEATS", .flush = true })) self.show_decay = false;
        if (ui_ctl.button(ui, tabs, "decay-view", null, .{ .label = "DECAY", .flush = true })) self.show_decay = true;
        const x = if (self.show_decay) tabs.x else r.x;
        ui.rect(Rect.xywh(x + 2, r.y + 18, tabs.w - 4, 2), ui_style.accent);
    }
    const field = ui.well(face, ui_style.well);
    if (field.w < 24 or field.h < 16) return;
    const pre_id = disp.sourceSlice();
    const sr = @max(1, self.display().sr);
    const tempo = std.math.clamp(ui.panel_tempo orelse self.display().tempo, 20, 999);
    const sync = prefixedValue(self, pre_id, "-pre-sync", 0);
    const pre = @floor(std.math.clamp((if (sync > 0) 60 / tempo * sync else prefixedValue(self, pre_id, "-predelay", 0.02)) * sr, 1, 23990)) / sr;
    const rt = @max(prefixedValue(self, pre_id, "-decay", 3), 0.05);
    const bass = prefixedValue(self, pre_id, "-bass", 1);
    const damp = prefixedValue(self, pre_id, "-damp", 5000);
    const algo = prefixedValue(self, pre_id, "-algo", 0);
    const size = prefixedValue(self, pre_id, "-size", 1);
    const gated = prefixedValue(self, pre_id, "-mode", 0) >= 0.5;
    const hold = prefixedValue(self, pre_id, "-gate-hold", 0.35);
    if (self.tail_trace != null and !self.show_decay)
        return drawTail(ui, field, self.display(), pre, rt, 60 / tempo, gated, hold);
    // Seconds between damping passes: the plate's mean half-loop, or the
    // FDN's mean line.
    const loop_s = size * (if (algo < 0.5) VERB_PLATE_HALF_LOOP / 29761.0 else if (algo < 1.5) VERB_ROOM_LINE / 48000.0 else VERB_HALL_LINE / 48000.0);
    const passes = 1 / loop_s;
    // One more loop's worth of loss at 8 kHz: 60 dB over the mid time,
    // plus the damping lowpass once per pass.
    const hf_rt = 60 / (60 / rt - onePoleDb(damp, 8000, sr) * passes);
    const beat = 60 / tempo;
    var beats: u32 = 4;
    while (@as(f64, @floatFromInt(beats)) * beat < pre + @max(rt, rt * bass)) beats *= 2;
    const span = @as(f64, @floatFromInt(beats)) * beat;
    var area = field.inset(4);
    if (area.w < 150 or area.h < 52) return;
    const font = &ui.fonts.legend;
    const header = area.cutTop(16);
    var buf: [48]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "PRE {d:.0}ms", .{pre * 1000}) catch "";
    ui.textIn(font, header, title, ui_style.vfd, .left, false);
    const range = std.fmt.bufPrint(&buf, "{d} BEATS", .{beats}) catch "";
    ui.textIn(font, header, range, ui_style.text_dim, .right, false);
    const labels = area.cutLeft(32);
    const values = area.cutRight(48);
    timeGrid(ui, area);
    const x0 = rulerX(area, pre, span);
    const names = [_]([]const u8){ "LOW", "MID", "8k", "HOLD" };
    const times = [_]f64{ rt * bass, rt, hf_rt, hold };
    const colors = [_]ui_style.Color{ PENS[2], PENS[0], PENS[1], ui_style.accent };
    const rows: usize = if (gated) 4 else 3;
    const h = @divFloor(area.h, @as(i32, @intCast(rows)));
    for (0..rows) |i| {
        const y = area.y + @as(i32, @intCast(i)) * h;
        const col = colors[i];
        const txt = std.fmt.bufPrint(&buf, "{d:.2}s", .{times[i]}) catch "";
        ui.textIn(font, Rect.xywh(labels.x, y, labels.w, h), names[i], col, .left, false);
        ui.textIn(font, Rect.xywh(values.x, y, values.w, h), txt, col, .right, false);
        const start = if (i == 3) area.x else x0;
        const end = rulerX(area, (if (i == 3) @as(f64, 0) else pre) + times[i], span);
        const mid = y + @divFloor(h, 2);
        ui.rect(Rect.xywh(start, mid - 2, @max(1, end - start), 4), col.alpha(165));
        ui.rect(Rect.xywh(end, mid - 4, 2, 8), col);
    }
}

fn drawResponseDisplay(self: *FyRawMachine, ui: *Ui, r: Rect) void {
    const sr: f64 = 48000.0;
    const field = ui.well(r, ui_style.well);
    if (field.w < 4 or field.h < 4) return;

    const hpf_on = (controlValueById(self, "eq-hpf-on") orelse 0.0) >= 0.5;
    const hpf = rbjHpf(controlValueById(self, "eq-hpf-hz") orelse 20.0, std.math.sqrt1_2, sr);
    const ls = rbjLowShelf(controlValueById(self, "eq-ls-hz") orelse 100.0, controlValueById(self, "eq-ls-db") orelse 0.0, sr);
    const p1 = rbjPeak(controlValueById(self, "eq-p1-hz") orelse 500.0, controlValueById(self, "eq-p1-db") orelse 0.0, controlValueById(self, "eq-p1-q") orelse 0.9, sr);
    const p2 = rbjPeak(controlValueById(self, "eq-p2-hz") orelse 3000.0, controlValueById(self, "eq-p2-db") orelse 0.0, controlValueById(self, "eq-p2-q") orelse 0.9, sr);
    const hs = rbjHighShelf(controlValueById(self, "eq-hs-hz") orelse 8000.0, controlValueById(self, "eq-hs-db") orelse 0.0, sr);

    ui.clip(field);
    defer ui.unclip();
    const grid = ui_style.vfd.alpha(26);
    // Horizontal grid: 0 dB centre (brighter) + ±9 dB lines.
    const mid_y = field.y + @divFloor(field.h, 2);
    ui.rect(Rect.xywh(field.x, mid_y, field.w, 1), ui_style.vfd.alpha(48));
    inline for (.{ -9.0, 9.0 }) |g| {
        const gy = field.y + @as(i32, @intFromFloat(@as(f32, @floatCast(0.5 - @as(f64, g) / (2.0 * EQ_DB_RANGE))) * @as(f32, @floatFromInt(field.h))));
        ui.rect(Rect.xywh(field.x, gy, field.w, 1), grid);
    }
    // Vertical decade lines at 100 / 1k / 10k Hz (log axis 20..20000).
    inline for (.{ 100.0, 1000.0, 10000.0 }) |fline| {
        const tx = std.math.log10(@as(f64, fline) / 20.0) / 3.0;
        ui.rect(Rect.xywh(field.x + @as(i32, @intFromFloat(@as(f32, @floatCast(tx)) * @as(f32, @floatFromInt(field.w)))), field.y, 1, field.h), grid);
    }

    const N: usize = 160;
    const fx: f32 = @floatFromInt(field.x);
    const fy: f32 = @floatFromInt(field.y);
    const fw: f32 = @floatFromInt(field.w);
    const fh: f32 = @floatFromInt(field.h);
    var prev: [2]f32 = .{ 0, 0 };
    for (0..N) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(N - 1));
        const f = 20.0 * std.math.pow(f64, 1000.0, t);
        var db: f64 = 0;
        if (hpf_on) db += biquadMagDb(hpf, f, sr);
        db += biquadMagDb(ls, f, sr);
        db += biquadMagDb(p1, f, sr);
        db += biquadMagDb(p2, f, sr);
        db += biquadMagDb(hs, f, sr);
        const yn = std.math.clamp(0.5 - db / (2.0 * EQ_DB_RANGE), 0.0, 1.0);
        const p = [2]f32{ fx + @as(f32, @floatCast(t)) * fw, fy + @as(f32, @floatCast(yn)) * fh };
        if (i > 0) ui.line(prev[0], prev[1], p[0], p[1], ui_style.vfd);
        prev = p;
    }
}

// ── Graphic EQ: spectrum analyser under the response curve ────────────
//
// The kernel (kernels/07-effects/geq.fy) writes its output into a host
// buffer ring. Each frame the panel windows the newest GRAPHIC_FFT samples
// of each channel, sums their power spectra and draws them as filled
// columns on a 20 Hz - 20 kHz log axis, with the band response computed
// from the controls on top and a handle per band: drag it across for the
// band's frequency, up and down for its gain.

const GEQ_BANDS = 8;
const GEQ_LO_HZ: f64 = 20.0;
const GEQ_DECADES: f64 = 3.0; // 20 Hz .. 20 kHz
const GEQ_DB_RANGE: f64 = 18.0; // the curve's half-range (gain is +-15)
const GEQ_GAIN_MAX: f64 = 15.0;
const GRAPHIC_FFT = 2048;
const GRAPHIC_COLS = 1024;
const SPEC_TOP_DB: f32 = 6.0;
const SPEC_FLOOR_DB: f32 = -84.0;
/// dB per octave around 1 kHz, so a mix's falling spectrum reads level.
const SPEC_TILT_DB: f64 = 3.0;
const SPEC_RELEASE_DB: f32 = 30.0; // per second
/// The write head standing still this long means the machine isn't
/// rendering (stopped, or idle-skipped): the analyser falls to silence.
const SPEC_STILL_S: f32 = 0.08;

const GraphicUi = struct {
    db: [GRAPHIC_COLS]f32 = @splat(SPEC_FLOOR_DB),
    last_wpos: f64 = -1,
    still: f32 = 0,
    // A band handle press: where it began, and whether it has moved far
    // enough to be a drag (a click without one toggles the band).
    press: [2]f32 = .{ 0, 0 },
    dragging: bool = false,
    re: [GRAPHIC_FFT]f64 = undefined,
    im: [GRAPHIC_FFT]f64 = undefined,
    pow: [GRAPHIC_FFT / 2 + 1]f64 = undefined,
};

/// Frequency at position t (0..1) across the graphic display, and back.
fn geqAxisHz(t: f64) f64 {
    return GEQ_LO_HZ * std.math.pow(f64, 10.0, GEQ_DECADES * t);
}

fn geqAxisT(hz: f64) f64 {
    return std.math.log10(@max(hz, 1e-3) / GEQ_LO_HZ) / GEQ_DECADES;
}

/// Butterworth stage Qs for the 48 dB cuts (geq.fy).
const GEQ_BW4 = [_]f64{ 0.5097955791041592, 0.6013448869350453, 0.8999762231364156, 2.5629154477415055 };

/// geq.fy's band types, in option order.
const GeqType = enum(u8) { lc48, lc12, lshelf, bell, notch, hshelf, hc12, hc48 };

/// One band's biquad stages for its type, as geq-block-prepare designs
/// them. Returns the stage count.
fn geqBandStages(out: *[4]Biquad, t: GeqType, fc: f64, db: f64, q: f64, adapt: bool, sr: f64) usize {
    switch (t) {
        .bell => out[0] = rbjPeak(fc, db, if (adapt) q * (1 + @abs(db) / 12.0) else q, sr),
        .lshelf => out[0] = rbjShelfQ(fc, db, q, sr, false),
        .hshelf => out[0] = rbjShelfQ(fc, db, q, sr, true),
        .notch => out[0] = rbjNotch(fc, q, sr),
        .lc12, .hc12 => out[0] = rbjCut(fc, q, sr, t == .hc12),
        .lc48, .hc48 => {
            for (GEQ_BW4, 0..) |bq, k| {
                out[k] = rbjCut(fc, if (k == 3) bq * q * std.math.sqrt2 else bq, sr, t == .hc48);
            }
            return 4;
        },
    }
    return 1;
}

/// Gain moves the bell and the shelves; the cuts and the notch ignore it.
fn geqTypeHasGain(t: GeqType) bool {
    return t == .bell or t == .lshelf or t == .hshelf;
}

/// RBJ shelf with a Q (0.71 is the S = 1 shelf).
fn rbjShelfQ(fc: f64, db: f64, q: f64, sr: f64, high: bool) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const a = std.math.pow(f64, 10.0, db / 40.0);
    const beta = 2.0 * @sqrt(a) * @sin(w) / (2.0 * q);
    const ap1 = a + 1.0;
    const am1 = a - 1.0;
    if (high) return .{
        .b0 = a * (ap1 + am1 * cw + beta),
        .b1 = -2 * a * (am1 + ap1 * cw),
        .b2 = a * (ap1 + am1 * cw - beta),
        .a0 = ap1 - am1 * cw + beta,
        .a1 = 2 * (am1 - ap1 * cw),
        .a2 = ap1 - am1 * cw - beta,
    };
    return .{
        .b0 = a * (ap1 - am1 * cw + beta),
        .b1 = 2 * a * (am1 - ap1 * cw),
        .b2 = a * (ap1 - am1 * cw - beta),
        .a0 = ap1 + am1 * cw + beta,
        .a1 = -2 * (am1 + ap1 * cw),
        .a2 = ap1 + am1 * cw - beta,
    };
}

/// RBJ high-pass (a LO CUT stage) or low-pass (HI CUT).
fn rbjCut(fc: f64, q: f64, sr: f64, lowpass: bool) Biquad {
    if (!lowpass) return rbjHpf(fc, q, sr);
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const alpha = @sin(w) / (2.0 * q);
    const omc = 1.0 - cw;
    return .{ .b0 = omc / 2.0, .b1 = omc, .b2 = omc / 2.0, .a0 = 1 + alpha, .a1 = -2 * cw, .a2 = 1 - alpha };
}

fn rbjNotch(fc: f64, q: f64, sr: f64) Biquad {
    const w = 2.0 * std.math.pi * fc / sr;
    const cw = @cos(w);
    const alpha = @sin(w) / (2.0 * q);
    return .{ .b0 = 1, .b1 = -2 * cw, .b2 = 1, .a0 = 1 + alpha, .a1 = -2 * cw, .a2 = 1 - alpha };
}

/// Sum both channels' Hann-windowed power spectra of the newest samples
/// in the ring into `g.pow` (per bin, scaled so a 0 dBFS sine reads 1).
/// False when there is no ring to read.
fn graphicSpectrum(self: *FyRawMachine, g: *GraphicUi, di: usize) bool {
    const n = GRAPHIC_FFT;
    const channels = self.display().graphics[di] orelse return false;
    @memset(g.pow[0..], 0);
    var chans: f64 = 0;
    for (channels) |samples| {
        if (samples.len < n) continue;
        for (0..n) |i| {
            const hann = 0.5 - 0.5 * @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
            g.re[i] = samples[i] * hann;
            g.im[i] = 0;
        }
        analysis.fft(g.re[0..], g.im[0..]);
        // Hann's coherent gain is 1/2: a full-scale sine peaks at n/4.
        const norm = 16.0 / @as(f64, @floatFromInt(n * n));
        for (g.pow[0..], 0..) |*p, k| p.* += (g.re[k] * g.re[k] + g.im[k] * g.im[k]) * norm;
        chans += 1;
    }
    if (chans > 1) for (g.pow[0..]) |*p| {
        p.* /= chans;
    };
    return chans > 0;
}

/// Spectrum level (dB, tilted) for the frequency span [f_lo, f_hi]: the
/// mean power of the bins inside it, or the level interpolated at its
/// centre where it holds fewer than two.
fn graphicSpanDb(g: *const GraphicUi, f_lo: f64, f_hi: f64, sr: f64) f32 {
    const bin_hz = sr / @as(f64, GRAPHIC_FFT);
    const last: f64 = @floatFromInt(GRAPHIC_FFT / 2);
    const b_lo = f_lo / bin_hz;
    const b_hi = f_hi / bin_hz;
    if (b_lo >= last) return SPEC_FLOOR_DB;
    var p: f64 = 0;
    if (b_hi - b_lo < 2.0) {
        const b = std.math.clamp((b_lo + b_hi) * 0.5, 0, last);
        const k: usize = @intFromFloat(@floor(b));
        const k1 = @min(k + 1, GRAPHIC_FFT / 2);
        const fr = b - @floor(b);
        p = g.pow[k] * (1 - fr) + g.pow[k1] * fr;
    } else {
        var k: usize = @intFromFloat(@ceil(b_lo));
        const k_end: usize = @intFromFloat(@min(@floor(b_hi), last));
        var n: f64 = 0;
        while (k <= k_end) : (k += 1) {
            p += g.pow[k];
            n += 1;
        }
        p /= @max(n, 1);
    }
    const fc = @sqrt(f_lo * f_hi);
    const db = 10.0 * std.math.log10(@max(p, 1e-14)) + SPEC_TILT_DB * std.math.log2(fc / 1000.0);
    return @floatCast(db);
}

fn drawGraphicDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const field = ui.well(r, ui_style.well);
    if (field.w < 16 or field.h < 16) return;
    const g = &self.graphic_ui;
    const sr = self.display().sr;
    const dt = ui.in.dt;
    ui.animate();

    // sources: "prefix,buffer"
    var parts = std.mem.splitScalar(u8, disp.sourceSlice(), ',');
    const prefix = std.mem.trim(u8, parts.next() orelse "", " ");
    const buf_name = std.mem.trim(u8, parts.next() orelse "", " ");
    var bi: ?usize = null;
    for (self.desc.buffers[0..self.desc.buffer_count], 0..) |*b, i| {
        if (std.mem.eql(u8, b.nameSlice(), buf_name)) bi = i;
    }
    const wpos_off = disp.offsets[0];

    // The analyser falls to silence once the machine stops rendering.
    const wpos = self.uiStateF64(0, wpos_off);
    if (wpos == g.last_wpos) g.still += dt else g.still = 0;
    g.last_wpos = wpos;
    const di = (@intFromPtr(disp) - @intFromPtr(&self.desc.displays[0])) / @sizeOf(Display);
    const live = g.still < SPEC_STILL_S and bi != null and graphicSpectrum(self, g, di);

    // The band response, from the controls (as geq-block-prepare would).
    const Band = struct { on: bool, t: GeqType, hz: f64, gain: f64 };
    var band_ctl: [GEQ_BANDS]Band = undefined;
    var stages: [GEQ_BANDS * 4]Biquad = undefined;
    var n_stages: usize = 0;
    const out_db = prefixedValue(self, prefix, "-out", 0);
    const adapt = prefixedValue(self, prefix, "-adapt", 1) >= 0.5;
    for (0..GEQ_BANDS) |i| {
        var nb: [12]u8 = undefined;
        const n1 = i + 1;
        const b = &band_ctl[i];
        b.on = prefixedValue(self, prefix, std.fmt.bufPrint(&nb, "-on{d}", .{n1}) catch "", 1) >= 0.5;
        b.t = @fromBackingInt(@intCast(@as(u8, @intFromFloat(std.math.clamp(@round(prefixedValue(self, prefix, std.fmt.bufPrint(&nb, "-t{d}", .{n1}) catch "", 3)), 0, 7)))));
        b.hz = std.math.clamp(prefixedValue(self, prefix, std.fmt.bufPrint(&nb, "-f{d}", .{n1}) catch "", 1000), 10, 22000);
        b.gain = prefixedValue(self, prefix, std.fmt.bufPrint(&nb, "-b{d}", .{n1}) catch "", 0);
        const q = std.math.clamp(prefixedValue(self, prefix, std.fmt.bufPrint(&nb, "-q{d}", .{n1}) catch "", 0.71), 0.1, 18);
        if (!b.on) continue;
        var bq: [4]Biquad = undefined;
        const n = geqBandStages(&bq, b.t, b.hz, b.gain, q, adapt, sr);
        @memcpy(stages[n_stages..][0..n], bq[0..n]);
        n_stages += n;
    }
    const bands = stages[0..n_stages];

    ui.clip(field);
    defer ui.unclip();
    const fx: f32 = @floatFromInt(field.x);
    const fy: f32 = @floatFromInt(field.y);
    const fh: f32 = @floatFromInt(field.h);
    const fwf: f64 = @floatFromInt(field.w);
    const curveY = struct {
        fn of(db: f64, top: f32, h: f32) f32 {
            return top + @as(f32, @floatCast(std.math.clamp(0.5 - db / (2.0 * GEQ_DB_RANGE), 0.0, 1.0))) * (h - 1);
        }
    };
    const specY = struct {
        fn of(db: f32, top: i32, h: i32) i32 {
            const frac = std.math.clamp((db - SPEC_FLOOR_DB) / (SPEC_TOP_DB - SPEC_FLOOR_DB), 0.0, 1.0);
            return top + h - @as(i32, @intFromFloat(@round(frac * @as(f32, @floatFromInt(h)))));
        }
    };

    // Spectrum: dim filled columns under a brighter edge.
    const cols: usize = @intCast(@min(field.w, GRAPHIC_COLS));
    const fill = ui_style.vfd.mix(ui_style.well, 0.9);
    const edge = ui_style.vfd.mix(ui_style.well, 0.62);
    for (0..cols) |x| {
        const xf: f64 = @floatFromInt(x);
        const target = if (live) graphicSpanDb(g, geqAxisHz(xf / fwf), geqAxisHz((xf + 1) / fwf), sr) else SPEC_FLOOR_DB;
        const d = &g.db[x];
        d.* = if (target >= d.*) target else @max(target, d.* - SPEC_RELEASE_DB * dt);
        const xi = field.x + @as(i32, @intCast(x));
        const top = specY.of(d.*, field.y, field.h);
        if (top < field.bottom()) {
            ui.rect(Rect.xywh(xi, top + 1, 1, field.bottom() - top - 1), fill);
            ui.rect(Rect.xywh(xi, top, 1, 1), edge);
        }
    }

    // Grid: the curve's 0 dB brighter, +-6 / +-12 dim; decades and their
    // halves across, 100 / 1K / 10K labelled.
    const grid = ui_style.vfd.alpha(24);
    ui.rect(Rect.xywh(field.x, @intFromFloat(curveY.of(0, fy, fh)), field.w, 1), ui_style.vfd.alpha(56));
    inline for (.{ -12.0, -6.0, 6.0, 12.0 }) |gl| {
        ui.rect(Rect.xywh(field.x, @intFromFloat(curveY.of(gl, fy, fh)), field.w, 1), grid);
    }
    const lab = ui_style.vfd.alpha(110);
    const lh = ui.fonts.legend.lineHeight();
    inline for (.{ 50.0, 100.0, 200.0, 500.0, 1000.0, 2000.0, 5000.0, 10000.0 }) |gf| {
        const gx = field.x + @as(i32, @intFromFloat(@as(f32, @floatCast(geqAxisT(gf) * fwf))));
        const major = gf == 100.0 or gf == 1000.0 or gf == 10000.0;
        ui.rect(Rect.xywh(gx, field.y, 1, field.h), if (major) ui_style.vfd.alpha(40) else grid);
        if (major and field.h >= 48) {
            const txt = if (gf == 100.0) "100" else if (gf == 1000.0) "1K" else "10K";
            _ = ui.text(&ui.fonts.legend, gx + 2, field.bottom() - lh - 1, txt, lab);
        }
    }
    if (field.h >= 64) {
        _ = ui.text(&ui.fonts.legend, field.x + 2, @as(i32, @intFromFloat(curveY.of(12, fy, fh))) - @divFloor(lh, 2), "+12", lab);
        _ = ui.text(&ui.fonts.legend, field.x + 2, @as(i32, @intFromFloat(curveY.of(-12, fy, fh))) - @divFloor(lh, 2), "-12", lab);
    }

    // The response curve, then a handle on each band's centre.
    const respDb = struct {
        fn at(bq: []const Biquad, f: f64, rate: f64, out: f64) f64 {
            var db = out;
            for (bq) |b| db += biquadMagDb(b, f, rate);
            return db;
        }
    };
    var prev: [2]f32 = .{ 0, 0 };
    var x: i32 = 0;
    while (x <= field.w) : (x += 2) {
        const t = @as(f64, @floatFromInt(x)) / fwf;
        const p = [2]f32{ fx + @as(f32, @floatFromInt(x)), curveY.of(respDb.at(bands, geqAxisHz(t), sr, out_db), fy, fh) };
        if (x > 0) ui.line(prev[0], prev[1], p[0], p[1], ui_style.vfd);
        prev = p;
    }
    // Handles: the band number at its frequency, on the curve for a band
    // with gain, on the 0 dB line otherwise. Drag across for FREQ, up and
    // down for GAIN; a click turns the band on or off.
    for (band_ctl, 0..) |b, i| {
        const has_gain = geqTypeHasGain(b.t);
        const hx: i32 = field.x + @as(i32, @intFromFloat(@as(f32, @floatCast(geqAxisT(b.hz) * fwf))));
        const hy: i32 = @intFromFloat(curveY.of(if (has_gain) b.gain else 0, fy, fh));
        const wid = ui.id(.{ "geqband", i });
        const hit = Rect.xywh(hx - 5, hy - 5, 11, 11);
        const beh = ui.behaviorEx(wid, hit, .{ .prio = 2 });
        var nb: [12]u8 = undefined;
        if (beh.pressed) {
            g.press = .{ ui.in.mx, ui.in.my };
            g.dragging = false;
        }
        if (beh.held and !g.dragging and @abs(ui.in.mx - g.press[0]) + @abs(ui.in.my - g.press[1]) > 3) g.dragging = true;
        if (beh.clicked and !g.dragging) {
            applyControlValue(self, std.fmt.bufPrint(&nb, "{s}-on{d}", .{ prefix, i + 1 }) catch "", if (b.on) 0 else 1);
        }
        if (beh.held and g.dragging) {
            const t = (ui.in.mx - fx) / @as(f32, @floatCast(fwf));
            const hz = std.math.clamp(geqAxisHz(std.math.clamp(t, 0, 1)), 20, 20000);
            applyControlValue(self, std.fmt.bufPrint(&nb, "{s}-f{d}", .{ prefix, i + 1 }) catch "", hz);
            var vb: [24]u8 = undefined;
            if (has_gain) {
                const yn = (ui.in.my - fy) / fh;
                const db = std.math.clamp((0.5 - @as(f64, yn)) * 2.0 * GEQ_DB_RANGE, -GEQ_GAIN_MAX, GEQ_GAIN_MAX);
                applyControlValue(self, std.fmt.bufPrint(&nb, "{s}-b{d}", .{ prefix, i + 1 }) catch "", db);
                ui.setTouch(std.fmt.bufPrint(&nb, "BAND {d}", .{i + 1}) catch "", std.fmt.bufPrint(&vb, "{d:.0} HZ {d:.1} DB", .{ hz, db }) catch "");
            } else {
                ui.setTouch(std.fmt.bufPrint(&nb, "BAND {d}", .{i + 1}) catch "", std.fmt.bufPrint(&vb, "{d:.0} HZ", .{hz}) catch "");
            }
        }
        const hot = ui.isHot(wid) or beh.held;
        if (hot) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_ALL, 2);
        const col = if (!b.on) ui_style.text_mute else if (hot) ui_style.text else ui_style.vfd_hi;
        const box = Rect.xywh(hx - 4, hy - 5, 9, 11);
        ui.rect(box, if (b.on) ui_style.well else ui_style.well.alpha(160));
        ui.rect(Rect.xywh(box.x, box.y, box.w, 1), col);
        ui.rect(Rect.xywh(box.x, box.bottom() - 1, box.w, 1), col);
        ui.rect(Rect.xywh(box.x, box.y, 1, box.h), col);
        ui.rect(Rect.xywh(box.right() - 1, box.y, 1, box.h), col);
        var db: [2]u8 = undefined;
        const digit = std.fmt.bufPrint(&db, "{d}", .{i + 1}) catch "";
        _ = ui.text(&ui.fonts.legend, box.x + 2, box.y + @divFloor(box.h - lh, 2), digit, col);
    }
}

// ── L2-style level / loudness meter ───────────────────────────────────
//
// Vertical full-scale meter (0 dB at top, -60 dB floor): per-channel input
// and output level bars, a gain-reduction band descending from the top, dB
// scale ticks, peak-hold lines, and LUFS (momentary/short-term/integrated)
// + output-peak numeric readouts. All log conversions happen here; the
// kernel stores only linear cells.

const METER_DB_FLOOR: f32 = -60.0;
const METER_GR_RANGE: f32 = 24.0; // dB of GR shown across the band height

const MeterUi = struct {
    // Smoothed display values (dB), fast attack / slow release.
    in_db: [2]f32 = .{ METER_DB_FLOOR, METER_DB_FLOOR },
    out_db: [2]f32 = .{ METER_DB_FLOOR, METER_DB_FLOOR },
    gr_db: f32 = 0,
    // Peak-hold (dB) with hold time then decay.
    in_hold: [2]f32 = .{ METER_DB_FLOOR, METER_DB_FLOOR },
    out_hold: [2]f32 = .{ METER_DB_FLOOR, METER_DB_FLOOR },
    gr_hold: f32 = 0,
    hold_age: f32 = 0,
    out_peak_db: f32 = METER_DB_FLOOR, // max output peak since last clear (clip readout)
    last_t: f64 = 0,
};

fn lin2db(x: f64) f32 {
    return @floatCast(20.0 * std.math.log10(@max(x, 1e-7)));
}

fn ms2lufs(ms: f64) f32 {
    return @floatCast(-0.691 + 10.0 * std.math.log10(@max(ms, 1e-12)));
}

// dB → y within [top, bottom], 0 dB at top, floor at bottom.
fn dbToY(db: f32, top: f32, bottom: f32) f32 {
    const frac = std.math.clamp((db - METER_DB_FLOOR) / (0.0 - METER_DB_FLOOR), 0.0, 1.0);
    return bottom - frac * (bottom - top);
}

/// Compressor/limiter display: IN pair | GR band | OUT pair (pro meters,
/// graduated on the output), then GR / output-peak / LUFS readouts.
fn drawMeterDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, disp: *const Display) void {
    const regions = self.display().regions;
    const r1: usize = if (regions > 1) 1 else 0;

    // Live linear cells (region 0 = L, region 1 = R).
    const gmin = @min(self.uiStateF64(0, disp.meterOffset(.gmin)), self.uiStateF64(r1, disp.meterOffset(.gmin)));
    const gr_now: f32 = -lin2db(@max(gmin, 1e-7));
    const in_lin = [2]f32{ @floatCast(self.uiStateF64(0, disp.meterOffset(.ipk))), @floatCast(self.uiStateF64(r1, disp.meterOffset(.ipk))) };
    const out_lin = [2]f32{ @floatCast(self.uiStateF64(0, disp.meterOffset(.opk))), @floatCast(self.uiStateF64(r1, disp.meterOffset(.opk))) };
    const msm = self.uiStateF64(0, disp.meterOffset(.msm)) + self.uiStateF64(r1, disp.meterOffset(.msm));
    const mss = self.uiStateF64(0, disp.meterOffset(.mss)) + self.uiStateF64(r1, disp.meterOffset(.mss));
    const msum = self.uiStateF64(0, disp.meterOffset(.msum)) + self.uiStateF64(r1, disp.meterOffset(.msum));
    const mn = @max(self.uiStateF64(0, disp.meterOffset(.mn)), 1.0);

    // GR ballistics + output-peak latch (the level bars use the Ui
    // meters' own ballistics).
    const st = &self.meter_ui;
    const dt = ui.in.dt;
    st.gr_db = if (gr_now >= st.gr_db) gr_now else @max(gr_now, st.gr_db - 60.0 * dt);
    if (gr_now > st.gr_hold) {
        st.gr_hold = gr_now;
        st.hold_age = 0;
    } else {
        st.hold_age += dt;
        if (st.hold_age > 1.5) st.gr_hold = @max(0, st.gr_hold - 18.0 * dt);
    }
    st.out_peak_db = @max(st.out_peak_db, @max(lin2db(out_lin[0]), lin2db(out_lin[1])));
    ui.animate();

    var area = r;
    const readouts = area.cutBottom(2 * ui_ctl.displayHeight(false));
    var graph = ui.well(area, ui_style.well).inset(2);
    // IN pair (bare) | 4 | GR 12 | 4 | OUT pair (with its 20px centre scale):
    // four equal bars share what's left.
    const in_w = @max(@divFloor(graph.w - 40, 2), 8);
    ui_ctl.meterStereo(ui, graph.cutLeft(in_w), "in", in_lin, in_lin, .{ .scale = .none });
    _ = graph.cutLeft(4);
    grBand(ui, graph.cutLeft(12), st.gr_db, st.gr_hold);
    _ = graph.cutLeft(4);
    ui_ctl.meterStereo(ui, graph, "out", out_lin, out_lin, .{});

    var b1: [48]u8 = undefined;
    const clip = st.out_peak_db > -0.05;
    const l1 = std.fmt.bufPrint(&b1, "GR {d:.1}  OUT {d:.1}", .{ st.gr_db, st.out_peak_db }) catch "";
    ui_ctl.display(ui, readouts.takeTop(ui_ctl.displayHeight(false)), l1, .{ .color = if (clip) ui_style.rec else ui_style.vfd });
    var b2: [56]u8 = undefined;
    const l2 = std.fmt.bufPrint(&b2, "M {d:.1} S {d:.1} I {d:.1} LU", .{ ms2lufs(msm), ms2lufs(mss), ms2lufs(msum / mn) }) catch "";
    var lr = readouts;
    _ = lr.cutTop(ui_ctl.displayHeight(false));
    ui_ctl.display(ui, lr, l2, .{});
}

/// Gain-reduction bargraph: red segments descend from the top, a bright
/// hold segment marks the recent maximum (METER_GR_RANGE dB full scale).
fn grBand(ui: *Ui, r: Rect, gr_db: f32, hold_db: f32) void {
    const inner = ui.well(r, ui_style.well);
    const n = @divFloor(inner.h, 3);
    if (n <= 0) return;
    const nf: f32 = @floatFromInt(n);
    const lit: i32 = @intFromFloat(@round(std.math.clamp(gr_db / METER_GR_RANGE, 0, 1) * nf));
    const hold_i = @as(i32, @intFromFloat(@round(std.math.clamp(hold_db / METER_GR_RANGE, 0, 1) * nf))) - 1;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        const col = if (i < lit) ui_style.rec else if (i == hold_i and hold_db > 0.05) ui_style.rec.mix(ui_style.text, 0.3) else ui_style.rec.mix(ui_style.well, 0.86);
        ui.rect(Rect.xywh(inner.x, inner.y + i * 3, inner.w, 2), col);
    }
}

/// The sample displays' title row: LOAD (the native picker hot-swaps the
/// sample) beside the file or selected zone's name, peak and length.
/// Returns the area below it.
fn waveHeader(self: *FyRawMachine, ui: *Ui, r: Rect, ai: usize) Rect {
    var area = r;
    var bar = area.cutTop(20);
    if (ui_ctl.button(ui, bar.cutRight(52), .{ "load", ai }, null, .{ .label = "LOAD", .flush = true })) {
        const picked = if (self.desc.assets[ai].keymap) native_dialog.openKeymap(self.alloc) else native_dialog.openAudioFile(self.alloc);
        if (picked catch null) |path| {
            defer self.alloc.free(path);
            _ = self.loadAssetRuntime(ai, path);
        }
    }
    const is_km = self.desc.assets[ai].keymap;
    const km = &self.asset_keymap[ai];
    if (is_km and km.count > 0 and std.mem.eql(u8, self.desc.assets[ai].nameSlice(), "smp")) {
        var wave = !self.map_view;
        var grid = self.map_view;
        if (ui_ctl.button(ui, bar.cutLeft(48), "wave-tab", &wave, .{ .label = "WAVE", .kind = .latch, .led = ui_style.vfd, .flush = true })) self.map_view = false;
        if (ui_ctl.button(ui, bar.cutLeft(44), "map-tab", &grid, .{ .label = "MAP", .kind = .latch, .led = ui_style.vfd, .flush = true })) self.map_view = true;
        if (ui_ctl.button(ui, bar.cutRight(84), "sampler-roll", null, .{ .label = self.gutter.label(), .flush = true, .touch_name = "PIANO ROLL", .touch_value = "AUTO / PIANO / NAMES" })) {
            self.gutter = self.gutter.next();
            self.rebuildLabels(ai);
        }
        if (km.count > 1) {
            const forward = ui_ctl.button(ui, bar.cutRight(24), "next-layer", null, .{ .label = ">", .flush = true, .touch_name = "NEXT ZONE" });
            const prev = ui_ctl.button(ui, bar.cutRight(24), "prev-layer", null, .{ .label = "<", .flush = true, .touch_name = "PREVIOUS ZONE" });
            if (forward or prev) {
                self.zone_sel = (self.zone_sel + if (forward) @as(usize, 1) else km.count - 1) % km.count;
                self.zone_follow = false;
                self.zone_follow_moved = true;
            }
        }
        if (self.map_view) {
            const zi = @min(self.zone_sel, km.count - 1);
            const z = self.mapped(km, zi);
            var mb: [128]u8 = undefined;
            ui_ctl.display(ui, bar, std.fmt.bufPrint(&mb, "{s}  RR {d:.0}/{d:.0}  {s}", .{ km.names[zi].slice(), z.rr_pos + 1, z.rr_len, if (z.trigger > 0) @as([]const u8, "RELEASE") else "ATTACK" }) catch km.names[zi].slice(), .{ .flush = true });
            return area;
        }
    }
    // A keymap shows its selected zone: name, peak and length in the bar,
    // the shape drawn to its own peak so quiet samples still read.
    if (is_km and km.count > 0 and self.wave_zone != self.zone_sel) {
        const zi = @min(self.zone_sel, km.count - 1);
        const smp = km.samples(km.zones[zi]);
        self.asset_cache[ai].deinit(self.alloc);
        self.asset_cache[ai] = .{};
        self.asset_cache[ai].build(self.alloc, smp) catch {};
        var pk: f64 = 0;
        for (smp) |x| pk = @max(pk, @abs(x));
        self.wave_peak = pk;
        self.wave_zone = self.zone_sel;
    }
    var lbuf: [96]u8 = undefined;
    const label = if (is_km and km.count > 0) blk: {
        const zi = @min(self.zone_sel, km.count - 1);
        const z = km.zones[zi];
        const pk_db = if (self.wave_peak > 0) 20 * std.math.log10(self.wave_peak) else -120;
        // a .VC zone has no rate of its own: it plays at the machine's
        break :blk if (z.sr > 0.5)
            std.fmt.bufPrint(&lbuf, "{s}  PK {d:.1} DB  {d:.2} S", .{ km.names[zi].slice(), pk_db, z.len / z.sr }) catch ""
        else
            std.fmt.bufPrint(&lbuf, "{s}  PK {d:.1} DB  {d} SMP", .{ km.names[zi].slice(), pk_db, @as(u64, @intFromFloat(z.len)) }) catch "";
    } else self.asset_label[ai][0..self.asset_label_len[ai]];
    ui_ctl.display(ui, bar, if (label.len > 0) label else "NO SAMPLE", .{ .flush = true });
    return area;
}

const WaveView = struct {
    left: f64 = 0,
    span: f64 = 1,

    fn x(self: WaveView, r: Rect, f: f64) i32 {
        return rulerX(r, f - self.left, self.span);
    }
    fn window(self: *WaveView, anchor: f64, zoom: f64, pan: f64, len: f64) void {
        const span = std.math.clamp(self.span * zoom, @min(1, 64 / len), 1);
        self.left = std.math.clamp(self.left + (self.span - span) * anchor + pan * span, 0, 1 - span);
        self.span = span;
    }
};

fn nearestCrossing(samples: []const f64, f: f64) f64 {
    if (samples.len < 2 or f <= 0 or f >= 1) return f;
    const len: f64 = @floatFromInt(samples.len);
    const i: usize = @intFromFloat(@round(f * len));
    for (0..257) |d| {
        for ([_]usize{ i -| d, i + d }) |k| {
            if (k == 0 or k >= samples.len) continue;
            const a = samples[k - 1];
            const b = samples[k];
            if (b == 0 or (a < 0) != (b < 0)) return @as(f64, @floatFromInt(k)) / len;
        }
    }
    return f;
}

fn drawSampleHeads(self: *FyRawMachine, ui: *Ui, area: Rect, start: f64, len: f64, view: WaveView) void {
    if (len <= 0) return;
    for (self.display().heads) |ph| {
        const f = (ph - start) / len;
        if (f >= view.left and f < view.left + view.span)
            ui.rect(Rect.xywh(view.x(area, f), area.y, 1, area.h), ui_style.text);
    }
}

fn drawWaveformDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, asset_name: []const u8) void {
    const ai = self.assetIndexByName(asset_name) orelse return;
    const area = waveHeader(self, ui, r, ai);
    if (self.map_view and std.mem.eql(u8, asset_name, "smp")) {
        const previous = self.zone_sel;
        if (ui.in.pressed and area.contains(ui.in.ix(), ui.in.iy())) self.zone_follow = false;
        if (self.map_editor.draw(ui, area, &self.asset_keymap[ai], &self.map_edits, &self.zone_sel, &self.zone_flash)) {
            self.zone_follow = false;
            self.publishMap(ai);
        }
        if (previous != self.zone_sel) {
            self.zone_follow = false;
            self.zone_follow_moved = true;
        }
        return;
    }
    var inner = ui.well(area, ui_style.well);
    const cache = &self.asset_cache[ai];
    if (inner.w < 2 or inner.h < 2 or cache.sample_count == 0) return;
    const km = &self.asset_keymap[ai];
    const edit = self.desc.assets[ai].keymap and km.count > 0;
    const z = if (edit) self.mapped(km, @min(self.zone_sel, km.count - 1)) else keymap.Zone{};
    const samples: []const f64 = if (edit) km.samples(z) else &.{};
    const view = &self.wave_view;
    const stop = controlValueById(self, "smp-stop") orelse 1;
    const begin = @min(stop, controlValueById(self, "smp-start") orelse 0);
    const mode = controlValueById(self, "smp-loop") orelse 1;
    const count = if (km.count == 1) controlValueById(self, "smp-slices") orelse 1 else 1;
    const shot = z.loop_mode == keymap.LOOP_ONESHOT;
    const loop = !shot and count == 1 and (mode == 2 or (mode == 0 and z.loop_mode == keymap.LOOP_ON));
    const file = mode == 0 and z.loop_end > z.loop_start;
    const len = @max(1, z.len);
    const ls = @min(@max(0, stop - 1 / len), if (file) z.loop_start / len else controlValueById(self, "smp-loop-start") orelse 0);
    const le = @max(ls + 1 / len, @min(stop, if (file) z.loop_end / len else controlValueById(self, "smp-loop-end") orelse 1));
    const fade = @min((le - ls) / 2, (controlValueById(self, "smp-xfade") orelse 0) * (if (z.sr > 0) z.sr else 24000) / len);
    if (edit and inner.h > 32) {
        var bar = inner.cutBottom(18);
        if (ui_ctl.button(ui, bar.cutRight(40), .{ "fit", ai }, null, .{ .label = "FIT", .flush = true })) view.* = .{};
        if (ui_ctl.button(ui, bar.cutRight(20), "wave-plus", null, .{ .label = "+", .flush = true })) view.window(0.5, 0.5, 0, len);
        if (ui_ctl.button(ui, bar.cutRight(20), "wave-minus", null, .{ .label = "-", .flush = true })) view.window(0.5, 2, 0, len);
        _ = ui_ctl.button(ui, bar.cutRight(48), .{ "snap", ai }, &self.wave_snap, .{ .label = "ZERO", .kind = .latch, .flush = true });
        const label = if (count > 1) "SLICE C4" else if (shot) "ONE SHOT" else if (!loop) "LOOP OFF" else if (file) "FILE LOOP" else "LOOP";
        var buf: [100]u8 = undefined;
        const ms = len * 1000 / (if (z.sr > 0) z.sr else 24000);
        const info = if (loop) std.fmt.bufPrint(&buf, " {s}  {d:.1} - {d:.1} MS   XFADE {d:.1} MS   {d:.1}x", .{ label, ls * ms, le * ms, fade * ms, 1 / view.span }) catch "" else std.fmt.bufPrint(&buf, " {s}   {d:.1} - {d:.1}%   VEL {d:.0}-{d:.0}   {d:.1}x", .{ label, 100 * (if (loop) ls else begin), 100 * (if (loop) le else stop), z.lo_vel, z.hi_vel, 1 / view.span }) catch "";
        ui.textIn(&ui.fonts.legend, bar, info, ui_style.text_dim, .left, true);
    }
    if (edit and inner.contains(ui.in.ix(), ui.in.iy())) {
        const anchor = (ui.in.mx - @as(f32, @floatFromInt(inner.x))) / @as(f32, @floatFromInt(inner.w));
        if (view.span < 1 or timeline.pinch != 0) ui.sample_pan = true;
        if (!ui.in.down) view.window(anchor, 1.0 / timeline.pinchFactor(), timeline.panPixels(ui.in.wheel_x, ui.in.wheel_y) / @as(f32, @floatFromInt(inner.w)), len);
    }
    ui.clip(inner);
    defer ui.unclip();
    const mid = inner.y + @divFloor(inner.h, 2);
    ui.rect(Rect.xywh(inner.x, mid, inner.w, 1), ui_style.vfd.alpha(50));
    if (loop) {
        const x0 = view.x(inner, ls);
        const x1 = view.x(inner, le);
        ui.rect(Rect.xywh(x0, inner.y, x1 - x0, inner.h), ui_style.mod.alpha(32));
        if (fade > 0) {
            const x2 = view.x(inner, le - fade);
            ui.rect(Rect.xywh(x2, inner.y, x1 - x2, inner.h), ui_style.mod.alpha(65));
            ui.rect(Rect.xywh(x0, inner.y, view.x(inner, ls + fade) - x0, inner.h), ui_style.mod.alpha(65));
        }
    }
    const total: f64 = @floatFromInt(cache.sample_count);
    const spp = total * view.span / @as(f64, @floatFromInt(inner.w));
    const norm: f32 = if (edit and self.wave_peak > 1e-6) @floatCast(1 / self.wave_peak) else 1;
    const hh: f32 = @as(f32, @floatFromInt(inner.h)) / 2;
    const half = hh * norm * 0.95;
    var px: i32 = 0;
    while (px < inner.w) : (px += 1) {
        const s0 = view.left * total + @as(f64, @floatFromInt(px)) * spp;
        const p = if (edit and spp < 64 and samples.len > 0) blk: {
            const lo = @min(samples.len - 1, @as(usize, @intFromFloat(s0)));
            const hi = @min(samples.len, @as(usize, @intFromFloat(@ceil(s0 + spp))) + 1);
            var mn = samples[lo];
            var mx = mn;
            for (samples[lo..hi]) |a| {
                mn = @min(mn, a);
                mx = @max(mx, a);
            }
            break :blk waveform.Peak{ .min = @floatCast(mn), .max = @floatCast(mx) };
        } else cache.rangePeak(s0, s0 + spp, spp);
        const y0: i32 = @intFromFloat(@round(hh - std.math.clamp(p.max * half, -hh, hh)));
        const y1: i32 = @intFromFloat(@round(hh - std.math.clamp(p.min * half, -hh, hh)));
        const active = s0 >= begin * total and s0 < stop * total;
        const col = if (!active) ui_style.vfd.alpha(60) else if (edit and spp >= 64) ui_style.vfd.alpha(166) else ui_style.vfd;
        ui.rect(Rect.xywh(inner.x + px, inner.y + @min(y0, y1), 1, @as(i32, @intCast(@abs(y1 - y0))) + 1), col);
        if (edit and spp >= 64 and active) {
            ui.rect(Rect.xywh(inner.x + px, inner.y + y0, 1, 1), ui_style.vfd_hi);
            ui.rect(Rect.xywh(inner.x + px, inner.y + y1, 1, 1), ui_style.vfd);
        }
    }
    if (!edit) return;
    // At overview scale, outline the peaks and mark time divisions.
    if (spp >= 64) {
        for (1..10) |i| {
            const x = inner.x + @divFloor(inner.w * @as(i32, @intCast(i)), 10);
            ui.rect(Rect.xywh(x, inner.y, 1, inner.h), ui_style.well.alpha(60));
        }
        ui.rect(Rect.xywh(inner.x, mid, inner.w, 1), ui_style.well.alpha(110));
    }
    var k: f64 = 1;
    while (k < count) : (k += 1) {
        const f = begin + (stop - begin) * k / count;
        if (f > view.left and f < view.left + view.span) ui.rect(Rect.xywh(view.x(inner, f), inner.y, 1, inner.h), ui_style.mod);
    }
    drawSampleHeads(self, ui, inner, z.start, len, view.*);
    drawMarker(self, ui, inner, samples, "smp-start", begin, 0, stop, false, false);
    drawMarker(self, ui, inner, samples, "smp-stop", stop, begin, 1, false, false);
    if (loop) {
        // Separate the crossfade grip from the loop end even at zero.
        const grip = view.x(inner, le - fade);
        const id = ui.id("wave-xfade");
        const handle = Rect.xywh(grip - 9, mid - 5, 10, 11);
        const b = ui.behaviorEx(id, handle, .{ .prio = 3 });
        if (b.held) {
            const pos = view.left + view.span * (ui.in.mx + 4 - @as(f32, @floatFromInt(inner.x))) / @as(f32, @floatFromInt(inner.w - 1));
            applyControlValue(self, "smp-xfade", std.math.clamp(@min(le - pos, (le - ls) / 2) * len / (if (z.sr > 0) z.sr else 24000), 0, 0.25));
        }
        if (ui.isHot(id) or b.held) {
            ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 4);
            ui.setTouch("LOOP CROSSFADE", "DRAG LEFT");
        }
        ui.rect(handle, ui_style.well);
        ui.rect(handle.inset(2), ui_style.mod);
        drawMarker(self, ui, inner, samples, "smp-loop-start", ls, 0, @max(0, le - 1 / len), true, file);
        drawMarker(self, ui, inner, samples, "smp-loop-end", le, @min(stop, ls + 1 / len), stop, true, file);
    }
}

// Mirror cmi-address in kernels/06-voices/cmi.fy for the RAM preview.
fn segmentAddress(edit: usize, j: i32, first: i32, limit: i32) i32 {
    if (j < first or j >= limit) return j;
    const offset = @mod(j - first, 128);
    return switch (edit) {
        1 => first + limit - 1 - j,
        2 => @min(j - offset + 128, limit) - 1 - offset,
        3 => if (j - @mod(j - first, 256) + 256 <= limit) first + ((j - first) ^ 128) else j,
        4 => first + offset,
        else => j,
    };
}

/// A CMI voice's RAM as the machine holds it (docs/17): the selected zone
/// at RATE (`cmi-rate`), 16,384 samples, drawn as 128 segments, with the
/// loop span (`cmi-loop-start` .. `cmi-loop-end`, lit while `cmi-loop` is
/// on) and the START segment (`cmi-start`). The three markers drag, in
/// whole segments.
fn drawSegmentDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, asset_name: []const u8) void {
    const ai = self.assetIndexByName(asset_name) orelse return;
    const area = waveHeader(self, ui, r, ai);
    var inner = ui.well(area, ui_style.well);
    if (inner.w < 2 or inner.h < 2) return;
    ui.clip(inner);
    defer ui.unclip();
    const footer = inner.cutBottom(if (inner.h > 32) 16 else 0);
    const km = &self.asset_keymap[ai];
    if (km.count == 0) return;
    const z = km.zones[@min(self.zone_sel, km.count - 1)];
    const edit: usize = @intFromFloat(controlValueById(self, "cmi-edit") orelse 0);
    const rate = controlValueById(self, "cmi-rate") orelse 24000;
    const ls: i32 = @intFromFloat(controlValueById(self, "cmi-loop-start") orelse 0);
    const le: i32 = @intFromFloat(controlValueById(self, "cmi-loop-end") orelse 127);
    const st: i32 = @intFromFloat(controlValueById(self, "cmi-start") orelse 0);
    const loop_on = (controlValueById(self, "cmi-loop") orelse 0) > 0.5;

    // The RAM: source samples per stored one, and how many segments hold sound.
    const zsr = if (z.sr > 0.5) z.sr else rate;
    const kr = std.math.clamp(@min(rate, zsr) / zsr, 0.001, 1);
    const bytes: i32 = @intFromFloat(@floor(@min(z.len * kr, 16384)));
    const used = @divFloor(bytes + 127, 128);
    const first = ls * 128;
    const limit = @min(bytes, (le + 1) * 128);
    const valid = limit > first;
    const segX = struct {
        fn at(in: Rect, seg: i32) i32 {
            return in.x + @divFloor(in.w * seg, 128);
        }
    }.at;

    // loop span, grid
    ui.rect(Rect.xywh(segX(inner, ls), inner.y, @max(1, segX(inner, le + 1) - segX(inner, ls)), inner.h), ui_style.mod.alpha(if (valid and (loop_on or edit != 0)) 46 else 14));
    if (used < 128) ui.rect(Rect.xywh(segX(inner, used), inner.y, inner.right() - segX(inner, used), inner.h), ui_style.chassis.alpha(90));
    var g: i32 = 0;
    while (g <= 128) : (g += 1) {
        const x = segX(inner, g);
        if (@mod(g, 16) == 0) ui.rect(Rect.xywh(x, inner.y, 1, inner.h), ui_style.text_mute.alpha(50)) else ui.rect(Rect.xywh(x, inner.bottom() - 2, 1, 2), ui_style.text_mute.alpha(70));
    }
    const mid = inner.y + @divFloor(inner.h, 2);
    ui.rect(Rect.xywh(inner.x, mid, inner.w, 1), ui_style.vfd.alpha(40));

    // Draw the byte stream in playback order, bounded to one 16 KiB card.
    // The sample pool stays untouched when EDIT changes.
    const samples = km.samples(z);
    if (bytes > 0 and samples.len > 0) {
        const gain = if (self.wave_peak > 1e-6) 0.46 * @as(f64, @floatFromInt(inner.h)) / self.wave_peak else 1;
        var px: i32 = 0;
        while (px < inner.w) : (px += 1) {
            var j = @divFloor(px * 16384, inner.w);
            if (j >= bytes) break;
            const end = @min(bytes, @divFloor((px + 1) * 16384, inner.w));
            var mn: f64 = 1e30;
            var mx: f64 = -1e30;
            while (j < end) : (j += 1) {
                const address = segmentAddress(edit, j, first, limit);
                const idx: usize = @intFromFloat(@as(f64, @floatFromInt(address)) / kr);
                const sample = samples[@min(idx, samples.len - 1)];
                mn = @min(mn, sample);
                mx = @max(mx, sample);
            }
            const top = mid - @as(i32, @intFromFloat(@round(mx * gain)));
            const bottom = mid - @as(i32, @intFromFloat(@round(mn * gain)));
            ui.rect(Rect.xywh(inner.x + px, top, 1, bottom - top + 1), ui_style.vfd);
        }
        drawSampleHeads(self, ui, inner, z.start, 16384 / kr, .{});
    }

    // markers: drag in whole segments
    const Mk = struct { id: []const u8, seg: i32, edge: i32, col: ui_style.Color };
    const marks = [_]Mk{
        .{ .id = "cmi-loop-start", .seg = ls, .edge = 0, .col = ui_style.mod },
        .{ .id = "cmi-loop-end", .seg = le, .edge = 1, .col = ui_style.mod },
        .{ .id = "cmi-start", .seg = st, .edge = 0, .col = ui_style.play },
    };
    for (marks, 0..) |m, mi| {
        const x = @min(inner.right() - 1, segX(inner, m.seg + m.edge));
        const wid = ui.id(.{ "segmark", mi });
        const half = @divFloor(inner.h, 2);
        const b = ui.behaviorEx(wid, Rect.xywh(x - 4, if (mi == 2) inner.y + half else inner.y, 9, half), .{ .prio = @intCast(1 + mi) });
        if (b.held) {
            const f = (ui.in.mx - @as(f32, @floatFromInt(inner.x))) / @as(f32, @floatFromInt(inner.w));
            const seg: i32 = @intFromFloat(std.math.clamp(@round(f * 128), 0, 128));
            const v: i32 = switch (mi) {
                0 => @min(seg, le),
                1 => @max(seg - 1, ls),
                else => @min(seg, 127),
            };
            applyControlValue(self, m.id, @floatFromInt(@min(v, 127)));
        }
        const hot = ui.isHot(wid) or b.held;
        if (hot) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 2);
        ui.rect(Rect.xywh(x, inner.y, if (hot) 2 else 1, inner.h), m.col);
        if (mi == 2) ui.rect(Rect.xywh(x - 3, inner.bottom() - 4, 7, 4), m.col) else ui.rect(Rect.xywh(x - 3, inner.y, 7, 4), m.col);
    }
    const modes = [_][]const u8{ "PLAY", "REVERSE", "FLIP EACH", "SWAP PAIRS", "HOLD FIRST" };
    var buf: [100]u8 = undefined;
    const info = std.fmt.bufPrint(&buf, " {s}   {d}-{d}   {s}   START {d}   RAM {d}/128   {d:.0} MS{s}", .{ modes[@min(edit, 4)], ls, le, if (!valid) "EMPTY" else if (loop_on) "LOOP" else "ONCE", st, used, @as(f64, @floatFromInt(bytes)) * 1000 / @min(rate, zsr), if (z.len * kr >= 16385) "  TRUNC" else "" }) catch "";
    if (footer.h > 0) ui.textIn(&ui.fonts.legend, footer, info, ui_style.text_dim, .left, true);
}

/// Zone list of a keymap: one row per zone (a light that flashes when it
/// plays, its key or key range, its name), click to select, wheel to
/// scroll; the selected zone's LEVEL / TUNE / DECAY / TONE knobs below,
/// FOLLOW to select whatever plays.
fn drawZoneDisplay(self: *FyRawMachine, ui: *Ui, r: Rect, asset_name: []const u8) void {
    const ai = self.assetIndexByName(asset_name) orelse return;
    zoneMenuTick(self, ai); // before the keymap is read: it may reload it
    const km = &self.asset_keymap[ai];
    const n = km.count;
    if (n == 0) return;
    if (self.zone_sel >= n) self.zone_sel = 0;
    const e = &self.zone_edits;

    // Hit lights and FOLLOW, from what the voices wrote.
    for (0..n) |i| {
        if (e.hit[i] != self.zone_hit_seen[i]) {
            self.zone_hit_seen[i] = e.hit[i];
            self.zone_flash[i] = 1;
        } else self.zone_flash[i] *= 0.88;
    }
    if (e.last != self.zone_last_seen) {
        self.zone_last_seen = e.last;
        if (self.zone_follow and e.last >= 0 and e.last < @as(f64, @floatFromInt(n))) {
            self.zone_sel = @intFromFloat(e.last);
            self.zone_follow_moved = true;
        }
    }

    var area = r;
    var bar = area.cutTop(20);
    var follow = self.zone_follow;
    if (ui_ctl.button(ui, bar.cutRight(60), .{ "zfollow", ai }, &follow, .{ .label = "FOLLOW", .flush = true })) self.zone_follow = follow;
    var tbuf: [32]u8 = undefined;
    const nrows = self.zone_row_count;
    if (nrows == 0) return;
    const sel_row: usize = self.zone_row_of[self.zone_sel];
    ui_ctl.display(ui, bar, if (nrows == n)
        std.fmt.bufPrint(&tbuf, "{d} ZONES", .{n}) catch ""
    else
        std.fmt.bufPrint(&tbuf, "{d} SOUNDS / {d}", .{ nrows, n }) catch "", .{ .flush = true });

    // Knob row for the selected zone.
    const cell = ui_ctl.knobCell(.s, true);
    const knobs = area.cutBottom(cell[1] + 2);
    const list = ui.well(area, ui_style.well);
    if (list.h < 4) return;

    const ROW: i32 = 12;
    const rows: usize = @intCast(@max(@divFloor(list.h, ROW), 1));
    if (list.contains(ui.in.ix(), ui.in.iy()) and ui.in.wheel_y != 0) {
        const d: i32 = if (ui.in.wheel_y > 0) -1 else 1;
        const top: i32 = @as(i32, @intCast(self.zone_scroll)) + d;
        self.zone_scroll = @intCast(std.math.clamp(top, 0, @as(i32, @intCast(nrows -| rows))));
    }
    if (self.zone_follow_moved) {
        // keep a row picked by FOLLOW in view
        if (sel_row < self.zone_scroll) self.zone_scroll = sel_row;
        if (sel_row >= self.zone_scroll + rows) self.zone_scroll = sel_row + 1 - rows;
        self.zone_follow_moved = false;
    }
    ui.clip(list);
    var r_i = self.zone_scroll;
    while (r_i < nrows and r_i < self.zone_scroll + rows) : (r_i += 1) {
        const i: usize = self.zone_row_first[r_i];
        const y = list.y + @as(i32, @intCast(r_i - self.zone_scroll)) * ROW;
        const row = Rect.xywh(list.x, y, list.w, ROW);
        const b = ui.behavior(ui.id(.{ "zrow", ai, r_i }), row, false);
        if (b.pressed) {
            self.zone_sel = i;
            self.zone_follow = false;
        }
        if (ui.in.right_pressed and row.contains(ui.in.ix(), ui.in.iy()) and !ui_menu.active()) {
            self.zone_sel = i;
            self.zone_ctx = i;
            ui_menu.openAt(zoneMenuKey(self), ui.in.ix(), ui.in.iy());
        }
        const sel = r_i == sel_row;
        if (sel) ui.rect(row, ui_style.vfd.alpha(36));
        // the row's light and key span cover all its zones
        var fl: f32 = 0;
        var lo_k: f64 = 127;
        var hi_k: f64 = 0;
        for (0..n) |zz| if (self.zone_row_of[zz] == r_i) {
            fl = @max(fl, self.zone_flash[zz]);
            lo_k = @min(lo_k, self.mapped(km, zz).lo_key);
            hi_k = @max(hi_k, self.mapped(km, zz).hi_key);
        };
        ui.rect(Rect.xywh(row.x + 3, y + 4, 4, 4), if (fl > 0.05) ui_style.vfd.alpha(@intFromFloat(60 + 195 * fl)) else ui_style.vfd.alpha(30));
        const z = km.zones[i];
        var kb: [16]u8 = undefined;
        var ka: [4]u8 = undefined;
        var kz: [4]u8 = undefined;
        const keys = if (lo_k == hi_k)
            keyName(&ka, lo_k)
        else
            std.fmt.bufPrint(&kb, "{s}-{s}", .{ keyName(&ka, lo_k), keyName(&kz, hi_k) }) catch "";
        const col = if (sel) ui_style.vfd else ui_style.vfd.alpha(170);
        ui.textIn(&ui.fonts.legend, Rect.xywh(row.x + 10, y, 48, ROW), keys, col, .left, true);
        ui.textIn(&ui.fonts.legend, Rect.xywh(row.x + 60, y, row.w - 62, ROW), km.names[i].slice(), col, .left, true);
        // choke group tag, then an edited zone's level change
        const cg = cutGroup(e.cut[i], z);
        if (cg > 0) {
            var gb: [8]u8 = undefined;
            ui.textIn(&ui.fonts.legend, Rect.xywh(row.right() - 62, y, 20, ROW), std.fmt.bufPrint(&gb, "G{d}", .{@as(i32, @intFromFloat(cg))}) catch "", col, .right, true);
        }
        if (self.zone_derive.isReversed(km.names[i].slice()))
            ui.textIn(&ui.fonts.legend, Rect.xywh(row.right() - 90, y, 26, ROW), "REV", col, .right, true);
        if (e.level[i] != 0) {
            var lb: [12]u8 = undefined;
            ui.textIn(&ui.fonts.legend, Rect.xywh(row.right() - 40, y, 38, ROW), std.fmt.bufPrint(&lb, "{d:.1}", .{e.level[i]}) catch "", col, .right, true);
        }
    }
    ui.unclip();

    // LEVEL -24..+12 dB · TUNE ±24 st · DECAY off..8 s · TONE ±4 oct · CUT
    const zi = self.zone_sel;
    const kw = @divFloor(knobs.w, 5);
    var edited = false;
    const Spec = struct { label: []const u8, lo: f64, hi: f64, v: *f64, exp: bool };
    const specs = [_]Spec{
        .{ .label = "LEVEL", .lo = -24, .hi = 12, .v = &e.level[zi], .exp = false },
        .{ .label = "TUNE", .lo = -24, .hi = 24, .v = &e.tune[zi], .exp = false },
        .{ .label = "DECAY", .lo = 0, .hi = 8, .v = &e.decay[zi], .exp = true },
        .{ .label = "TONE", .lo = -4, .hi = 4, .v = &e.tone[zi], .exp = false },
    };
    for (specs, 0..) |sp, k| {
        const kr = Rect.xywh(knobs.x + @as(i32, @intCast(k)) * kw, knobs.y, kw, knobs.h);
        const span = sp.hi - sp.lo;
        // DECAY: 0 is off; the rest of the travel is 20 ms..8 s, exponential.
        var norm: f32 = if (sp.exp)
            (if (sp.v.* <= 0) 0 else @floatCast(0.05 + 0.95 * std.math.log2(sp.v.* / 0.02) / std.math.log2(sp.hi / 0.02)))
        else
            @floatCast((sp.v.* - sp.lo) / span);
        const def: f32 = if (sp.exp) 0 else @floatCast(-sp.lo / span);
        var rb: [16]u8 = undefined;
        const readout = if (sp.exp and sp.v.* <= 0)
            "OFF"
        else
            std.fmt.bufPrint(&rb, "{d:.1}", .{sp.v.*}) catch "";
        if (ui_ctl.knob(ui, kr, .{ "zknob", ai, k }, &norm, .{ .size = .s, .label = sp.label, .default = def, .readout = readout, .variant = if (sp.exp) .plain else .bipolar })) {
            sp.v.* = if (sp.exp)
                (if (norm < 0.05) 0 else 0.02 * std.math.pow(f64, sp.hi / 0.02, (norm - 0.05) / 0.95))
            else
                sp.lo + span * norm;
            edited = true;
        }
    }
    // CUT: the pack's choke (SFZ group/off_by, the kit's hats), none, or a
    // group 1..8 that the zone both joins and is cut by.
    {
        const kr = Rect.xywh(knobs.x + 4 * kw, knobs.y, knobs.w - 4 * kw, knobs.h);
        const steps: f32 = CUT_MAX;
        var norm: f32 = @floatCast(e.cut[zi] / CUT_MAX);
        var rb: [16]u8 = undefined;
        const readout = cutName(&rb, e.cut[zi], km.zones[zi]);
        if (ui_ctl.knob(ui, kr, .{ "zknob", ai, @as(usize, 4) }, &norm, .{ .size = .s, .label = "CUT", .variant = .stepped, .steps = CUT_MAX + 1, .readout = readout })) {
            e.cut[zi] = @round(norm * steps);
            edited = true;
        }
    }
    // the row is one sound: its layers and round robins take the edit
    if (edited) for (0..n) |zz| if (zz != zi and self.zone_row_of[zz] == self.zone_row_of[zi]) {
        e.level[zz] = e.level[zi];
        e.tune[zz] = e.tune[zi];
        e.decay[zz] = e.decay[zi];
        e.tone[zz] = e.tone[zi];
        e.cut[zz] = e.cut[zi];
    };
}

fn zoneMenuKey(self: *const FyRawMachine) u64 {
    return @as(u64, @intFromPtr(self)) ^ 0x2073_2073_0000_0002;
}

const ZONE_DUPLICATE: u32 = 1;
const ZONE_REVERSE: u32 = 2;
const ZONE_REMOVE_COPY: u32 = 3;

/// A zone row's menu: copy the sound onto the nearest free key, play it
/// backwards, or remove a copy.
fn zoneMenuTick(self: *FyRawMachine, ai: usize) void {
    const key = zoneMenuKey(self);
    if (!ui_menu.isOpen(key)) return;
    const km = &self.asset_keymap[ai];
    if (self.zone_ctx >= km.count) return;
    const zi = self.zone_ctx;
    const name = km.names[zi];
    const z = km.zones[zi];
    const one_key = z.lo_key == z.hi_key;
    const free = if (one_key) keymap.freeKey(km, @intFromFloat(std.math.clamp(z.lo_key, 0, 127))) else null;
    var dup_buf: [32]u8 = undefined;
    var kn: [4]u8 = undefined;
    const dup_label = if (free) |k|
        std.fmt.bufPrint(&dup_buf, "Duplicate to {s}", .{keyName(&kn, @floatFromInt(k))}) catch "Duplicate"
    else
        "Duplicate";
    const d = &self.zone_derive;
    const rev = d.isReversed(name.slice());
    const is_copy = d.copyIndex(name.slice()) != null;
    const items = [_]ui_menu.Item{
        .{ .label = dup_label, .id = ZONE_DUPLICATE, .enabled = free != null and km.count < keymap.MAX_ZONES and d.copy_n < keymap.MAX_DERIVED },
        .{ .label = if (rev) "Play forward" else "Reverse", .id = ZONE_REVERSE, .enabled = rev or d.rev_n < keymap.MAX_DERIVED },
        .{ .separator = true },
        .{ .label = "Remove copy", .id = ZONE_REMOVE_COPY, .enabled = is_copy },
    };
    const picked = ui_menu.pick(key, &items) orelse return;
    switch (picked) {
        ZONE_DUPLICATE => {
            const k = free orelse return;
            var nb: [keymap.NAME_MAX]u8 = undefined;
            const copy_name = uniqueZoneName(km, d, &nb, name.slice());
            d.addCopy(copy_name, name.slice(), k);
            self.rederive(ai);
            // the copy starts as the sound it copies
            const e = &self.zone_edits;
            for (self.asset_keymap[ai].names, 0..) |nm, i| if (std.mem.eql(u8, nm.slice(), copy_name)) {
                e.level[i] = e.level[zi];
                e.tune[i] = e.tune[zi];
                e.decay[i] = e.decay[zi];
                e.tone[i] = e.tone[zi];
                e.cut[i] = e.cut[zi];
            };
            self.selectZoneNamed(ai, copy_name);
        },
        ZONE_REVERSE => {
            d.setReversed(name.slice(), !rev);
            self.rederive(ai);
        },
        ZONE_REMOVE_COPY => {
            d.removeCopy(name.slice());
            self.rederive(ai);
        },
        else => {},
    }
}

/// "<name> 2", "<name> 3", …: the first no zone or copy has, cut to fit.
fn uniqueZoneName(km: *const keymap.Keymap, d: *const keymap.Derive, buf: []u8, base: []const u8) []const u8 {
    var n: usize = 2;
    while (n < 1000) : (n += 1) {
        var sb: [8]u8 = undefined;
        const suffix = std.fmt.bufPrint(&sb, " {d}", .{n}) catch return base;
        const keep = @min(base.len, buf.len - suffix.len);
        @memcpy(buf[0..keep], base[0..keep]);
        @memcpy(buf[keep..][0..suffix.len], suffix);
        const cand = buf[0 .. keep + suffix.len];
        const taken = for (km.names) |nm| {
            if (std.mem.eql(u8, nm.slice(), cand)) break true;
        } else d.copyIndex(cand) != null;
        if (!taken) return cand;
    }
    return base;
}

/// CUT edit steps: 0 the pack's choke, 1 none, n+1 group n.
const CUT_MAX = 9;

/// The zone's choke group as the pack or the CUT edit sets it (0 = none).
fn cutGroup(cut: f64, z: keymap.Zone) f64 {
    return if (cut > 0.5) cut - 1 else z.group;
}

fn cutName(buf: []u8, cut: f64, z: keymap.Zone) []const u8 {
    if (cut > 0.5 and cut < 1.5) return "OFF";
    const g = cutGroup(cut, z);
    if (cut < 0.5) {
        if (g <= 0 and z.off_by <= 0) return "PACK";
        return std.fmt.bufPrint(buf, "PK {d}", .{@as(i32, @intFromFloat(if (g > 0) g else z.off_by))}) catch "";
    }
    return std.fmt.bufPrint(buf, "G{d}", .{@as(i32, @intFromFloat(g))}) catch "";
}

fn keyName(buf: []u8, key: f64) []const u8 {
    const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    const k: i32 = @intFromFloat(std.math.clamp(key, 0, 127));
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[@intCast(@mod(k, 12))], @divFloor(k, 12) - 1 }) catch "";
}

/// Draggable marker bound to control `id`: dragging writes its normalized
/// target on UI and publishes a control version; audio adopts and smooths it.
/// The panel knob follows the same UI target.
fn drawMarker(self: *FyRawMachine, ui: *Ui, area: Rect, samples: []const f64, id: []const u8, f: f64, lo: f64, hi: f64, loop: bool, locked: bool) void {
    const view = self.wave_view;
    if (f < view.left or f > view.left + view.span) return;
    const x = view.x(area, f);
    const col = if (loop) ui_style.mod else ui_style.play;
    const half = @divFloor(area.h, 2);
    var hot = false;
    if (!locked) {
        const wid = ui.id(.{ "wave-marker", id });
        const b = ui.behaviorEx(wid, Rect.xywh(x - 4, if (loop) area.y else area.y + half, 9, half), .{ .prio = 1 });
        if (b.held) {
            const pos = view.left + view.span * (ui.in.mx - @as(f32, @floatFromInt(area.x))) / @as(f32, @floatFromInt(area.w - 1));
            applyControlValue(self, id, std.math.clamp(if (self.wave_snap) nearestCrossing(samples, pos) else pos, lo, hi));
        }
        hot = ui.isHot(wid) or b.held;
        if (hot) ui.requestCursor(c.rl.MOUSE_CURSOR_RESIZE_EW, 2);
    }
    ui.rect(Rect.xywh(x, area.y, if (hot) 2 else 1, area.h), col);
    if (!locked) ui.rect(Rect.xywh(x - 3, if (loop) area.y else area.bottom() - 4, 7, 4), col);
}

// A/D/S/R shape (segment widths from the knob norms, a fixed sustain
// hold), reacting live to the source module's ATK/DEC/SUS/REL knobs.
fn drawAdsrCurve(self: *FyRawMachine, ui: *Ui, area: Rect, source: []const u8, col: ui_style.Color, label_idx: usize) void {
    const g = adsrGeom(self, area, source) orelse return;
    const x0 = g.x0;
    const xa1 = g.xa1;
    const xd1 = g.xd1;
    const xh1 = g.xh1;
    const xr1 = g.xr1;
    const base = g.base;
    const h = g.h;
    const sus = g.sus;

    capSeg(ui, x0, 0.0, xa1, 1.0, base, h, col);
    capSeg(ui, xa1, 1.0, xd1, sus, base, h, col);
    ui.line(xd1, base - sus * h, xh1, base - sus * h, col);
    capSeg(ui, xh1, sus, xr1, 0.0, base, h, col);

    // Inline label: the source's first token, in the curve's color; labels
    // of overlaid sources sit side by side.
    const tok = source[0 .. std.mem.indexOfScalar(u8, source, ' ') orelse source.len];
    _ = ui.text(&ui.fonts.legend, area.x + 2 + @as(i32, @intCast(label_idx)) * 40, area.y, tok[0..@min(tok.len, 11)], col);
}

/// Where an adsr-display puts its segments in `area`.
const AdsrGeom = struct { x0: f32, xa1: f32, xd1: f32, xh1: f32, xr1: f32, base: f32, h: f32, sus: f32 };

fn adsrGeom(self: *const FyRawMachine, area: Rect, source: []const u8) ?AdsrGeom {
    // Envelope knobs by legend: ATK/DEC/SUS/REL, or the 106's A/D/S/R.
    const atk = controlNormByLabel(self, source, "ATK") orelse controlNormByLabel(self, source, "A") orelse 0.3;
    const dec = controlNormByLabel(self, source, "DEC") orelse controlNormByLabel(self, source, "D") orelse 0.3;
    const sus = controlNormByLabel(self, source, "SUS") orelse controlNormByLabel(self, source, "S") orelse 0.5;
    const rel = controlNormByLabel(self, source, "REL") orelse controlNormByLabel(self, source, "R") orelse 0.3;
    const x0: f32 = @as(f32, @floatFromInt(area.x)) + 2.5;
    const w: f32 = @as(f32, @floatFromInt(area.w)) - 5;
    const top: f32 = @as(f32, @floatFromInt(area.y)) + 12.5; // leave the label row
    const h: f32 = @as(f32, @floatFromInt(area.h)) - 15;
    if (w <= 1 or h <= 1) return null;
    const hold: f32 = 0.5;
    const wsum = atk + dec + hold + rel + 0.0001;
    const xa1 = x0 + w * atk / wsum;
    const xd1 = xa1 + w * dec / wsum;
    const xh1 = xd1 + w * hold / wsum;
    return .{ .x0 = x0, .xa1 = xa1, .xd1 = xd1, .xh1 = xh1, .xr1 = xh1 + w * rel / wsum, .base = top + h, .h = h, .sus = sus };
}

fn capSeg(ui: *Ui, xa: f32, la: f32, xb: f32, lb: f32, base: f32, h: f32, col: ui_style.Color) void {
    const N: usize = 14;
    var px = xa;
    var py = base - la * h;
    for (1..N + 1) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(N));
        const nx = xa + (xb - xa) * t;
        const ny = base - (la + (lb - la) * capShape(t)) * h;
        ui.line(px, py, nx, ny, col);
        px = nx;
        py = ny;
    }
}

// Compact real-value readout for knobs: 3 significant-ish digits, k-suffix
// above 1000 (so 1.2k, 182, 50.3, 0.055 all fit the tiny font).
fn formatControlValue(buf: *[16:0]u8, v: f64) [*:0]const u8 {
    const av = @abs(v);
    const s = if (av >= 10_000.0)
        std.mem.printSentinel(buf, "{d:.1}k", .{v / 1000.0}, 0)
    else if (av >= 1000.0)
        std.mem.printSentinel(buf, "{d:.2}k", .{v / 1000.0}, 0)
    else if (av >= 100.0)
        std.mem.printSentinel(buf, "{d:.0}", .{v}, 0)
    else if (av >= 10.0)
        std.mem.printSentinel(buf, "{d:.1}", .{v}, 0)
    else if (av >= 1.0)
        std.mem.printSentinel(buf, "{d:.2}", .{v}, 0)
    else
        std.mem.printSentinel(buf, "{d:.3}", .{v}, 0);
    return (s catch return "?").ptr;
}

fn midiToHz(pitch: f32) f64 {
    return 440.0 * @exp(@log(2.0) * ((@as(f64, pitch) - 69.0) / 12.0));
}

const testing = std.testing;

fn testRender(mach: machine.Machine, ctx: *const machine.MachineCtx, l: []f32, r: []f32) void {
    mach.render(mach.state, ctx, l, r);
}

test "raw DSP2 silence fixture renders zeros through generic adapter" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/silence.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 32;
    var l: [32]f32 = @splat(1);
    var r: [32]f32 = @splat(1);
    testRender(mach, &ctx, &l, &r);

    for (l, r) |sl, sr| {
        try testing.expectEqual(@as(f32, 0), sl);
        try testing.expectEqual(@as(f32, 0), sr);
    }
}

test "raw DSP2 oscillator fixture responds to note events" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/oscillator.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 45, .velocity = 0.8 },
        .{ .sample_offset = 32, .kind = .note_off, .channel = 0, .note_id = 1, .pitch = 45, .velocity = 0 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 64;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;

    var l: [64]f32 = @splat(0);
    var r: [64]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    var pre_off_energy: f64 = 0;
    var post_off_energy: f64 = 0;
    for (l[0..32]) |sample| pre_off_energy += @abs(sample);
    for (l[32..64]) |sample| post_off_energy += @abs(sample);
    try testing.expect(pre_off_energy > 0.01);
    try testing.expect(post_off_energy < 0.000001);
    for (l, r) |sl, sr| {
        try testing.expect(std.math.isFinite(sl));
        try testing.expectEqual(sl, sr);
    }
}

test "FM-86 plays a note end to end (routing hook + staged voice)" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 57, .velocity = 0.9 },
        .{ .sample_offset = 700, .kind = .note_off, .channel = 0, .note_id = 1, .pitch = 57, .velocity = 0 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 1024;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;

    var l: [1024]f32 = @splat(0);
    var r: [1024]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    // Finite, mono-duplicated, and within the clamp.
    for (l, r) |sl, sr| {
        try testing.expect(std.math.isFinite(sl));
        try testing.expectEqual(sl, sr);
        try testing.expect(@abs(sl) <= 1.0);
    }

    // The default patch (algorithm 1) must make sound once the carrier
    // envelopes have opened, then fall after note-off — proving the algorithm
    // routing hook filled carriers/weights and the staged voice ran.
    var sustain_energy: f64 = 0;
    for (l[300..700]) |s| sustain_energy += @abs(s);
    var release_tail: f64 = 0;
    for (l[1000..1024]) |s| release_tail += @abs(s);
    try testing.expect(sustain_energy > 1.0);
    try testing.expect(release_tail * 16 < sustain_energy);
}

test "FM-86 fy derive routing matches the dx7_algorithms oracle (all 32)" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // VOLUME 1 puts the carriers at 1/16 [Dexed's output scale], FEEDBACK 6
    // the feedback operator at 2^(6 - 8) [msfa (y0 + y1) >> (9 - fb)].
    const feedback: f64 = 0.25;
    mach.set_param.?(mach.state, "volume", 1.0);
    mach.set_param.?(mach.state, "feedback", 6.0);

    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 16;
    var l: [16]f32 = @splat(0);
    var r: [16]f32 = @splat(0);

    // The ALGO int-step selects each algorithm; the fy derive word fills the
    // routing from its own table. Pin all 27 routing fields against the
    // validated Zig oracle for every algorithm.
    for (1..33) |n| {
        mach.set_param.?(mach.state, "algo", @floatFromInt(n));
        testRender(mach, &ctx, &l, &r); // syncRawParams -> fy derive fills routing

        var want = dx7_algorithms.VoiceParams{};
        dx7_algorithms.applyRouting(&want, dx7_algorithms.dx7_algorithms[n - 1], feedback);

        // Tolerance, not exact: feedback/master flow through the f32 control
        // atomics, so a value like 0.6 comes back as 0.6 + ~1e-7.
        inline for (.{ "w01", "w02", "w03", "w04", "w05", "w12", "w13", "w14", "w15", "w23", "w24", "w25", "w34", "w35", "w45", "c0", "c1", "c2", "c3", "c4", "c5", "fb0", "fb1", "fb2", "fb3", "fb4", "fb5" }) |f| {
            // Fm86Params carries the routing block by name (no inc/lvl prefix).
            const scale: f64 = if (f[0] == 'c') 16.0 else 1.0;
            const got = scale * inst.readParamF64(try fyFieldOffset(inst, "Fm86Params." ++ f));
            testing.expectApproxEqAbs(@field(want, f), got, 1e-5) catch |e| {
                std.debug.print("algorithm {d} field {s}: want {d} got {d}\n", .{ n, f, @field(want, f), got });
                return e;
            };
        }
    }
}

test "FM-86 routing display lays out all 32 algorithms" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const disp = for (inst.desc.displays[0..inst.desc.display_count]) |*d| {
        if (d.kind == .algo) break d;
    } else return error.TestUnexpectedResult;

    for (1..33) |n| {
        mach.set_param.?(mach.state, "algo", @floatFromInt(n));
        const g = algoGraph(inst, disp) orelse return error.TestUnexpectedResult;
        // Every operator is drawn, within six columns and six levels.
        for (0..g.n) |i| try testing.expect(g.placed[i]);
        try testing.expect(g.slots >= 1 and g.slots <= 6);
        try testing.expect(g.max_depth <= 5);
    }
}
test "FM-86 plays an imported DX7 preset (E.PIANO 1)" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Find the imported E.PIANO preset and apply it through the real loader.
    const count = mach.preset_count.?(mach.state);
    var idx: i32 = -1;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (std.mem.eql(u8, std.mem.span(mach.preset_name.?(mach.state, @intCast(i))), "rom1a/e-piano-1")) idx = @intCast(i);
    }
    // The factory bank is generated locally (machines/fm86/tools/dx7_import.py)
    // and may not be committed (Yamaha-derived); validate when present, and
    // only in the DX7-native format [op1-ol, not the old op1-level].
    if (idx < 0) return error.SkipZigTest;
    {
        var fbuf: [presets_mod.MAX_FILE]u8 = undefined;
        const data = presets_mod.readPreset(&fbuf, inst.presetDir(), inst.machineId(), inst.presets.names[@intCast(idx)].slice()) orelse return error.SkipZigTest;
        if (std.mem.indexOf(u8, data, "\"op1-ol\"") == null) return error.SkipZigTest;
    }
    mach.apply_preset.?(mach.state, @intCast(idx));

    // Hold the note across ~0.5 s (render caps a call at MAX_BLOCK), note-on
    // only in the first block, then keep rendering with the gate held.
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 4096;
    var on = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.9 },
    };

    var attack_rms: f64 = 0;
    var late_rms: f64 = 0;
    var peak: f64 = 0;
    const blocks = 6; // 6 * 4096 ~= 0.5 s
    var b: usize = 0;
    while (b < blocks) : (b += 1) {
        if (b == 0) {
            ctx.note_in = @ptrCast(on[0..].ptr);
            ctx.note_in_count = on.len;
        } else {
            ctx.note_in = null;
            ctx.note_in_count = 0;
        }
        var l: [4096]f32 = @splat(0);
        var r: [4096]f32 = @splat(0);
        testRender(mach, &ctx, &l, &r);
        var sum: f64 = 0;
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl));
            try testing.expectEqual(sl, sr);
            try testing.expect(@abs(sl) <= 1.0);
            sum += @as(f64, sl) * sl;
            peak = @max(peak, @abs(sl));
        }
        const rms = @sqrt(sum / 4096.0);
        if (b == 0) attack_rms = rms;
        if (b == blocks - 1) late_rms = rms;
    }

    try testing.expect(peak > 0.05); // makes sound
    // Still ringing ~0.5 s in — the bug where decay/release was ~10x too fast
    // left this near-silent (notes played only their attack transient).
    try testing.expect(late_rms > 0.01);
    try testing.expect(late_rms > attack_rms * 0.05);
}

// ── FM-86 against Dexed's msfa ───────────────────────────────────────
// Expected numbers are msfa's own renders of the same patches, measured
// the way the test measures (single-bin DFTs, 20 ms RMS windows)
// (scratch/dx7cmp/synth.py: a synthetic cartridge, one feature per voice,
// through Dexed's Source/msfa built as a standalone renderer).

const Fm86Kv = struct { []const u8, f64 };

/// A fresh FM-86 with every operator silent, then `kv` applied (DX7 units).
fn fm86Patch(kv: []const Fm86Kv) !*FyRawMachine {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    applyControlValue(inst, "op1-ol", 0);
    for (kv) |p| applyControlValue(inst, p[0], p[1]);
    return inst;
}

/// Render one note: on at 0, off at `hold` s, `out.len` samples at 48 kHz.
fn fm86Note(inst: *FyRawMachine, pitch: u8, vel: f32, hold: f64, out: []f32) void {
    const mach = inst.machineInterface();
    mach.reset(mach.state);
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    const off_at: usize = @intFromFloat(hold * 48_000.0);
    var pos: usize = 0;
    var r: [512]f32 = undefined;
    while (pos < out.len) {
        const n = @min(512, out.len - pos);
        ctx.block_size = @intCast(n);
        var ev: [1]machine.NoteEvent = undefined;
        ctx.note_in = null;
        ctx.note_in_count = 0;
        if (pos == 0) {
            ev[0] = .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = pitch, .velocity = vel };
            ctx.note_in = &ev;
            ctx.note_in_count = 1;
        } else if (pos <= off_at and off_at < pos + n) {
            ev[0] = .{ .sample_offset = @intCast(off_at - pos), .kind = .note_off, .channel = 0, .note_id = 1, .pitch = pitch, .velocity = 0 };
            ctx.note_in = &ev;
            ctx.note_in_count = 1;
        }
        testRender(mach, &ctx, out[pos..][0..n], r[0..n]);
        pos += n;
    }
}

fn fm86RmsDb(x: []const f32, t0: f64, t1: f64) f64 {
    var e: f64 = 0;
    const a: usize = @intFromFloat(t0 * 48_000.0);
    const b: usize = @intFromFloat(t1 * 48_000.0);
    for (x[a..b]) |v| e += @as(f64, v) * v;
    return 10.0 * std.math.log10(e / @as(f64, @floatFromInt(b - a)) + 1e-24);
}

/// Hann-windowed single-bin magnitude at `hz`, dB.
fn fm86BinDb(x: []const f32, hz: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    const n: f64 = @floatFromInt(x.len);
    for (x, 0..) |v, i| {
        const fi: f64 = @floatFromInt(i);
        const w = 0.5 - 0.5 * @cos(2.0 * std.math.pi * fi / n);
        const ph = 2.0 * std.math.pi * hz * fi / 48_000.0;
        re += w * v * @cos(ph);
        im += w * v * @sin(ph);
    }
    return 20.0 * std.math.log10(@sqrt(re * re + im * im) + 1e-24);
}

/// A pure tone's frequency from its interpolated rising zero crossings.
fn fm86ZeroHz(x: []const f32) f64 {
    var first: ?f64 = null;
    var last: f64 = 0;
    var count: usize = 0;
    for (x[1..], 1..) |v, i| {
        if (x[i - 1] < 0 and v >= 0) {
            const t = @as(f64, @floatFromInt(i - 1)) + x[i - 1] / (x[i - 1] - v);
            if (first == null) first = t else count += 1;
            last = t;
        }
    }
    return @as(f64, @floatFromInt(count)) * 48_000.0 / (last - first.?);
}

test "FM-86 matches Dexed's msfa: envelope, velocity, scaling, tuning, FM, LFO" {
    const buf = try testing.allocator.alloc(f32, 96_000);
    defer testing.allocator.free(buf);
    const v100: f32 = 100.0 / 127.0;
    {
        // Envelope R 50 40 30 60, L 99 80 60 0, released at 1.0 s.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-r1", 50 }, .{ "op1-r2", 40 }, .{ "op1-r3", 30 }, .{ "op1-r4", 60 }, .{ "op1-l2", 80 }, .{ "op1-l3", 60 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 60, v100, 1.0, buf[0..76_800]);
        const want = [_][2]f64{ .{ 0.02, -53.827 }, .{ 0.1, -29.822 }, .{ 0.3, -23.906 }, .{ 0.6, -30.003 }, .{ 0.95, -35.410 }, .{ 1.1, -57.038 }, .{ 1.3, -95.749 } };
        for (want) |w| try testing.expectApproxEqAbs(w[1], fm86RmsDb(buf, w[0], w[0] + 0.02), 0.3);
    }
    {
        // Velocity sensitivity 7: velocity 127 vs 30.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-kvs", 7 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 60, 1.0, 0.5, buf[0..28_800]);
        const hi = fm86RmsDb(buf, 0.2, 0.4);
        fm86Note(inst, 60, 30.0 / 127.0, 0.5, buf[0..28_800]);
        try testing.expectApproxEqAbs(30.103, hi - fm86RmsDb(buf, 0.2, 0.4), 0.05);
    }
    {
        // Keyboard level scaling: break point 39, right -EXP 99.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-rd", 99 }, .{ "op1-rc", 1 }, .{ "op1-ld", 60 }, .{ "op1-lc", 3 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 84, v100, 0.5, buf[0..28_800]);
        const hi = fm86RmsDb(buf, 0.2, 0.4);
        fm86Note(inst, 60, v100, 0.5, buf[0..28_800]);
        try testing.expectApproxEqAbs(-6.011, hi - fm86RmsDb(buf, 0.2, 0.4), 0.05);
    }
    {
        // Ratio 2, fine 50, detune +7 at middle C; fixed mode 10^2.30 Hz.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-coarse", 2 }, .{ "op1-fine", 50 }, .{ "op1-det", 7 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 60, v100, 1.0, buf[0..48_000]);
        try testing.expectApproxEqAbs(788.682, fm86ZeroHz(buf[4800..43_200]), 0.05); // msfa's osc_freq, exactly
        const fx = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-mode", 1 }, .{ "op1-coarse", 2 }, .{ "op1-fine", 30 } });
        defer fx.machineInterface().deinit.?(fx, testing.allocator);
        fm86Note(fx, 60, v100, 1.0, buf[0..48_000]);
        try testing.expectApproxEqAbs(199.526, fm86ZeroHz(buf[4800..43_200]), 0.05); // 10^2.30
    }
    {
        // Algorithm 1, OP2 at 80 modulating OP1: the carrier's harmonics.
        const inst = try fm86Patch(&.{ .{ "algo", 1 }, .{ "op1-ol", 99 }, .{ "op2-ol", 80 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 60, v100, 1.0, buf[0..48_000]);
        const seg = buf[9600..33_600];
        const f0 = 261.6255653;
        const h1 = fm86BinDb(seg, f0);
        try testing.expectApproxEqAbs(4.175, fm86BinDb(seg, 2 * f0) - h1, 0.1);
        try testing.expectApproxEqAbs(-1.620, fm86BinDb(seg, 3 * f0) - h1, 0.1);
        // Algorithm 32, OP6 alone with feedback 6.
        const fb = try fm86Patch(&.{ .{ "algo", 32 }, .{ "op6-ol", 99 }, .{ "feedback", 6 } });
        defer fb.machineInterface().deinit.?(fb, testing.allocator);
        fm86Note(fb, 60, v100, 1.0, buf[0..48_000]);
        const h = fm86BinDb(seg, f0);
        try testing.expectApproxEqAbs(-4.207, fm86BinDb(seg, 2 * f0) - h, 0.1);
        try testing.expectApproxEqAbs(-9.901, fm86BinDb(seg, 3 * f0) - h, 0.1);
    }
    {
        // Rate scaling 7: a decay at R2 30 is ~0.13 s to -30 dB at note 96.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-r2", 30 }, .{ "op1-l2", 0 }, .{ "op1-l3", 0 }, .{ "op1-rs", 7 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 96, v100, 2.0, buf[0..48_000]);
        const ref = fm86RmsDb(buf, 0.01, 0.02);
        var t: f64 = 0.01;
        while (t < 0.5 and fm86RmsDb(buf, t, t + 0.01) > ref - 30.0) t += 0.01;
        try testing.expectApproxEqAbs(0.13, t, 0.015);
    }
    {
        // Amplitude modulation: AMD 99, AMS 3, triangle - 77 dB peak to peak.
        const inst = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "op1-ams", 3 }, .{ "lfo-amd", 99 }, .{ "lfo-wave", 0 } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        fm86Note(inst, 60, v100, 2.0, buf[0..96_000]);
        var lo: f64 = 0;
        var hi: f64 = -1000;
        var t: f64 = 0.2;
        lo = 1000;
        while (t < 1.8) : (t += 0.01) {
            const e = fm86RmsDb(buf, t, t + 0.01);
            lo = @min(lo, e);
            hi = @max(hi, e);
        }
        try testing.expectApproxEqAbs(77.395, hi - lo, 1.0);
    }
}

test "FM-86 is polyphonic — a chord sounds all three notes" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Three held notes, distinct note ids so the voice pool keeps them all.
    const pitches = [_]f32{ 60, 64, 67 }; // C4, E4, G4
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = pitches[0], .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 2, .pitch = pitches[1], .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 3, .pitch = pitches[2], .velocity = 0.9 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 4096;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;
    var l: [4096]f32 = @splat(0);
    var r: [4096]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    // Goertzel magnitude at each note's fundamental; all three must be present.
    for (pitches) |p| {
        const hz = midiToHz(p);
        const w = 2.0 * std.math.pi * hz / 48_000.0;
        const cw = @cos(w);
        var s1: f64 = 0;
        var s2: f64 = 0;
        for (l) |x| {
            const s0 = @as(f64, x) + 2.0 * cw * s1 - s2;
            s2 = s1;
            s1 = s0;
        }
        const mag = @sqrt(s1 * s1 + s2 * s2 - 2.0 * cw * s1 * s2) * 2.0 / 4096.0;
        try testing.expect(mag > 0.02); // this pitch is sounding
    }
}

fn drumHit(pitch: f32, control: []const u8, value: f64) ![512]f32 {
    const inst = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, control, value);
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    uniBlock(mach, &.{uniNote(.note_on, pitch)}, &l, &r);
    return l;
}

test "DS-404 transient, shell and air controls change their voices" {
    const Case = struct { pitch: f32, control: []const u8, low: f64, high: f64 };
    for ([_]Case{
        .{ .pitch = 36, .control = "kick-hit", .low = 0, .high = 1 },
        .{ .pitch = 36, .control = "kick-curve", .low = 0, .high = 1 },
        .{ .pitch = 38, .control = "snare-crack", .low = 0, .high = 1 },
        .{ .pitch = 38, .control = "snare-bend", .low = 0, .high = 1 },
        .{ .pitch = 36, .control = "kick-tick", .low = 0.0015, .high = 0.04 },
        .{ .pitch = 38, .control = "snare-shell", .low = 0, .high = 1 },
        .{ .pitch = 42, .control = "hat-air", .low = 0, .high = 1 },
        .{ .pitch = 46, .control = "hat-air", .low = 0, .high = 1 },
        .{ .pitch = 45, .control = "tom-click", .low = 0, .high = 0.8 },
        .{ .pitch = 45, .control = "tom-bend", .low = 0.01, .high = 0.33 },
    }) |t| {
        const a = try drumHit(t.pitch, t.control, t.low);
        const b = try drumHit(t.pitch, t.control, t.high);
        var delta: f32 = 0;
        for (a, b) |x, y| {
            try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
            delta += @abs(x - y);
        }
        try testing.expect(delta > 0.1);
    }
}

test "DS-404 stays finite and bounded under live-style blocks" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    // Night Drive's kit settings.
    inline for (.{ .{ "kick-tune", 52 }, .{ "kick-sweep", 8 }, .{ "kick-decay", 0.42 }, .{ "kick-drive", 2.4 }, .{ "kick-level", 0.8 }, .{ "snare-tune", 190 }, .{ "snare-decay", 0.22 }, .{ "snare-snap", 0.85 }, .{ "snare-tone", 2200 }, .{ "clap-decay", 0.35 }, .{ "hat-level", 1.0 }, .{ "hat-tone", 1.25 }, .{ "hat-chdec", 0.05 }, .{ "hat-ohdec", 0.35 }, .{ "tom-tune", 120 }, .{ "tom-decay", 0.35 }, .{ "master-drive", 1.3 } }) |kv| {
        mach.set_param.?(mach.state, kv[0], kv[1]);
    }
    const sizes = [_]usize{ 512, 471, 64, 256, 1, 333, 128, 512 };
    const pitches = [_]f32{ 36, 38, 39, 42, 45, 46, 60, 64, 0, 127 };
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    for ([_]f64{ 44_100, 48_000 }) |sr| {
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = sr;
        var peak: f32 = 0;
        var blk: usize = 0;
        while (blk < 600) : (blk += 1) {
            const n = sizes[blk % sizes.len];
            ctx.block_size = @intCast(n);
            var evs: [2]machine.NoteEvent = undefined;
            var ne: usize = 0;
            if (blk % 3 == 0) {
                evs[ne] = .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = @intCast(blk), .pitch = pitches[(blk / 3) % pitches.len], .velocity = 0.9 };
                ne += 1;
            }
            if (blk % 3 == 1) {
                evs[ne] = .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = @intCast(blk - 1), .pitch = pitches[(blk / 3) % pitches.len], .velocity = 0 };
                ne += 1;
            }
            ctx.note_in = if (ne > 0) @ptrCast(evs[0..].ptr) else null;
            ctx.note_in_count = @intCast(ne);
            testRender(mach, &ctx, l[0..n], r[0..n]);
            for (l[0..n], r[0..n]) |a, b| {
                if (!std.math.isFinite(a) or !std.math.isFinite(b) or @abs(a) > 4 or @abs(b) > 4) {
                    std.debug.print("sr {d} block {d} (n {d}): {d} {d}\n", .{ sr, blk, n, a, b });
                    return error.TestUnexpectedResult;
                }
                peak = @max(peak, @abs(a));
            }
        }
        try testing.expect(peak > 0.01);
    }
}

test "FM-86 survives many small live-style blocks with note churn" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 44_100;
    ctx.block_size = 256;
    var l: [256]f32 = @splat(0);
    var r: [256]f32 = @splat(0);

    var blk: usize = 0;
    while (blk < 300) : (blk += 1) {
        // Periodically toss in note-ons (chords + voice stealing) and offs.
        var evs: [4]machine.NoteEvent = undefined;
        var n: usize = 0;
        if (blk % 5 == 0) {
            const base: i32 = @intCast(48 + (blk % 24));
            for (0..3) |k| {
                evs[n] = .{ .sample_offset = @intCast(k * 30), .kind = .note_on, .channel = 0, .note_id = @intCast(blk * 4 + k), .pitch = @floatFromInt(base + @as(i32, @intCast(k * 4))), .velocity = 0.8 };
                n += 1;
            }
        }
        if (blk % 7 == 3) {
            // After any note-ons above — the render loop requires events sorted
            // by sample_offset (the real host guarantees this).
            evs[n] = .{ .sample_offset = 120, .kind = .note_off, .channel = 0, .note_id = @intCast((blk - 1) * 4), .pitch = 0, .velocity = 0 };
            n += 1;
        }
        ctx.note_in = if (n > 0) @ptrCast(evs[0..].ptr) else null;
        ctx.note_in_count = @intCast(n);
        testRender(mach, &ctx, &l, &r);
        for (l) |s| try testing.expect(std.math.isFinite(s));
    }
}

/// dB of what's left of x[a..b] after removing its best-fit sinusoid at
/// `hz`, relative to x: a pure tone's noise and distortion.
fn fm86ResidualDb(x: []const f32, hz: f64, t0: f64, t1: f64) f64 {
    const a: usize = @intFromFloat(t0 * 48_000.0);
    const b: usize = @intFromFloat(t1 * 48_000.0);
    var ss: f64 = 0;
    var cc: f64 = 0;
    var sc: f64 = 0;
    var xs: f64 = 0;
    var xc: f64 = 0;
    for (x[a..b], a..) |v, i| {
        const w = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 48_000.0;
        const sw = @sin(w);
        const cw = @cos(w);
        ss += sw * sw;
        cc += cw * cw;
        sc += sw * cw;
        xs += v * sw;
        xc += v * cw;
    }
    const det = ss * cc - sc * sc;
    const ks = (xs * cc - xc * sc) / det;
    const kc = (xc * ss - xs * sc) / det;
    var e: f64 = 0;
    var r: f64 = 0;
    for (x[a..b], a..) |v, i| {
        const w = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 48_000.0;
        const d = v - ks * @sin(w) - kc * @cos(w);
        e += @as(f64, v) * v;
        r += d * d;
    }
    return 10.0 * std.math.log10(r / e + 1e-30);
}

test "FM-86 chip engines start a fresh quiet carrier without a full-scale attack" {
    // At low output level even the first 64-sample ramp must stay quiet.
    // Zeroed attenuation used to start the first block at maximum gain.
    for ([_]f64{ 1, 2 }) |engine| {
        const inst = try fm86Patch(&.{ .{ "op1-ol", 45 }, .{ "engine", engine } });
        defer inst.machineInterface().deinit.?(inst, testing.allocator);
        var buf: [4096]f32 = undefined;
        fm86Note(inst, 69, 0.8, 1.0, &buf);
        var attack: f32 = 0;
        var body: f32 = 0;
        for (buf[0..64]) |v| attack = @max(attack, @abs(v));
        for (buf[512..]) |v| body = @max(body, @abs(v));
        try testing.expect(body > 0);
        try testing.expect(attack < 1.5 * body);
    }
}

test "FM-86's DX7 engines keep MODERN's level and add the chips' noise" {
    // A lone sine carrier, loud and quiet: the DX7 engines must sound at
    // MODERN's level, and add noise that grows as the note gets quieter,
    // more on the DX7 [12-bit operators, gain-ranged DAC] than the DX7 II.
    const buf = try testing.allocator.alloc(f32, 48_000);
    defer testing.allocator.free(buf);
    var rms: [3]f64 = undefined;
    var res_loud: [3]f64 = undefined;
    var res_quiet: [3]f64 = undefined;
    for (0..3) |eng| {
        const e: f64 = @floatFromInt(eng);
        const loud = try fm86Patch(&.{ .{ "op1-ol", 99 }, .{ "engine", e } });
        defer loud.machineInterface().deinit.?(loud, testing.allocator);
        fm86Note(loud, 69, 0.8, 1.0, buf);
        rms[eng] = fm86RmsDb(buf, 0.2, 0.8);
        res_loud[eng] = fm86ResidualDb(buf, 440.0, 0.2, 0.8);
        const quiet = try fm86Patch(&.{ .{ "op1-ol", 45 }, .{ "engine", e } });
        defer quiet.machineInterface().deinit.?(quiet, testing.allocator);
        fm86Note(quiet, 69, 0.8, 1.0, buf);
        res_quiet[eng] = fm86ResidualDb(buf, 440.0, 0.2, 0.8);
    }
    for (1..3) |eng| try testing.expectApproxEqAbs(rms[0], rms[eng], 0.1);
    try testing.expect(res_loud[0] < -85); // f32 output rounding
    try testing.expect(res_loud[1] > -90 and res_loud[1] < -50);
    try testing.expect(res_quiet[1] > res_loud[1] + 10); // grit grows as the note gets quiet
    try testing.expect(res_quiet[1] > res_quiet[2] + 3); // the DX7 II is cleaner
}

fn fm86Crossings(x: []const f32) usize {
    var n: usize = 0;
    for (x[1..], x[0 .. x.len - 1]) |b, a| {
        if ((a < 0) != (b < 0)) n += 1;
    }
    return n;
}

test "FM-86's DX7 engines take OP6's feedback round the ALGO 4 loop" {
    // The DX7's chart draws ALGO 4's feedback from OP4 back to OP6: at
    // full levels and FBK 7 the three-operator loop runs into noise, where
    // MODERN [msfa, OP6 feeding itself] stays a tone. ALGO 5 has no loop,
    // so it keeps MODERN's character on DX7 II.
    const buf = try testing.allocator.alloc(f32, 24_000);
    defer testing.allocator.free(buf);
    var zc: [2][2]usize = undefined; // [algo 4, algo 5][MODERN, DX7 II]
    for ([_]f64{ 4, 5 }, 0..) |algo, ai| {
        for ([_]f64{ 0, 2 }, 0..) |eng, ei| {
            const inst = try fm86Patch(&.{ .{ "algo", algo }, .{ "feedback", 7 }, .{ "op4-ol", 99 }, .{ "op5-ol", 80 }, .{ "op6-ol", 80 }, .{ "engine", eng } });
            defer inst.machineInterface().deinit.?(inst, testing.allocator);
            fm86Note(inst, 60, 0.8, 0.5, buf);
            zc[ai][ei] = fm86Crossings(buf[2400..21600]);
        }
    }
    try testing.expect(zc[0][1] > 5 * zc[0][0]);
    try testing.expect(zc[1][1] * 2 < zc[1][0] * 3);
    try testing.expect(zc[1][0] * 2 < zc[1][1] * 3);
}

// Renders `out.len` frames of FM-86 in blocks cycling through `sizes`, with a
// chord on at frame 100 and off at frame 12_000 (absolute).
fn fm86RenderBlocks(out: []f32, sizes: []const usize) !void {
    const inst = try FyRawMachine.create(testing.allocator, "machines/fm86/fm86.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    var r: [1024]f32 = @splat(0);
    const on_at: usize = 100;
    const off_at: usize = 12_000;
    var pos: usize = 0;
    var k: usize = 0;
    while (pos < out.len) : (k += 1) {
        const n = @min(sizes[k % sizes.len], out.len - pos);
        var evs: [6]machine.NoteEvent = undefined;
        var ne: usize = 0;
        for ([_]f32{ 57, 60, 64 }, 0..) |p, j| {
            if (on_at >= pos and on_at < pos + n) {
                evs[ne] = .{ .sample_offset = @intCast(on_at - pos), .kind = .note_on, .channel = 0, .note_id = @intCast(j), .pitch = p, .velocity = 0.8 };
                ne += 1;
            }
        }
        for ([_]f32{ 57, 60, 64 }, 0..) |p, j| {
            if (off_at >= pos and off_at < pos + n) {
                evs[ne] = .{ .sample_offset = @intCast(off_at - pos), .kind = .note_off, .channel = 0, .note_id = @intCast(j), .pitch = p, .velocity = 0 };
                ne += 1;
            }
        }
        ctx.block_size = @intCast(n);
        ctx.note_in = if (ne > 0) @ptrCast(evs[0..].ptr) else null;
        ctx.note_in_count = @intCast(ne);
        testRender(mach, &ctx, out[pos .. pos + n], r[0..n]);
        pos += n;
    }
}

test "FM-86's control rate doesn't depend on the host's block size" {
    // The control! hook runs every 64 samples of each voice, whatever the
    // blocks are: 1024-frame offline blocks and odd live-sized ones render
    // the same samples.
    const frames = 24_000;
    const a = try testing.allocator.alloc(f32, frames);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(f32, frames);
    defer testing.allocator.free(b);
    try fm86RenderBlocks(a, &.{1024});
    try fm86RenderBlocks(b, &.{ 37, 256, 5, 200, 64, 511 });
    var peak: f32 = 0;
    for (a, b) |x, y| {
        try testing.expectEqual(x, y);
        peak = @max(peak, @abs(x));
    }
    try testing.expect(peak > 0.01);
}

test "raw DSP2 saturator fixture processes audio input through generic adapter" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/saturator.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var in_l: [32]f32 = @splat(0.75);
    var in_r: [32]f32 = @splat(-0.75);
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 32;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;

    var l: [32]f32 = @splat(0);
    var r: [32]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    try testing.expect(l[0] > in_l[0]);
    try testing.expect(r[0] < in_r[0]);
    try testing.expect(@abs(l[0]) <= 1.0);
    try testing.expect(@abs(r[0]) <= 1.0);
    for (l, r) |sl, sr| {
        try testing.expect(std.math.isFinite(sl));
        try testing.expect(std.math.isFinite(sr));
    }
}

test "raw DSP2 MS-20 fixture renders a finite note through generic adapter" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/ms20/ms20.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 45, .velocity = 0.9 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 512;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;

    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    var peak: f32 = 0;
    for (l, r) |sl, sr| {
        try testing.expect(std.math.isFinite(sl));
        try testing.expect(std.math.isFinite(sr));
        try testing.expectEqual(sl, sr);
        peak = @max(peak, @abs(sl));
    }
    try testing.expect(peak > 0.001);
    try testing.expect(peak < 4.0); // headroom, not clamped (D5); sane bound ~+12 dBFS
}

/// Byte offset of a ustruct field by its fy introspection constant.
fn fyFieldOffset(inst: *FyRawMachine, name: []const u8) !usize {
    const v = try inst.host.callWord(name);
    return @intCast(@divExact(v, Fy.makeInt(1))); // untag (ints are n << TAG_BITS)
}

test "SM-24 offers three filter families and retains the old file indices" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/ms20/ms20.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const ci = mach.controlIndex("lpf-mode").?;
    const ctl = &inst.desc.controls[ci];
    try testing.expectEqual(@as(usize, 3), ctl.option_count - recallPrefix(ctl));
    try testing.expectEqual(@as(f32, 4), inst.controlNorm(ci));
    const mode = try fyFieldOffset(inst, "Ms20VoiceParams.lpf-mode");
    const knee = try fyFieldOffset(inst, "Ms20VoiceParams.sk-pr") + try fyFieldOffset(inst, "Ms20SkProfile.knee");
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 36, .velocity = 0.9 },
    };
    for ([_]u8{ 2, 2, 0, 1, 0, 1, 2 }, [_]u8{ 0, 1, 2, 3, 2, 3, 0 }, 0..) |shown, route, i| {
        try testing.expectEqual(shown, panelOption(ctl, i));
        applyControlValue(inst, "lpf-mode", @floatFromInt(i));
        applyControlValue(inst, "resonance", 2);
        applyControlValue(inst, "hpf-resonance", 2);
        applyControlValue(inst, "drive", 4);
        adoptImpl(inst);
        const energy = try testEnergy(mach, &events, 12);
        try testing.expect(energy > 0.01 and energy < 32768);
        try testing.expectEqual(@as(f64, @floatFromInt(route)), inst.readParamF64(mode));
        try testing.expectEqual(i == 4 or i == 5, inst.readParamF64(knee) > 0);
    }
}

test "MS-20 block-prepare derives the LPF, HPF and envelope coefficients in fy" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/ms20/ms20.fy");
    defer inst.machineInterface().deinit.?(inst, testing.allocator);
    inst.syncRawParams(48_000, 120.0);

    const res = inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.resonance"));
    const drive = inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.drive"));
    const hres = inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.hpf-resonance"));
    // Defaults land raw: env amount in octaves, resonance and drive knobs.
    try testing.expectApproxEqAbs(@as(f64, 2.0), inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.env-amount")), 1e-6); // knobs store f32 positions
    // The default MODE is K35 [2]: its profile [ms20_sk.fy] has base damping
    // 7/3, drive 0.9 x DRV, and loop gain a [1 - u^2], u = 1 - [RES/2] / 0.9.
    try testing.expectApproxEqAbs(@as(f64, 2.0), inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.lpf-mode")), 1e-12);
    const sk = try fyFieldOffset(inst, "Ms20VoiceParams.sk-pr");
    const a_k35: f64 = 7.0 / 3.0;
    const u_lp = 1.0 - 0.5 * res / 0.9;
    try testing.expectApproxEqAbs(a_k35, inst.readParamF64(sk + try fyFieldOffset(inst, "Ms20SkProfile.a")), 1e-12);
    try testing.expectApproxEqAbs(0.9 * drive, inst.readParamF64(sk + try fyFieldOffset(inst, "Ms20SkProfile.drive")), 1e-12);
    try testing.expectApproxEqAbs(a_k35 * (1.0 - u_lp * u_lp), inst.readParamF64(sk + try fyFieldOffset(inst, "Ms20SkProfile.k-lp")), 1e-12);
    // The acid pair's profile [ms20_lpf.fy] is derived in every mode; any
    // MODE but HOT takes WET's numbers: drive 1.9 x DRV, feedback
    // 14.58 x 0.8 RES, damping 0.58 / (1 + 6.2 x 0.8 RES); the LPF runs at 4x.
    const pr = try fyFieldOffset(inst, "Ms20VoiceParams.lpf-pr");
    try testing.expectApproxEqAbs(1.9 * drive, inst.readParamF64(pr + try fyFieldOffset(inst, "Ms20LpfProfile.drive")), 1e-12);
    try testing.expectApproxEqAbs(14.58 * 0.8 * res, inst.readParamF64(pr + try fyFieldOffset(inst, "Ms20LpfProfile.fb-amt")), 1e-12);
    try testing.expectApproxEqAbs(@max(0.035, 0.58 / (1.0 + 6.2 * 0.8 * res)), inst.readParamF64(pr + try fyFieldOffset(inst, "Ms20LpfProfile.damping")), 1e-12);
    try testing.expectApproxEqAbs(4.0 * 48_000.0, inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.osr")), 1e-9);
    // HPF damping 1.4 (1 - RES/2)^2.
    const u = @max(0.0, 1.0 - 0.5 * hres);
    try testing.expectApproxEqAbs(1.4 * u * u, inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.hpf-q")), 1e-12);
    // Envelope sustain passes through to the coefficient block.
    const sus = inst.readParamF64(try fyFieldOffset(inst, "Ms20VoiceParams.amp-sustain"));
    const co = try fyFieldOffset(inst, "Ms20VoiceParams.amp-co");
    try testing.expectApproxEqAbs(sus, inst.readParamF64(co + try fyFieldOffset(inst, "EnvRcCoefs.sus")), 1e-12);
}

test "raw DSP2 delay machine: two rings, injected once into the stereo region" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/delay2/delay2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Two buffer requests (left and right ring); a stereo effect gets one
    // copy of each, both injected into region 0.
    try testing.expectEqual(@as(usize, 2), inst.desc.buffer_count);
    for (0..2) |bi| {
        try testing.expect(inst.buffer_mem[bi][0].len > 0);
        try testing.expectEqual(@as(usize, 0), inst.buffer_mem[bi][1].len);
        const req = inst.desc.buffers[bi];
        const ptr_bits: *align(8) const usize = @ptrCast(@alignCast(&inst.state_buf[req.ptr_offset]));
        try testing.expectEqual(@intFromPtr(inst.buffer_mem[bi][0].ptr), ptr_bits.*);
    }
}

test "a machine with state over MAX_STATE gets heap regions, one per voice" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/grand/grand.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Hammerwork Grand's mode banks are several times the inline region.
    try testing.expect(inst.desc.state_size > MAX_STATE);
    try testing.expect(inst.big_state.len >= MAX_REGIONS * inst.desc.state_size);
    try testing.expect(inst.state_stride >= inst.desc.state_size);
    try testing.expectEqual(inst.statePtrCh(0) + inst.state_stride, inst.statePtrCh(1));
}

// Render `blocks` blocks of 256 frames with `events` in the first one;
// returns the summed |L| + |R| and fails on a non-finite sample.
fn testEnergy(mach: machine.Machine, events: []machine.NoteEvent, blocks: usize) !f64 {
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 256;
    var l: [256]f32 = @splat(0);
    var r: [256]f32 = @splat(0);
    var e: f64 = 0;
    for (0..blocks) |b| {
        ctx.note_in = @ptrCast(events.ptr);
        ctx.note_in_count = if (b == 0) @intCast(events.len) else 0;
        testRender(mach, &ctx, &l, &r);
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl) and std.math.isFinite(sr));
            e += @abs(sl) + @abs(sr);
        }
    }
    return e;
}

test "Hammerwork Grand layers, pedal contact, sympathetic strings and old projects" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/grand/grand.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const km = &inst.asset_keymap[0];
    try testing.expectEqual(@as(usize, 228), km.count);
    try testing.expect(km.pool.len * @sizeOf(f64) < 90_000_000);
    for (km.zones[0..km.count]) |z| {
        try testing.expect(z.len <= 49152);
        try testing.expectEqual(@as(f64, 0), z.mips);
    }
    const contact = try fyFieldOffset(inst, "PianoState.lift-on");
    const blend = try fyFieldOffset(inst, "PianoState.hi-mix");
    applyControlValue(inst, "gp-pedal", 1);
    var on = [_]machine.NoteEvent{keymap_test.on(60, 55.0 / 127.0)};
    var off = [_]machine.NoteEvent{keymap_test.off(60)};
    _ = try testEnergy(mach, &on, 12);
    try testing.expect(inst.readStateF64(0, blend) > 0.4 and inst.readStateF64(0, blend) < 0.6);
    try testing.expect(try testEnergy(mach, &off, 32) > 1);
    try testing.expectEqual(@as(f64, 0), inst.readStateF64(0, contact));
    const bank = std.mem.bytesAsSlice(f64, inst.shared_mem);
    var energy: f64 = 0;
    for (bank) |v| energy += v * v;
    try testing.expect(energy > 1e-12);
    applyControlValue(inst, "gp-pedal", 0);
    _ = try testEnergy(mach, &.{}, 3);
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(0, contact));
    mach.restoreLegacySwitches(.empty);
    _ = try testEnergy(mach, &.{}, 1);
    try testing.expectEqual(@as(f64, 0), inst.readParamF64(try fyFieldOffset(inst, "PianoParams.body")));
    try testing.expectEqual(@as(f64, 0), inst.readParamF64(try fyFieldOffset(inst, "PianoParams.sympathy")));
}

test "Hammerwork Grand: a struck note rings and the damper stops it" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/grand/grand.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.7 }};
    const struck = try testEnergy(mach, &on, 40); // ~0.2 s
    try testing.expect(struck > 1.0);
    // Still ringing a second later while held...
    const held = try testEnergy(mach, on[0..0], 40);
    try testing.expect(held > 0.05 * struck);
    // ...and the damper takes it down once the key is up.
    var off = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0 }};
    _ = try testEnergy(mach, &off, 300); // 1.6 s
    const after = try testEnergy(mach, on[0..0], 20);
    try testing.expect(after < 0.001 * struck);
}

test "Session Kit display follows simultaneous mapped hits and expires" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var hits = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 35, .velocity = 1 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 2, .pitch = 42, .velocity = 1 },
    };
    inst.requestDisplay();
    _ = try testEnergy(mach, &hits, 1);
    inst.requestDisplay();
    try testing.expectEqual(@as(u16, 1 | (1 << 6)), inst.display().kit_hits);
    // KitState.extra.pos after piece and the four main head fields.
    // Neither hit uses the second head. Its 12 left taps must stay in the pool.
    for (0..2) |v| try testing.expect(inst.readStateF64(v, 5 * @sizeOf(f64)) >= 12);
    _ = try testEnergy(mach, &.{}, 24);
    inst.requestDisplay();
    _ = try testEnergy(mach, &.{}, 1);
    inst.requestDisplay();
    try testing.expectEqual(@as(u16, 0), inst.display().kit_hits);
}

fn checkSessionMap(inst: *FyRawMachine, expected: usize) !void {
    const km = &inst.asset_keymap[0];
    try testing.expectEqual(expected, km.count);
    for ([_]u8{ 36, 37, 38, 40, 41, 42, 44, 45, 46, 48, 49, 51, 53 }) |key| {
        for (1..128) |vel| {
            var positions: u8 = 0;
            var takes: u8 = 0;
            for (km.zones[0..km.count]) |z| {
                const v: f64 = @floatFromInt(vel);
                if (z.lo_key != @as(f64, @floatFromInt(key)) or z.lo_vel > v or v > z.hi_vel) continue;
                if (takes == 0) takes = @intFromFloat(z.rr_len);
                try testing.expectEqual(@as(f64, @floatFromInt(takes)), z.rr_len);
                try testing.expect(z.rr_pos >= 0 and z.rr_pos < z.rr_len and takes <= 5);
                const bit = @as(u8, 1) << @as(u3, @intFromFloat(z.rr_pos));
                try testing.expect(positions & bit == 0);
                positions |= bit;
            }
            try testing.expect(takes > 0);
            try testing.expectEqual(takes, @as(u8, @popCount(positions)));
        }
    }
}

test "Session Kit switches cymbal maps with the preset and restores the funk ride" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const Case = struct { preset: []const u8, map: []const u8, count: usize };
    for ([_]Case{
        .{ .preset = "jazz", .map = "jazz.sfz", .count = 88 },
        .{ .preset = "vcsl", .map = "stage.sfz", .count = 73 },
        .{ .preset = "funk-dry", .map = "funk.sfz", .count = 87 },
    }) |case| {
        const index = for (inst.presets.names[0..inst.presets.count], 0..) |*pn, i| {
            if (std.mem.eql(u8, pn.slice(), case.preset)) break i;
        } else return error.MissingPreset;
        mach.apply_preset.?(mach.state, @intCast(index));
        try testing.expect(std.mem.endsWith(u8, inst.assetPath(0), case.map));
        try checkSessionMap(inst, case.count);
        var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 51, .velocity = 0.75 }};
        try testing.expect(try testEnergy(mach, &on, 4) > 0.1);
    }
}

test "Session Kit maps the complete factory kit and alternates snare strikes" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const km = &inst.asset_keymap[0];
    try checkSessionMap(inst, 87);
    try testing.expectEqual(@as(usize, 12), mach.noteLabels().len);
    try testing.expectEqualStrings("SNARE", mach.noteLabels()[1].labelSlice());
    // The pair is level matched. Check the actual sample boundaries
    // selected on successive hits, independent of fine tuning or gain.
    const end = try fyFieldOffset(inst, "KitState.main") + try fyFieldOffset(inst, "KitHead.end");
    var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 38, .velocity = 0.9 }};
    for (0..2) |rr| {
        on[0].note_id = @intCast(rr + 1);
        try testing.expect(try testEnergy(mach, &on, 4) > 0.1);
        const expected = for (km.zones[0..km.count]) |z| {
            if (z.lo_key == 38 and z.hi_vel == 127 and z.rr_pos == @as(f64, @floatFromInt(rr))) break z.start + z.len;
        } else return error.MissingTake;
        var found = false;
        for (0..inst.desc.voices) |i| {
            if (inst.readStateF64(i, end) == expected) found = true;
        }
        try testing.expect(found);
    }
}

test "Session Kit switches between brush takes and the jazz kit" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const km = &inst.asset_keymap[0];
    for ([_][]const u8{ "night-brushes", "jazz" }, [_]usize{ 3, 2 }) |name, takes| {
        const idx = for (inst.presets.names[0..inst.presets.count], 0..) |*pn, i| {
            if (std.mem.eql(u8, pn.slice(), name)) break i;
        } else return error.PresetMissing;
        applyPresetImpl(inst, @intCast(idx));
        for (1..128) |vel| {
            const v: f64 = @floatFromInt(vel);
            var positions = [_]bool{ false, false, false };
            for (km.zones[0..km.count]) |z| {
                if (z.lo_key != 38 or v < z.lo_vel or v > z.hi_vel) continue;
                try testing.expectEqual(@as(f64, @floatFromInt(takes)), z.rr_len);
                const rr: usize = @intFromFloat(z.rr_pos);
                try testing.expect(rr < takes and !positions[rr]);
                positions[rr] = true;
            }
            for (positions[0..takes]) |found| try testing.expect(found);
        }
    }
    try testing.expect(std.mem.endsWith(u8, inst.assetPath(0), "jazz.sfz"));
    try checkSessionMap(inst, 88);
}

test "Session Kit pedal chokes a ringing open hat" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 46, .velocity = 1 }};
    _ = try testEnergy(mach, &on, 16);
    const ring = try testEnergy(mach, &.{}, 10);
    try testing.expect(ring > 0.1);
    on[0].pitch = 44;
    on[0].note_id = 2;
    on[0].velocity = 0.01;
    _ = try testEnergy(mach, &on, 8);
    try testing.expect(try testEnergy(mach, &.{}, 10) < ring * 0.1);
}

test "Session Kit: every piece of the GM map sounds and stays finite" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/kit/kit.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    for ([_]u8{ 36, 37, 38, 41, 42, 44, 45, 46, 48, 49, 51, 53 }) |pitch| {
        mach.reset(mach.state);
        var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = pitch, .velocity = 1.0 }};
        const e = try testEnergy(mach, &on, 20);
        try testing.expect(e > 0.5);
    }
}

test "Fretwire guitar couples distinct transverse waves and keeps both across legato" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expectEqual(@as(usize, 2), inst.desc.buffer_count);
    const planes = try fyFieldOffset(inst, "StringState.planes");
    const normal = try fyFieldOffset(inst, "StringState.nw");
    const lateral = try fyFieldOffset(inst, "StringState.side-nw");
    const angle = try fyFieldOffset(inst, "StringState.angle");
    var on = [_]machine.NoteEvent{keymap_test.on(60, 0.8)};
    applyControlValue(inst, "gt-planes", 1);
    try testing.expect(try testEnergy(mach, &on, 4) > 0);
    const v = for (0..inst.regionCount()) |i| {
        if (inst.voice_gate[i]) break i;
    } else return error.NoActiveVoice;
    try testing.expect(inst.buffer_mem[0][v].ptr != inst.buffer_mem[1][v].ptr);
    try testing.expectEqual(inst.buffer_mem[0][v].len, inst.buffer_mem[1][v].len);
    const strike = inst.readStateF64(v, angle);
    var a: f64 = 0;
    var b: f64 = 0;
    var ab: f64 = 0;
    for (0..100) |_| {
        _ = try testEnergy(mach, &.{}, 1);
        const x = inst.readStateF64(v, normal);
        const y = inst.readStateF64(v, lateral);
        a += x * x;
        b += y * y;
        ab += x * y;
    }
    // Both components ring, and the lateral component isn't a scaled copy.
    try testing.expect(a > 0 and b > 0 and ab * ab < 0.99 * a * b);
    applyControlValue(inst, "gt-planes", 0.25);
    var hammer = [_]machine.NoteEvent{keymap_test.on(62, 0.7)};
    _ = try testEnergy(mach, &hammer, 8);
    try testing.expectEqual(@as(f32, 62), inst.voice_pitch[v]);
    try testing.expectEqual(strike, inst.readStateF64(v, angle));
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(v, planes));
    applyControlValue(inst, "gt-planes", 0);
    _ = try testEnergy(mach, &.{}, 2);
    try testing.expectEqual(@as(f64, 0), inst.readStateF64(v, planes));
    applyControlValue(inst, "gt-planes", 1);
    _ = try testEnergy(mach, &.{}, 2);
    try testing.expectEqual(@as(f64, 0), inst.readStateF64(v, planes));
    var off = [_]machine.NoteEvent{keymap_test.off(62)};
    _ = try testEnergy(mach, &off, 180);
    try testing.expectEqual(@as(f64, 0), try testEnergy(mach, &.{}, 8));
}

test "Fretwire guitar keeps a bent note on the stopped string across open B" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const string = try fyFieldOffset(inst, "StringState.si");
    const hz = try fyFieldOffset(inst, "StringState.hz");
    const tap = try fyFieldOffset(inst, "StringState.pn1");
    applyControlValue(inst, "gt-hand", 0);
    applyControlValue(inst, "gt-humanize", 0.75);
    for ([_]u8{ 0, 1, 2 }) |motion| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-motion", @floatFromInt(motion));
        var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 17, .pitch = 58, .velocity = 0.85 }};
        try testing.expect(try testEnergy(mach, &on, 6) > 0);
        const voice = for (0..inst.regionCount()) |i| {
            if (inst.voice_note_id[i] == 17) break i;
        } else return error.NoActiveVoice;
        try testing.expectEqual(@as(f64, 3), inst.readStateF64(voice, string));
        const start = inst.readStateF64(voice, hz);
        const before = inst.readStateF64(voice, tap);
        var up = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .expression, .channel = 0, .note_id = 17, .pitch = 60, .velocity = 0, .slide = 0.6 }};
        try testing.expect(try testEnergy(mach, &up, 12) > 0);
        const target = inst.readStateF64(voice, hz);
        try testing.expectApproxEqAbs(@as(f64, 261.626), target, 0.01);
        try testing.expectEqual(@as(f64, if (motion == 2) 4 else 3), inst.readStateF64(voice, string));
        if (motion != 2) try testing.expectApproxEqAbs(before * start / target, inst.readStateF64(voice, tap), 0.001);
    }
}

test "Fretwire ukulele strums high G first and cancels early releases" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "gt-body", 4);
    applyControlValue(inst, "gt-fund", 0.6);
    applyControlValue(inst, "gt-strum", 10);
    var a = [_]machine.NoteEvent{keymap_test.on(69, 0.9)};
    var off = [_]machine.NoteEvent{keymap_test.off(69)};
    // A is last on a downstroke, 30 ms after G.
    try testing.expectEqual(@as(f64, 0), try testEnergy(mach, &a, 2));
    try testing.expectEqual(@as(f64, 0), try testEnergy(mach, &off, 12));
    mach.reset(mach.state);
    var g = [_]machine.NoteEvent{keymap_test.on(67, 0.9)};
    try testing.expect(try testEnergy(mach, &g, 1) > 0);
    mach.reset(mach.state);
    applyControlValue(inst, "gt-strum", -10);
    try testing.expectEqual(@as(f64, 0), try testEnergy(mach, &g, 4));
    try testing.expect(try testEnergy(mach, &.{}, 5) > 0);
}

test "Fretwire guitar restores standard tuning after high-G ukulele" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const open = try fyFieldOffset(inst, "StringParams.o1");
    const count = try fyFieldOffset(inst, "StringParams.n-str");
    const gain = try fyFieldOffset(inst, "StringParams.out-g");
    const base = try fyFieldOffset(inst, "StringParams.body-base");
    _ = try testEnergy(mach, &.{}, 1);
    var standard: [6]f64 = undefined;
    for (&standard, 0..) |*hz, i| hz.* = inst.readParamF64(open + 8 * i);
    const original_gain = inst.readParamF64(gain);
    applyControlValue(inst, "gt-body", 4);
    applyControlValue(inst, "gt-flex", 0.6);
    applyControlValue(inst, "gt-humanize", 0.6);
    applyControlValue(inst, "gt-air", 1);
    applyControlValue(inst, "gt-vol", 0);
    applyControlValue(inst, "gt-symp", 0.3);
    var chord = [_]machine.NoteEvent{ keymap_test.on(60, 0.8), keymap_test.on(64, 0.7), keymap_test.on(67, 0.9), keymap_test.on(69, 0.7) };
    try testing.expect(try testEnergy(mach, &chord, 80) > 0);
    try testing.expectEqual(@as(f64, 4), inst.readParamF64(count));
    try testing.expectEqual(@as(f64, 3), inst.readParamF64(base));
    for ([_]f64{ 261.626, 329.628, 391.995, 440 }, 0..) |hz, i| {
        try testing.expectApproxEqAbs(hz, inst.readParamF64(open + 8 * i), 0.001);
    }
    applyControlValue(inst, "gt-body", 3);
    _ = try testEnergy(mach, &.{}, 12);
    try testing.expectEqual(@as(f64, 6), inst.readParamF64(count));
    try testing.expectEqual(@as(f64, 0), inst.readParamF64(base));
    try testing.expectEqual(original_gain, inst.readParamF64(gain));
    for (standard, 0..) |hz, i| try testing.expectEqual(hz, inst.readParamF64(open + 8 * i));
}

test "Fretwire held finger vibrato stays small, delayed and off open strings" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/bass/bass.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const bend = try fyFieldOffset(inst, "StringState.bend");
    applyControlValue(inst, "bs-humanize", 1);
    applyControlValue(inst, "bs-fretless", 1);
    applyControlValue(inst, "bs-slap-at", 105);
    applyControlValue(inst, "bs-buzz", 1);
    for ([_]u8{ 28, 43 }) |key| {
        mach.reset(mach.state);
        var on = [_]machine.NoteEvent{keymap_test.on(key, 1)};
        try testing.expect(try testEnergy(mach, &on, 14) > 0);
        const voice = for (0..inst.regionCount()) |i| {
            if (inst.voice_gate[i]) break i;
        } else return error.NoActiveVoice;
        try testing.expectEqual(@as(f64, 0), inst.readStateF64(voice, bend));
        try testing.expectEqual(@as(f64, 1), inst.readStateF64(voice, try fyFieldOffset(inst, "StringState.board")));
        try testing.expectEqual(@as(f64, 0), inst.readStateF64(voice, try fyFieldOffset(inst, "StringState.accent")));
        var low: f64 = 0;
        var high: f64 = 0;
        for (0..120) |_| {
            _ = try testEnergy(mach, &.{}, 1);
            const cents = inst.readStateF64(voice, bend);
            try testing.expect(@abs(cents) <= 1.7);
            low = @min(low, cents);
            high = @max(high, cents);
        }
        if (key == 28) {
            try testing.expect(low == 0 and high == 0);
        } else {
            try testing.expect(low < -0.3 and high > 0.3);
        }
    }
}

test "Fretwire bass switches articulation on fresh attacks at the velocity threshold" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/bass/bass.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const active = struct {
        fn voice(m: *FyRawMachine) !usize {
            for (0..m.regionCount()) |i| if (m.voice_gate[i]) return i;
            return error.NoActiveVoice;
        }
    }.voice;
    const accent = try fyFieldOffset(inst, "StringState.accent");
    const drive = try fyFieldOffset(inst, "StringState.tg");
    const shape = try fyFieldOffset(inst, "StringState.shp");
    applyControlValue(inst, "bs-slap-at", 105);
    applyControlValue(inst, "bs-hand", 1.5);
    var soft = [_]machine.NoteEvent{keymap_test.on(28, 104.0 / 127.0)};
    try testing.expect(try testEnergy(mach, &soft, 10) > 0);
    try testing.expectEqual(@as(f64, 0), inst.readStateF64(try active(inst), accent));
    var hammer = [_]machine.NoteEvent{keymap_test.on(30, 1)};
    _ = try testEnergy(mach, &hammer, 1);
    try testing.expectEqual(@as(f32, 30), inst.voice_pitch[try active(inst)]);
    try testing.expectEqual(@as(f64, 0), inst.readStateF64(try active(inst), accent));

    mach.reset(mach.state);
    var thumb = [_]machine.NoteEvent{keymap_test.on(28, 105.0 / 127.0)};
    try testing.expect(try testEnergy(mach, &thumb, 8) > 0);
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(try active(inst), accent));
    try testing.expect(inst.readStateF64(try active(inst), drive) > 1);
    applyControlValue(inst, "bs-slap-at", 127);
    _ = try testEnergy(mach, &.{}, 2);
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(try active(inst), accent));

    mach.reset(mach.state);
    var pop = [_]machine.NoteEvent{keymap_test.on(40, 1)};
    try testing.expect(try testEnergy(mach, &pop, 8) > 0);
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(try active(inst), accent));
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(try active(inst), shape));
    try testing.expectEqual(@as(f64, 1), inst.readStateF64(try active(inst), drive));

    // The four frets see different returning waves. All should move,
    // with finite output through the attack, decay and release.
    const travel = try fyFieldOffset(inst, "StringState.travel");
    const voice = try active(inst);
    var previous: f64 = 0;
    for (0..4) |i| {
        const displacement = inst.readStateF64(voice, travel + i * @sizeOf(f64));
        try testing.expect(std.math.isFinite(displacement));
        try testing.expect(displacement != 0 and displacement != previous);
        previous = displacement;
    }
    try testing.expect(inst.readStateF64(voice, try fyFieldOffset(inst, "StringState.contact")) > 0);
    _ = try testEnergy(mach, &.{}, 64);
    var off = [_]machine.NoteEvent{keymap_test.off(40)};
    // Give the shared body 0.75 seconds to finish ringing.
    _ = try testEnergy(mach, &off, 141);
    try testing.expectEqual(@as(f64, 0), try testEnergy(mach, &.{}, 8));
}

test "raw DSP2 voice machine with a buffer: one ring per voice" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/bass/bass.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Fretwire's strings are each a delay loop: every voice region gets
    // its own ring, injected at the request's offsets, and none share one.
    try testing.expectEqual(@as(usize, 1), inst.desc.buffer_count);
    const req = inst.desc.buffers[0];
    const voices = inst.desc.voices;
    try testing.expect(voices > 1);
    for (0..voices) |v| {
        const ring = inst.buffer_mem[0][v];
        try testing.expect(ring.len > 0);
        const ptr_bits: *align(8) const usize = @ptrCast(@alignCast(&inst.state_buf[v * MAX_STATE + req.ptr_offset]));
        try testing.expectEqual(@intFromPtr(ring.ptr), ptr_bits.*);
        if (v > 0) try testing.expect(ring.ptr != inst.buffer_mem[0][v - 1].ptr);
    }
    try testing.expectEqual(@as(usize, 0), inst.buffer_mem[0][voices].len);
}

/// Render `n` samples of an effect fed one impulse (`amp_l`, `amp_r`) at
/// sample 0, after applying `sets` (control id, value). Caller frees.
const ParamSet = struct { []const u8, f64 };
fn renderEffectImpulse(path: []const u8, sets: []const ParamSet, amp_l: f32, amp_r: f32, n: usize) ![2][]f32 {
    const inst = try FyRawMachine.create(testing.allocator, path);
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    for (sets) |st| mach.set_param.?(mach.state, st[0], st[1]);
    const block = 256;
    var in_l: [block]f32 = @splat(0);
    var in_r: [block]f32 = @splat(0);
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.tempo_bpm = 120;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;
    const out_l = try testing.allocator.alloc(f32, n);
    errdefer testing.allocator.free(out_l);
    const out_r = try testing.allocator.alloc(f32, n);
    var pos: usize = 0;
    while (pos < n) : (pos += block) {
        in_l[0] = if (pos == 0) amp_l else 0;
        in_r[0] = if (pos == 0) amp_r else 0;
        const m = @min(block, n - pos);
        testRender(mach, &ctx, out_l[pos..][0..m], out_r[pos..][0..m]);
    }
    return .{ out_l, out_r };
}

/// Index of the largest |x| in `xs[from..to]`, and its magnitude.
fn peakIn(xs: []const f32, from: usize, to: usize) struct { at: usize, v: f32 } {
    var best: f32 = 0;
    var at: usize = from;
    for (xs[from..@min(to, xs.len)], from..) |x, i| if (@abs(x) > best) {
        best = @abs(x);
        at = i;
    };
    return .{ .at = at, .v = best };
}

fn nearSample(at: usize, want: usize) bool {
    return @abs(@as(i64, @intCast(at)) - @as(i64, @intCast(want))) <= 2;
}

test "delay STEREO: each side echoes on its own ring, R at TIME * RATIO + OFFSET" {
    // 0.25 s left; 3:2 ratio (index 5) plus 10 ms on the right.
    const sets = [_]ParamSet{ .{ "delay-time", 0.25 }, .{ "delay-fb", 0 }, .{ "delay-mix", 1 }, .{ "delay-ratio", 5 }, .{ "delay-offset", 0.01 } };
    const only_l = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 1, 0, 30_000);
    defer for (only_l) |o| testing.allocator.free(o);
    const pl = peakIn(only_l[0], 16, only_l[0].len);
    try testing.expect(nearSample(pl.at, 12_000));
    try testing.expect(pl.v > 0.9);
    try testing.expect(peakIn(only_l[1], 0, only_l[1].len).v < 1e-6); // nothing leaks to R
    const only_r = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 0, 1, 30_000);
    defer for (only_r) |o| testing.allocator.free(o);
    const pr = peakIn(only_r[1], 16, only_r[1].len);
    try testing.expect(nearSample(pr.at, 18_000 + 480));
    try testing.expect(peakIn(only_r[0], 0, only_r[0].len).v < 1e-6);
}

test "delay PING: a hit bounces L, R, L at the left and right times" {
    // PING (mode 1), 0.1 s left, 2:1 right = 0.2 s; FB 0.5.
    const sets = [_]ParamSet{ .{ "delay-mode", 1 }, .{ "delay-time", 0.1 }, .{ "delay-ratio", 6 }, .{ "delay-fb", 0.5 }, .{ "delay-mix", 1 }, .{ "delay-damp", 16000 } };
    const out = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 1, 1, 40_000);
    defer for (out) |o| testing.allocator.free(o);
    // First repeat on the left at 4800, then the right at 4800 + 9600,
    // then the left again at 2 * 4800 + 9600.
    const l1 = peakIn(out[0], 16, 9_000);
    try testing.expect(nearSample(l1.at, 4_800));
    try testing.expect(peakIn(out[1], 16, 9_000).v < 1e-6);
    const r1 = peakIn(out[1], 9_000, 16_000);
    try testing.expect(nearSample(r1.at, 14_400));
    try testing.expect(r1.v < l1.v * 0.7 and r1.v > l1.v * 0.3); // one pass of FB 0.5
    const l2 = peakIn(out[0], 16_000, 24_000);
    try testing.expect(nearSample(l2.at, 19_200));
}

test "delay WIDE: one ring, the right output tapped at the right time" {
    const sets = [_]ParamSet{ .{ "delay-mode", 2 }, .{ "delay-time", 0.1 }, .{ "delay-fb", 0 }, .{ "delay-mix", 1 }, .{ "delay-offset", 0.015 } };
    const out = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 1, 0, 12_000);
    defer for (out) |o| testing.allocator.free(o);
    try testing.expect(nearSample(peakIn(out[0], 16, 12_000).at, 4_800));
    const r = peakIn(out[1], 16, 12_000);
    try testing.expect(nearSample(r.at, 4_800 + 720));
    try testing.expect(r.v > 0.45); // the mono sum of an L-only hit
}

test "delay FREEZE holds the loop; TAPE at FB 1.1 self-oscillates but stays bounded" {
    // Freeze after the hit is in the ring: render the impulse, then flip.
    {
        const inst = try FyRawMachine.create(testing.allocator, "machines/delay2/delay2.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        mach.set_param.?(mach.state, "delay-time", 0.05);
        mach.set_param.?(mach.state, "delay-fb", 0);
        mach.set_param.?(mach.state, "delay-mix", 1);
        const block = 256;
        var in_l: [block]f32 = @splat(0);
        const in_ports = [_][*]const f32{ &in_l, &in_l };
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.block_size = block;
        ctx.audio_in = @ptrCast(&in_ports[0]);
        ctx.audio_in_count = 2;
        var l: [block]f32 = @splat(0);
        var r: [block]f32 = @splat(0);
        in_l[0] = 1;
        testRender(mach, &ctx, &l, &r);
        in_l[0] = 0;
        mach.set_param.?(mach.state, "delay-freeze", 1);
        var late: f32 = 0;
        for (0..400) |bi| { // ~2.1 s: some 40 loops
            testRender(mach, &ctx, &l, &r);
            if (bi >= 380) for (l) |x| {
                late = @max(late, @abs(x));
            };
        }
        try testing.expect(late > 0.9); // no decay while frozen
    }
    {
        const sets = [_]ParamSet{ .{ "delay-char", 1 }, .{ "delay-time", 0.05 }, .{ "delay-fb", 1.1 }, .{ "delay-mix", 1 } };
        const out = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 1, 1, 480_000);
        defer for (out) |o| testing.allocator.free(o);
        var peak: f32 = 0;
        for (out[0]) |x| {
            try testing.expect(std.math.isFinite(x));
            peak = @max(peak, @abs(x));
        }
        try testing.expect(peak < 4);
        try testing.expect(peakIn(out[0], 430_000, 480_000).v > 0.1); // still ringing
    }
}

test "delay: every mode and character renders the same with and without branching" {
    defer dsp_versioning = true;
    for ([_]f64{ 0, 1, 2 }) |mode| for ([_]f64{ 0, 1, 2 }) |ch| for ([_]f64{ 0, 0.6 }) |drive| {
        const sets = [_]ParamSet{ .{ "delay-mode", mode }, .{ "delay-char", ch }, .{ "delay-drive", drive }, .{ "delay-time", 0.03 }, .{ "delay-fb", 0.7 }, .{ "delay-mod", 0.5 }, .{ "delay-duck", 0.5 }, .{ "delay-ratio", 5 } };
        var outs: [2][2][]f32 = undefined;
        for ([_]bool{ true, false }, 0..) |v, i| {
            dsp_versioning = v;
            outs[i] = try renderEffectImpulse("machines/delay2/delay2.fy", &sets, 0.8, 0.3, 8_000);
        }
        defer for (outs) |o| for (o) |x| testing.allocator.free(x);
        for (0..2) |chn| try testing.expectEqualSlices(f32, outs[0][chn], outs[1][chn]);
    };
}

test "kernel ABI: KernelCtx and IoFrame match ctx.fy's Ctx and Io" {
    var host = FyHost.init(testing.allocator);
    defer host.deinit();
    try host.compileFile("kernels/00-primitives/ctx.fy");
    const Check = struct { name: []const u8, off: usize };
    const ctx_fields = [_]Check{
        .{ .name = "Ctx.size", .off = @sizeOf(KernelCtx) },
        .{ .name = "Ctx.sr", .off = @offsetOf(KernelCtx, "sr") },
        .{ .name = "Ctx.inv-sr", .off = @offsetOf(KernelCtx, "inv_sr") },
        .{ .name = "Ctx.tempo", .off = @offsetOf(KernelCtx, "tempo") },
        .{ .name = "Ctx.beat", .off = @offsetOf(KernelCtx, "beat") },
        .{ .name = "Ctx.frames", .off = @offsetOf(KernelCtx, "frames") },
        .{ .name = "Ctx.chan", .off = @offsetOf(KernelCtx, "chan") },
        .{ .name = "Ctx.hz", .off = @offsetOf(KernelCtx, "hz") },
        .{ .name = "Ctx.vel", .off = @offsetOf(KernelCtx, "vel") },
        .{ .name = "Ctx.pitch", .off = @offsetOf(KernelCtx, "pitch") },
        .{ .name = "Ctx.data", .off = @offsetOf(KernelCtx, "data") },
        .{ .name = "Ctx.legato", .off = @offsetOf(KernelCtx, "legato") },
        .{ .name = "Ctx.gain", .off = @offsetOf(KernelCtx, "gain") },
        .{ .name = "Ctx.uni", .off = @offsetOf(KernelCtx, "uni") },
        .{ .name = "Ctx.phase", .off = @offsetOf(KernelCtx, "phase") },
        .{ .name = "Ctx.clock", .off = @offsetOf(KernelCtx, "clock") },
        .{ .name = "Io.size", .off = @sizeOf(IoFrame) },
        .{ .name = "Io.out-l", .off = @offsetOf(IoFrame, "out_l") },
        .{ .name = "Io.out-r", .off = @offsetOf(IoFrame, "out_r") },
        .{ .name = "Io.in-l", .off = @offsetOf(IoFrame, "in_l") },
        .{ .name = "Io.in-r", .off = @offsetOf(IoFrame, "in_r") },
        .{ .name = "Io.det", .off = @offsetOf(IoFrame, "det") },
        .{ .name = "Io.sc-l", .off = @offsetOf(IoFrame, "sc_l") },
        .{ .name = "Io.sc-r", .off = @offsetOf(IoFrame, "sc_r") },
        .{ .name = "Io.cv-l", .off = @offsetOf(IoFrame, "cv_l") },
        .{ .name = "Io.cv-r", .off = @offsetOf(IoFrame, "cv_r") },
    };
    for (ctx_fields) |f| {
        const v = try host.callWord(f.name);
        try testing.expectEqual(Fy.makeInt(@intCast(f.off)), v);
    }
}

test "shared state: voices and the shared word alternate per step, then the word sleeps" {
    const block = 64;
    const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/shared_body.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(inst.shared_caller != null);
    try testing.expect(inst.render_lanes_caller == null); // one voice at a time
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    const on = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 1 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 64, .velocity = 0.5 },
    };
    ctx.note_in = &on;
    ctx.note_in_count = on.len;
    testRender(mach, &ctx, &l, &r);
    // y[n] = y[n-1]/2 + 1.5: 1.5, 2.25, ... -> 3.
    try testing.expectEqual(@as(f32, 1.5), l[0]);
    try testing.expectEqual(@as(f32, 2.25), l[1]);
    try testing.expectApproxEqAbs(@as(f32, 3), l[block - 1], 1e-6);
    // A voice reads the level the shared word left after the step before.
    const seen: *align(1) const f64 = @ptrCast(&inst.stateRegion(0)[16]);
    try testing.expectApproxEqAbs(@as(f64, l[block - 2]) * 0.5, seen.*, 1e-6);

    const off = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0 },
        .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 64, .velocity = 0 },
    };
    ctx.note_in = &off;
    ctx.note_in_count = off.len;
    testRender(mach, &ctx, &l, &r);
    ctx.note_in = null;
    ctx.note_in_count = 0;
    // The body rings down after the voices stop driving it.
    try testing.expect(l[0] > 1.0 and l[0] < 3.0);
    try testing.expect(inst.shared_awake); // its output was loud this block
    testRender(mach, &ctx, &l, &r);
    try testing.expect(!inst.shared_awake); // under the floor all block
    testRender(mach, &ctx, &l, &r);
    for (l) |s| try testing.expectEqual(@as(f32, 0), s);
}

test "shared state: a machine that never idles runs its shared word with no note" {
    const block = 256;
    const inst = try FyRawMachine.create(testing.allocator, "machines/zither/zither.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(inst.shared_caller != null);
    try testing.expect(inst.desc.tail_s < 0);
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    // No disc, no note: silence, though the shared word runs.
    for (0..4) |_| testRender(mach, &ctx, &l, &r);
    for (l) |s| try testing.expectEqual(@as(f32, 0), s);
    // A disc ON drives the strings before any note-on (docs/35).
    inst.setControlNormSnap(controlIndexById(inst, "zi-a-on").?, 1);
    var peak: f32 = 0;
    for (0..40) |_| {
        testRender(mach, &ctx, &l, &r);
        for (l) |s| peak = @max(peak, @abs(s));
    }
    try testing.expect(peak > 1e-3);
}

test "shared state: the shared word sees each step's sample clock; voice-level! keeps a silent voice awake" {
    const block = 63; // odd, so the clock's parity flips between blocks
    const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/shared_clock.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    const on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 1 }};
    ctx.note_in = &on;
    ctx.note_in_count = on.len;
    // The output is 1 on odd samples of the host clock, across blocks.
    var clock: usize = 0;
    for (0..2) |_| {
        testRender(mach, &ctx, &l, &r);
        ctx.note_in = null;
        ctx.note_in_count = 0;
        for (l, 0..) |s, i| try testing.expectEqual(@as(f32, if ((clock + i) % 2 == 1) 1 else 0), s);
        clock += block;
    }

    const off = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0 }};
    ctx.note_in = &off;
    ctx.note_in_count = off.len;
    testRender(mach, &ctx, &l, &r);
    ctx.note_in = null;
    ctx.note_in_count = 0;
    // Released and silent, the voice stays awake while its level field
    // peaks over IDLE_FLOOR in a block (read after every step): 0.9, 0.9^64
    // and 0.9^127 do, 0.9^190 doesn't.
    for (0..2) |_| {
        try testing.expect(!inst.voice_idle[0]);
        testRender(mach, &ctx, &l, &r);
    }
    try testing.expect(!inst.voice_idle[0]);
    testRender(mach, &ctx, &l, &r);
    try testing.expect(inst.voice_idle[0]);
}

test "stereo flag: stereo voices write L and R, stereo effects get one true-stereo pass" {
    const block = 64;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    {
        const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/stereo_voice.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        const on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 1 }};
        ctx.note_in = &on;
        ctx.note_in_count = 1;
        testRender(mach, &ctx, &l, &r);
        try testing.expectEqual(@as(f32, 0.25), l[block - 1]);
        try testing.expectEqual(@as(f32, -0.25), r[block - 1]);
        ctx.note_in = null;
        ctx.note_in_count = 0;
    }
    {
        const inst = try FyRawMachine.create(testing.allocator, "machines/raw_fixtures/stereo_swap.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        var in_l: [block]f32 = @splat(0.5);
        var in_r: [block]f32 = @splat(-0.75);
        const ports = [_][*]const f32{ &in_l, &in_r };
        ctx.audio_in = @ptrCast(&ports[0]);
        ctx.audio_in_count = 2;
        testRender(mach, &ctx, &l, &r);
        try testing.expectEqual(@as(f32, -0.75), l[0]);
        try testing.expectEqual(@as(f32, 0.5), r[0]);
    }
}

test "mono note stack: last-note priority, releasing the sounding note falls back" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/ms20/ms20.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const block = 256;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    const Ev = struct {
        fn on(p: f32) machine.NoteEvent {
            return .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = p, .velocity = 0.8 };
        }
        fn off(p: f32) machine.NoteEvent {
            return .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = p, .velocity = 0 };
        }
    };
    const steps = [_]struct { ev: machine.NoteEvent, gate: bool, pitch: f32 }{
        .{ .ev = Ev.on(48), .gate = true, .pitch = 48 },
        .{ .ev = Ev.on(52), .gate = true, .pitch = 52 }, // newest wins
        .{ .ev = Ev.off(48), .gate = true, .pitch = 52 }, // not sounding: forgotten
        .{ .ev = Ev.on(55), .gate = true, .pitch = 55 },
        .{ .ev = Ev.off(55), .gate = true, .pitch = 52 }, // falls back to held 52
        .{ .ev = Ev.off(52), .gate = false, .pitch = 52 }, // stack empty: release
    };
    for (steps) |st| {
        const evs = [_]machine.NoteEvent{st.ev};
        ctx.note_in = &evs;
        ctx.note_in_count = 1;
        testRender(mach, &ctx, &l, &r);
        try testing.expectEqual(st.gate, inst.voice_gate[0]);
        try testing.expectEqual(st.pitch, inst.voice_pitch[0]);
    }
}

test "knob smoothing: drags glide over ~20 ms, param sets snap" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var ci: usize = 0;
    while (!std.mem.eql(u8, inst.desc.controls[ci].idSlice(), "jn-level")) ci += 1;

    const block = 256;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r); // settle

    inst.setControlNormSnap(ci, 0.0);
    testRender(mach, &ctx, &l, &r);
    try testing.expectEqual(@as(f32, 0.0), inst.smooth_norm[ci]);

    // A drag to 1.0 covers 1 - exp(-5.33 ms / 20 ms) ~ 23% in one block.
    inst.setControlNorm(ci, 1.0);
    testRender(mach, &ctx, &l, &r);
    try testing.expect(inst.smooth_norm[ci] > 0.18 and inst.smooth_norm[ci] < 0.30);
    var blk: usize = 0;
    while (blk < 80) : (blk += 1) testRender(mach, &ctx, &l, &r); // ~430 ms
    try testing.expectEqual(@as(f32, 1.0), inst.smooth_norm[ci]); // settles exactly

    // Host param sets (presets, project load) jump.
    mach.set_param.?(mach.state, "jn-level", 0.0);
    testRender(mach, &ctx, &l, &r);
    try testing.expectEqual(@as(f32, 0.0), inst.smooth_norm[ci]);
}

test "voice service: idle voices are skipped, wake on note-on, sleep after release" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    for (inst.voice_idle[0..8]) |idle| try testing.expect(idle);

    const block = 256;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    const on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0.8 }};
    ctx.note_in = &on;
    ctx.note_in_count = 1;
    testRender(mach, &ctx, &l, &r);
    try testing.expect(!inst.voice_idle[0]);
    for (inst.voice_idle[1..8]) |idle| try testing.expect(idle);

    const off = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0 }};
    ctx.note_in = &off;
    testRender(mach, &ctx, &l, &r);
    try testing.expect(!inst.voice_idle[0]); // still ringing out
    ctx.note_in = null;
    ctx.note_in_count = 0;
    var blk: usize = 0;
    while (blk < 1000 and !inst.voice_idle[0]) : (blk += 1) testRender(mach, &ctx, &l, &r);
    try testing.expect(inst.voice_idle[0]); // release finished -> asleep
    for (l) |x| try testing.expect(@abs(x) < 1e-5);
}

test "delay SYNC follows ctx.tempo: quarter-note echo lands on the beat" {
    const cases = [_]struct { bpm: f64, echo_at: usize }{
        .{ .bpm = 120, .echo_at = 24_000 }, // 0.5 s
        .{ .bpm = 90, .echo_at = 32_000 }, // 0.667 s
    };
    for (cases) |cs| {
        const inst = try FyRawMachine.create(testing.allocator, "machines/delay2/delay2.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        mach.set_param.?(mach.state, "delay-sync", 1); // SYNC
        mach.set_param.?(mach.state, "delay-div", 4); // 1/4
        mach.set_param.?(mach.state, "delay-fb", 0);
        mach.set_param.?(mach.state, "delay-mix", 1);

        const block = 256;
        var in_l: [block]f32 = @splat(0);
        const in_ports = [_][*]const f32{ &in_l, &in_l };
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.block_size = block;
        ctx.tempo_bpm = cs.bpm;
        ctx.audio_in = @ptrCast(&in_ports[0]);
        ctx.audio_in_count = 2;
        var l: [block]f32 = @splat(0);
        var r: [block]f32 = @splat(0);
        var best: f32 = 0;
        var best_at: usize = 0;
        var pos: usize = 0;
        while (pos < cs.echo_at + 2 * block) : (pos += block) {
            in_l[0] = if (pos == 0) 1.0 else 0.0;
            testRender(mach, &ctx, &l, &r);
            for (l, 0..) |x, i| if (pos + i > 16 and @abs(x) > best) {
                best = @abs(x);
                best_at = pos + i;
            };
        }
        try testing.expect(best > 0.5);
        try testing.expect(@abs(@as(i64, @intCast(best_at)) - @as(i64, @intCast(cs.echo_at))) <= 2);
    }
}

/// Energy of `xs` (both channels) in [from, to) samples.
fn energyIn(out: [2][]f32, from: usize, to: usize) f64 {
    var e: f64 = 0;
    for (out) |ch| for (ch[from..to]) |x| {
        e += @as(f64, x) * x;
    };
    return e;
}

test "verb BLOOM spreads the attack without starving the hall tail" {
    var onset: [2]f64 = undefined;
    var total: [2]f64 = undefined;
    for (0..2) |i| {
        const sets = [_]ParamSet{ .{ "verb-bloom", @floatFromInt(i) }, .{ "verb-mix", 1 }, .{ "verb-mod", 0 } };
        const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 1, 96_000);
        defer for (out) |o| testing.allocator.free(o);
        onset[i] = energyIn(out, 0, 3_600);
        total[i] = energyIn(out, 0, 96_000);
    }
    try testing.expect(onset[1] < onset[0] * 0.7);
    try testing.expect(total[1] > total[0] * 0.7 and total[1] < total[0] * 1.3);
}

test "verb DECAY is in seconds for every algorithm" {
    // 60 dB per DECAY seconds is 20 dB (x100 in energy) per third of it:
    // compare two windows a third of DECAY apart, well into the tail.
    for ([_]f64{ 0, 1, 2 }) |algo| {
        const rt = 1.5;
        const sets = [_]ParamSet{ .{ "verb-algo", algo }, .{ "verb-decay", rt }, .{ "verb-mix", 1 }, .{ "verb-damp", 16000 }, .{ "verb-tone", 18000 }, .{ "verb-mod", 0 } };
        const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 1, 96_000);
        defer for (out) |o| testing.allocator.free(o);
        const w = 4_800;
        const a = energyIn(out, 24_000, 24_000 + w);
        const b = energyIn(out, 48_000, 48_000 + w);
        const db = 10 * std.math.log10(a / b);
        // 0.5 s apart at RT 1.5 s: 20 dB, give or take the damping and modes.
        try testing.expect(db > 16 and db < 25);
    }
}

test "verb BASS rings the lows longer, EARLY adds reflections, the image survives HALL" {
    const Band = struct {
        // Energy under ~200 Hz: a two-pole lowpass over the signal.
        fn low(out: [2][]f32, from: usize, to: usize) f64 {
            var e: f64 = 0;
            for (out) |ch| {
                var z1: f64 = 0;
                var z2: f64 = 0;
                for (ch[0..to], 0..) |x, i| {
                    z1 += (x - z1) * 0.026;
                    z2 += (z1 - z2) * 0.026;
                    if (i >= from) e += z2 * z2;
                }
            }
            return e;
        }
    };
    for ([_]f64{ 0, 2 }) |algo| {
        var lows: [2]f64 = undefined;
        for ([_]f64{ 1, 2.5 }, 0..) |bass, i| {
            const sets = [_]ParamSet{ .{ "verb-algo", algo }, .{ "verb-decay", 1.0 }, .{ "verb-bass", bass }, .{ "verb-mix", 1 } };
            const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 1, 72_000);
            defer for (out) |o| testing.allocator.free(o);
            lows[i] = Band.low(out, 48_000, 72_000);
        }
        try testing.expect(lows[1] > lows[0] * 10); // 2.5x the low decay
    }
    {
        // Reflections arrive in the first 60 ms, before a long predelay.
        var early: [2]f64 = undefined;
        for ([_]f64{ 0, 1 }, 0..) |e, i| {
            const sets = [_]ParamSet{ .{ "verb-algo", 1 }, .{ "verb-early", e }, .{ "verb-predelay", 0.2 }, .{ "verb-mix", 1 } };
            const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 1, 4_800);
            defer for (out) |o| testing.allocator.free(o);
            early[i] = energyIn(out, 0, 4_800);
        }
        try testing.expect(early[0] < 1e-12);
        try testing.expect(early[1] > 0.01);
    }
    {
        // A hard-left hit stays left early on in the HALL.
        const sets = [_]ParamSet{ .{ "verb-algo", 2 }, .{ "verb-mix", 1 }, .{ "verb-predelay", 0.001 } };
        const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 0, 9_600);
        defer for (out) |o| testing.allocator.free(o);
        var el: f64 = 0;
        var er: f64 = 0;
        for (out[0][0..4_800], out[1][0..4_800]) |l, r| {
            el += @as(f64, l) * l;
            er += @as(f64, r) * r;
        }
        try testing.expect(el > er * 2);
    }
}

test "verb: every algorithm, BASS, EARLY and the gate render the same with and without branching" {
    defer dsp_versioning = true;
    for ([_]f64{ 0, 1, 2 }) |algo| for ([_]f64{ 1, 1.8 }) |bass| for ([_]f64{ 0, 0.7 }) |early| for ([_]f64{ 0, 1 }) |gate| {
        const sets = [_]ParamSet{ .{ "verb-algo", algo }, .{ "verb-bass", bass }, .{ "verb-early", early }, .{ "verb-mode", gate }, .{ "verb-decay", 2 }, .{ "verb-lowcut", 120 } };
        var outs: [2][2][]f32 = undefined;
        for ([_]bool{ true, false }, 0..) |v, i| {
            dsp_versioning = v;
            outs[i] = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 0.8, 0.3, 6_000);
        }
        defer for (outs) |o| for (o) |x| testing.allocator.free(x);
        for (0..2) |chn| try testing.expectEqualSlices(f32, outs[0][chn], outs[1][chn]);
    };
}

test "verb: sweeping SIZE and DECAY while it rings stays finite and bounded" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/verb2/verb2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const block = 256;
    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 96_000; // the regions are sized for 96 kHz
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    var seed: u32 = 1;
    for (0..600) |bi| {
        for (&in_l, &in_r) |*a, *b| {
            seed = seed *% 1664525 +% 1013904223;
            a.* = (@as(f32, @floatFromInt(seed >> 9)) / 8388608.0 - 1) * 0.5;
            b.* = -a.*;
        }
        const t: f64 = @floatFromInt(bi);
        mach.set_param.?(mach.state, "verb-algo", @floor(@mod(t / 100, 3)));
        mach.set_param.?(mach.state, "verb-size", 1.0 + 0.5 * @sin(t * 0.05));
        mach.set_param.?(mach.state, "verb-decay", 20 + 19 * @sin(t * 0.031));
        mach.set_param.?(mach.state, "verb-predelay", 0.12 + 0.12 * @sin(t * 0.07));
        mach.set_param.?(mach.state, "verb-dens", @floor(@mod(t / 37, 3)));
        mach.set_param.?(mach.state, "verb-bloom", 0.5 + 0.5 * @sin(t * 0.02));
        testRender(mach, &ctx, &l, &r);
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl) and std.math.isFinite(sr));
            try testing.expect(@abs(sl) < 20 and @abs(sr) < 20);
        }
    }
}

/// Normalized echo density [Abel and Huang 2006] of a window: the share
/// of samples over its standard deviation, over a Gaussian's share
/// (0.3173). Sparse echoes read near 0, a diffuse tail about 1.
fn echoDensity(xs: []const f32) f64 {
    var ss: f64 = 0;
    for (xs) |x| ss += @as(f64, x) * x;
    const sd = @sqrt(ss / @as(f64, @floatFromInt(xs.len)));
    var over: f64 = 0;
    for (xs) |x| {
        if (@abs(x) > sd) over += 1;
    }
    return over / @as(f64, @floatFromInt(xs.len)) / 0.31731050786291415;
}

/// Seconds for the Schroeder energy decay of `xs` to fall from -5 to -25
/// dB, times 3: a T60 estimate.
fn schroederT60(xs: []const f32, sr: f64) f64 {
    var total: f64 = 0;
    for (xs) |x| total += @as(f64, x) * x;
    var rest = total;
    var t5: ?usize = null;
    for (xs, 0..) |x, i| {
        rest -= @as(f64, x) * x;
        const db = 10 * std.math.log10(@max(rest, 1e-300) / total);
        if (t5 == null and db < -5) t5 = i;
        if (db < -25) return 3 * @as(f64, @floatFromInt(i - (t5 orelse i))) / sr;
    }
    return 0;
}

test "verb: VELVET scatters the hall's echoes and keeps its decay" {
    const n = 48_000 * 3;
    var densities: [3]f64 = undefined;
    var t60s: [3]f64 = undefined;
    for (0..3) |d| {
        // No input diffusion: the tank's own density is what shows.
        const sets = [_]ParamSet{
            .{ "verb-algo", 2 },                .{ "verb-diff", 0 },         .{ "verb-mix", 1 },
            .{ "verb-decay", 2 },               .{ "verb-predelay", 0.001 }, .{ "verb-mod", 0 },
            .{ "verb-dens", @floatFromInt(d) },
        };
        const out = try renderEffectImpulse("machines/verb2/verb2.fy", &sets, 1, 1, n);
        defer testing.allocator.free(out[0]);
        defer testing.allocator.free(out[1]);
        for (out[0]) |x| try testing.expect(std.math.isFinite(x));
        // 20 ms windows from 80 to 180 ms
        var acc: f64 = 0;
        for (0..5) |w| acc += echoDensity(out[0][48 * (80 + 20 * w) ..][0 .. 48 * 20]);
        densities[d] = acc / 5;
        t60s[d] = schroederT60(out[0], 48_000);
    }
    // Measured: CLASSIC 0.24 there (separate echoes), VELVET 0.92.
    try testing.expect(densities[0] < 0.5);
    try testing.expect(densities[1] > 0.8);
    try testing.expect(densities[2] > 0.8);
    try testing.expect(@abs(t60s[2] / t60s[1] - 1) < 0.05);
    // The scattering delays are counted in the loop gains: the decay
    // moves 3.5% [the paper's modal spread], under the 5% JND.
    try testing.expect(@abs(t60s[1] / t60s[0] - 1) < 0.1);
}

test "raw DSP2 reverb machine: wide decorrelated tail" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/verb2/verb2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Centered impulse in: the tail must ring on both channels but differ
    // between them (decorrelated tap sets), and stay finite.
    const block = 512;
    var in_l: [block]f32 = @splat(0);
    var in_r: [block]f32 = @splat(0);
    in_l[0] = 0.9;
    in_r[0] = 0.9;
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;

    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    var tail_l: f64 = 0;
    var tail_r: f64 = 0;
    var lr_diff: f64 = 0;
    var blk: usize = 0;
    while (blk < 60) : (blk += 1) {
        testRender(mach, &ctx, &l, &r);
        if (blk == 0) {
            in_l[0] = 0;
            in_r[0] = 0;
        }
        if (blk >= 20) {
            for (l, r) |sl, sr| {
                tail_l += @abs(sl);
                tail_r += @abs(sr);
                lr_diff += @abs(sl - sr);
            }
        }
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl));
            try testing.expect(std.math.isFinite(sr));
        }
    }
    try testing.expect(tail_l > 0.5); // the tank rings well past the impulse
    try testing.expect(tail_r > 0.5);
    try testing.expect(lr_diff > 0.1 * tail_l); // channels are decorrelated
}

test "deesser leaves low tones and links high-band attenuation" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/deesser/deesser.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const block = 512;
    var left: [block]f32 = undefined;
    var right: [block]f32 = undefined;
    const inputs = [_][*]const f32{ &left, &right };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&inputs[0]);
    ctx.audio_in_count = 2;
    var l: [block]f32 = undefined;
    var r: [block]f32 = undefined;
    for ([_]f64{ 375, 12000 }) |freq| {
        for (0..block) |i| {
            left[i] = @floatCast(0.25 * @sin(2 * std.math.pi * freq * @as(f64, @floatFromInt(i)) / 48000));
            right[i] = left[i] * 0.125;
        }
        for (0..6) |_| testRender(mach, &ctx, &l, &r);
        var energy: f64 = 0;
        for (l, r) |x, y| {
            try testing.expectApproxEqAbs(x * 0.125, y, 0.00001);
            energy += x * x;
        }
        const ratio = @sqrt(energy / (block * 0.25 * 0.25 / 2));
        if (freq < 1000) {
            try testing.expectApproxEqAbs(@as(f64, 1), ratio, 0.001);
        } else {
            try testing.expect(ratio > 0.35 and ratio < 0.65);
        }
    }
}

test "raw DSP2 compressor machine: stereo-linked gain" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/comp2/comp2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Loud tone on L only, quiet tone on R: linked detection means the
    // loud left channel must pull the quiet right channel down by the
    // same gain. With per-channel (unlinked) detection R would stay ~1:1.
    const block = 512;
    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;

    var l: [block]f32 = undefined;
    var r: [block]f32 = undefined;
    var phase: f64 = 0;
    var blk: usize = 0;
    var r_gain_db: f64 = 0;
    while (blk < 40) : (blk += 1) {
        for (&in_l, &in_r) |*a, *b| {
            const s = @sin(phase);
            phase += 2.0 * std.math.pi * 1000.0 / 48_000.0;
            a.* = @floatCast(0.9 * s); // ~ -1 dBFS: far over the -18 dB threshold
            b.* = @floatCast(0.02 * s); // ~ -34 dBFS: far under it
        }
        testRender(mach, &ctx, &l, &r);
        if (blk == 39) {
            var in_e: f64 = 0;
            var out_e: f64 = 0;
            for (in_r, r) |x, y| {
                in_e += @as(f64, x) * x;
                out_e += @as(f64, y) * y;
            }
            r_gain_db = 10.0 * std.math.log10(out_e / in_e);
        }
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl));
            try testing.expect(std.math.isFinite(sr));
        }
    }
    // Default: thresh -18, ratio 4 -> the ~-1 dBFS left drives ~12 dB of
    // reduction, which must land on the quiet right channel too.
    try testing.expect(r_gain_db < -8.0);
    try testing.expect(r_gain_db > -20.0);
}

test "limiter2: a transient over the ceiling is ramped down in the lookahead, not clipped" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/limiter2/limiter2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // A quiet 1 kHz bed with a 1-sample spike and a 0.5 ms 3 kHz burst,
    // both 6 dB over the -0.3 dB ceiling. A lookahead limiter has its gain
    // down by the time each reaches the output; a clipper pins it there.
    // The gain it applied (out / delayed in) must move smoothly.
    const block = 256;
    const blocks = 40;
    const total = block * blocks;
    const ceil: f32 = @floatCast(std.math.pow(f64, 10.0, -0.3 / 20.0));
    var in_all: [total]f32 = undefined;
    for (&in_all, 0..) |*x, i| {
        const t: f64 = @as(f64, @floatFromInt(i)) / 48_000.0;
        x.* = @floatCast(0.05 * @sin(2.0 * std.math.pi * 1000.0 * t));
        if (i == 4000) x.* = 2 * ceil;
        if (i >= 7000 and i < 7024) x.* = @floatCast(2 * ceil * @sin(2.0 * std.math.pi * 3000.0 * @as(f64, @floatFromInt(i - 7000)) / 48_000.0 + 0.5));
    }
    var out_all: [total]f32 = undefined;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in_count = 2;
    for (0..blocks) |b| {
        const in = in_all[b * block ..][0..block];
        const in_ports = [_][*]const f32{ in, in };
        ctx.audio_in = @ptrCast(&in_ports[0]);
        var r: [block]f32 = undefined;
        testRender(mach, &ctx, out_all[b * block ..][0..block], &r);
        try testing.expectEqualSlices(f32, out_all[b * block ..][0..block], &r);
    }
    const lat = mach.latencySamples();
    try testing.expect(lat > 0);
    var peak: f32 = 0;
    var max_step: f32 = 0;
    var prev: ?struct { g: f32, n: usize } = null;
    for (lat..total) |n| {
        const y = out_all[n];
        const x = in_all[n - lat];
        peak = @max(peak, @abs(y));
        // Near zero crossings out / in is noise; skipped samples count
        // toward the next step's span.
        if (@abs(x) < 0.02) continue;
        const g = y / x;
        if (prev) |p| max_step = @max(max_step, @abs(g - p.g) / @as(f32, @floatFromInt(n - p.n)));
        prev = .{ .g = g, .n = n };
    }
    try testing.expect(peak <= ceil + 1e-6);
    // The ramp moves the gain ~0.005 per sample at the default 2 ms
    // lookahead; a clip jumps ~0.5.
    try testing.expect(max_step < 0.01);
}

test "Verb, C-Beam, Juniper, Profit-5, Juno, chorus and Passenger restore missing switches with legacy sound and honor explicit settings" {
    for ([_]struct { []const u8, []const u8, []const u8, f64 }{
        .{ "machines/verb2/verb2.fy", "verb-dens", "VerbParams.dens", 2 },
        .{ "machines/verb2/verb2.fy", "verb-algo", "VerbParams.algo", 2 },
        .{ "machines/cs80/cs80.fy", "cb-board", "CbParams.board", 1 },
        .{ "machines/jp8/jp8.fy", "jp-model", "JpParams.model", 1 },
        .{ "machines/profit5/profit5.fy", "p5-ftype", "P5Params.ftype", 3 },
        .{ "machines/cream/cream.fy", "cr-vco", "CreamParams.analog", 1 },
        .{ "machines/cream/cream.fy", "cr-ladder", "CreamParams.sweet", 1 },
        .{ "machines/juno2/juno2.fy", "jn-model", "JunoParams.model", 2 },
        .{ "machines/chorus2/chorus2.fy", "chorus-lpf", "ChorusParams.lpf", 1 },
    }) |case| {
        const inst = try FyRawMachine.create(testing.allocator, case[0]);
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        const offset = try fyFieldOffset(inst, case[2]);
        inst.syncRawParams(48_000, 120);
        try testing.expectEqual(case[3], inst.readParamF64(offset));
        try testing.expectEqual(@as(f64, 0), machine.Machine.savedDefault(case[1], case[3]));
        const saved = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"params\":{\"jn-model\":2,\"chorus-lpf\":1,\"cr-vco\":1,\"cr-ladder\":1,\"p5-ftype\":3,\"jp-model\":1,\"cb-board\":1,\"verb-dens\":2,\"verb-algo\":2}}", .{});
        defer saved.deinit();
        mach.restoreLegacySwitches(saved.value.object);
        adoptImpl(inst);
        inst.syncRawParams(48_000, 120);
        try testing.expectEqual(case[3], inst.readParamF64(offset));
        mach.restoreLegacySwitches(.empty);
        adoptImpl(inst);
        inst.syncRawParams(48_000, 120);
        try testing.expectEqual(@as(f64, 0), inst.readParamF64(offset));
    }
}

test "raw DSP2 chorus machine: inverted-LFO stereo spread" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/chorus2/chorus2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    inst.syncRawParams(48_000, 120);
    const tone = try fyFieldOffset(inst, "ChorusParams.tone-a");
    try testing.expectApproxEqAbs(@as(f64, 0.61803398875), inst.readParamF64(tone), 0.00001);

    // Mono tone in: with SPREAD = 1 the two channels' modulated taps run
    // mirrored LFOs, so the wet outputs must differ; the difference is
    // the whole point of the Juno stereo.
    const block = 512;
    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;

    var l: [block]f32 = undefined;
    var r: [block]f32 = undefined;
    var phase: f64 = 0;
    var energy: f64 = 0;
    var lr_diff: f64 = 0;
    var blk: usize = 0;
    while (blk < 30) : (blk += 1) {
        for (&in_l, &in_r) |*a, *b| {
            const s: f32 = @floatCast(0.5 * @sin(phase));
            phase += 2.0 * std.math.pi * 440.0 / 48_000.0;
            a.* = s;
            b.* = s;
        }
        testRender(mach, &ctx, &l, &r);
        if (blk >= 10) {
            for (l, r) |sl, sr| {
                energy += @abs(sl);
                lr_diff += @abs(sl - sr);
            }
        }
        for (l, r) |sl, sr| {
            try testing.expect(std.math.isFinite(sl));
            try testing.expect(std.math.isFinite(sr));
        }
    }
    try testing.expect(energy > 1.0);
    try testing.expect(lr_diff > 0.02 * energy);
}

test "Ju-Know IR3109 starts without a DCO and stays bounded across the cutoff range" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    inst.syncRawParams(48_000, 120);
    const model = try fyFieldOffset(inst, "JunoParams.model");
    try testing.expectEqual(@as(f64, 2), inst.readParamF64(model));

    applyControlValue(inst, "jn-saw", 0);
    applyControlValue(inst, "jn-env", 0);
    applyControlValue(inst, "jn-sus", 1);
    applyControlValue(inst, "jn-cutoff", 1000);
    applyControlValue(inst, "jn-res", 1);
    adoptImpl(inst);
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.9 },
    };
    _ = try testEnergy(mach, &events, 64);
    try testing.expectEqual(@as(f64, 2), inst.readParamF64(model));
    const ringing = try testEnergy(mach, events[0..0], 16);
    try testing.expect(ringing > 1 and ringing < 8192);

    // Check pitch over 100 ms of steady oscillation with no oscillator input.
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 240;
    var l: [240]f32 = @splat(0);
    var r: [240]f32 = @splat(0);
    var prev: f32 = 0;
    var crossings: usize = 0;
    for (0..20) |_| {
        testRender(mach, &ctx, &l, &r);
        for (l) |sample| {
            if (prev <= 0 and sample > 0) crossings += 1;
            prev = sample;
        }
    }
    try testing.expect(crossings >= 99 and crossings <= 101);

    applyControlValue(inst, "jn-saw", 1);
    applyControlValue(inst, "jn-pulse", 1);
    applyControlValue(inst, "jn-sub", 1);
    for ([_]f64{ 30, 12000, 200, 16000, 500 }) |cutoff| {
        applyControlValue(inst, "jn-cutoff", cutoff);
        adoptImpl(inst);
        const energy = try testEnergy(mach, events[0..0], 32);
        try testing.expect(energy > 0.01 and energy < 32768);
    }
    applyControlValue(inst, "jn-model", 1);
    adoptImpl(inst);
    try testing.expect(try testEnergy(mach, events[0..0], 4) > 0.01);
    try testing.expectEqual(@as(f64, 1), inst.readParamF64(model));
}

test "Ju-Know defaults to the original voice and COLOR spreads phase and AGE timing" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    inst.syncRawParams(48_000, 120);
    try testing.expectEqual(@as(f64, 0), inst.readParamF64(try fyFieldOffset(inst, "JunoParams.color")));

    applyControlValue(inst, "jn-color", 1);
    applyControlValue(inst, "jn-age", 1);
    applyControlValue(inst, "jn-pulse", 1);
    applyControlValue(inst, "jn-atk", 0.1);
    adoptImpl(inst);
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 2, .pitch = 60, .velocity = 0.9 },
    };
    try testing.expect(try testEnergy(mach, &events, 4) > 0.01);
    const phase = try fyFieldOffset(inst, "JunoState.phase");
    const level = try fyFieldOffset(inst, "JunoState.env") + try fyFieldOffset(inst, "EnvRc.level");
    try testing.expect(@abs(inst.readStateF64(0, phase) - inst.readStateF64(1, phase)) > 0.1);
    try testing.expect(@abs(inst.readStateF64(0, level) - inst.readStateF64(1, level)) > 0.0001);
}

test "raw DSP2 juno machine: polyphonic chord through the voice pool" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expectEqual(@as(usize, 8), inst.desc.voices);

    // C major triad on, then release only the E: C and G keep sounding.
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 64, .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 67, .velocity = 0.9 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 512;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;

    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    testRender(mach, &ctx, &l, &r);

    // Three voices gated on distinct pitches.
    var gated: usize = 0;
    for (inst.voice_gate[0..8]) |g| {
        if (g) gated += 1;
    }
    try testing.expectEqual(@as(usize, 3), gated);

    // Release the E by pitch.
    var off = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 64, .velocity = 0 },
    };
    ctx.note_in = @ptrCast(off[0..].ptr);
    ctx.note_in_count = 1;
    var blk: usize = 0;
    var energy: f64 = 0;
    while (blk < 20) : (blk += 1) {
        testRender(mach, &ctx, &l, &r);
        ctx.note_in_count = 0; // only the first block carries the off
        for (l) |x| {
            try testing.expect(std.math.isFinite(x));
            energy += @abs(x);
        }
    }
    gated = 0;
    for (inst.voice_gate[0..8]) |g| {
        if (g) gated += 1;
    }
    try testing.expectEqual(@as(usize, 2), gated);
    try testing.expect(energy > 5.0); // held C+G still sounding
}

test "raw DSP2 funk machine: bypass at 0, same response at any level, linked stereo" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/funk/funk.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // A plucked-string groove: a 220 Hz saw-ish note every 250 ms,
    // decaying. L at `gl`, R at `gr` (both scaled by `k`).
    const block = 512;
    const blocks = 96; // ~1 s
    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    const in_ports = [_][*]const f32{ &in_l, &in_r };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&in_ports[0]);
    ctx.audio_in_count = 2;
    var l: [block]f32 = undefined;
    var r: [block]f32 = undefined;
    const Out = struct { l: [block * blocks]f32, r: [block * blocks]f32, in_l: [block * blocks]f32 };
    const run = struct {
        fn pass(mc: machine.Machine, cx: *machine.MachineCtx, il: *[block]f32, ir: *[block]f32, ol: *[block]f32, or_: *[block]f32, k: f64, gr: f64, out: *Out) void {
            mc.reset(mc.state);
            var blk: usize = 0;
            while (blk < blocks) : (blk += 1) {
                for (il, ir, 0..) |*aa, *bb, i| {
                    const n: f64 = @floatFromInt(blk * block + i);
                    const t = @mod(n, 12000.0);
                    var s: f64 = 0;
                    var h: usize = 1;
                    while (h <= 8) : (h += 1) {
                        const hf: f64 = @floatFromInt(h);
                        s += @sin(2.0 * std.math.pi * 220.0 * hf * n / 48000.0) / hf;
                    }
                    const v = k * 0.4 * @exp(-t / 3000.0) * s;
                    aa.* = @floatCast(v);
                    bb.* = @floatCast(v * gr);
                }
                mc.render(mc.state, cx, ol, or_);
                @memcpy(out.l[blk * block ..][0..block], ol);
                @memcpy(out.r[blk * block ..][0..block], or_);
                @memcpy(out.in_l[blk * block ..][0..block], il);
            }
        }
    };
    const a = try testing.allocator.create(Out);
    defer testing.allocator.destroy(a);
    const b = try testing.allocator.create(Out);
    defer testing.allocator.destroy(b);

    // FUNK 0: the host runs the pass-through word, bit-exact.
    inst.setControlNormSnap(0, 0.0);
    run.pass(mach, &ctx, &in_l, &in_r, &l, &r, 1.0, 1.0, a);
    try testing.expectEqualSlices(f32, &a.in_l, &a.l);

    // FUNK 0.6: the same part 18 dB down comes out the same shape, 18 dB
    // down [the detector reads each note against the part's own level].
    inst.setControlNormSnap(0, 0.6);
    run.pass(mach, &ctx, &in_l, &in_r, &l, &r, 1.0, 1.0, a);
    run.pass(mach, &ctx, &in_l, &in_r, &l, &r, 0.125, 1.0, b);
    var e: f64 = 0;
    var d: f64 = 0;
    for (a.l[24000..], b.l[24000..]) |x, y| {
        e += @as(f64, x) * x;
        const diff = @as(f64, x) - 8.0 * @as(f64, y);
        d += diff * diff;
    }
    try testing.expect(std.math.isFinite(e) and e > 1.0);
    try testing.expect(d / e < 0.01); // under -20 dB

    // Linked stereo: R 20 dB under L follows L's sweep, so it is L's
    // output scaled, not a filter of its own.
    run.pass(mach, &ctx, &in_l, &in_r, &l, &r, 1.0, 0.1, a);
    var dl: f64 = 0;
    var el: f64 = 0;
    for (a.l[24000..], a.r[24000..]) |x, y| {
        el += @as(f64, x) * x;
        const diff = @as(f64, x) - 10.0 * @as(f64, y);
        dl += diff * diff;
    }
    try testing.expect(dl / el < 0.01);
}

test "raw DSP2 sampler machine: asset loads and polyphonic notes sound" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // The bundled keymap loaded into the arena and got injected into params.
    try testing.expectEqual(@as(usize, 1), inst.desc.asset_count);
    try testing.expect(inst.desc.assets[0].keymap);
    try testing.expectEqual(@as(usize, 1), inst.asset_keymap[0].count);
    try testing.expect(inst.asset_keymap[0].pool.len > 1000);
    const off = inst.desc.assets[0].ptr_offset;
    const ptr_bits: *align(8) const usize = @ptrCast(@alignCast(&inst.params_buf[off]));
    try testing.expectEqual(@intFromPtr(inst.asset_keymap[0].pool.ptr), ptr_bits.*);
    try testing.expectEqual(@as(usize, 8), inst.desc.voices);

    // Two-note chord through the voice pool produces sound; reset silences.
    var events = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 57, .velocity = 0.9 }, // A3 = root
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 64, .velocity = 0.9 },
    };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 512;
    ctx.note_in = @ptrCast(events[0..].ptr);
    ctx.note_in_count = events.len;

    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    var energy: f64 = 0;
    var blk: usize = 0;
    while (blk < 8) : (blk += 1) {
        testRender(mach, &ctx, &l, &r);
        ctx.note_in_count = 0;
        for (l) |x| {
            try testing.expect(std.math.isFinite(x));
            energy += @abs(x);
        }
    }
    try testing.expect(energy > 1.0); // the sample is playing

    // Runtime hot-swap (the path the LOAD button drives, minus the dialog):
    // the params pointer must follow the new buffer, the peak cache rebuild,
    // and the old buffer free without leaking (testing allocator enforces).
    const old_ptr = @intFromPtr(inst.asset_keymap[0].pool.ptr);
    try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/default.wav"));
    const new_ptr = @intFromPtr(inst.asset_keymap[0].pool.ptr);
    try testing.expect(new_ptr != old_ptr); // a fresh allocation
    const pbits: *align(8) const usize = @ptrCast(@alignCast(&inst.params_buf[off]));
    try testing.expectEqual(old_ptr, pbits.*); // published, not yet adopted
    try testing.expect(inst.asset_retired.len > 0); // old pool still alive
    testRender(mach, &ctx, &l, &r);
    try testing.expectEqual(new_ptr, pbits.*);
    inst.asset_retired.collect(inst, FyRawMachine.disposeAsset);
    try testing.expectEqual(@as(usize, 0), inst.asset_retired.len);
    try testing.expectEqual(@as(usize, 1), inst.asset_keymap[0].count);
}

test "sampler CLEAN: pitched up past Nyquist it stays silent, under it the tone keeps its level" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    keymap_test.mkdirs("alias");
    const path = keymap_test.dir ++ "/alias/tone.wav";
    try keymap_test.sine(testing.allocator, path, 10_000, 1.0, 60, null);
    try testing.expect(inst.loadAssetRuntime(0, path));
    try testing.expect(inst.asset_keymap[0].zones[0].mips >= 1);

    // RMS over 0.1..0.3 s of a note at `pitch` (root 60).
    const S = struct {
        fn level(m: machine.Machine, pitch: f32) f64 {
            var ev = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = pitch, .velocity = 1 }};
            var off = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = pitch, .velocity = 0 }};
            var ctx = std.mem.zeroes(machine.MachineCtx);
            ctx.sample_rate = 48_000;
            ctx.block_size = 256;
            ctx.note_in = @ptrCast(&ev);
            ctx.note_in_count = 1;
            var l: [256]f32 = undefined;
            var r: [256]f32 = undefined;
            var e: f64 = 0;
            var n: f64 = 0;
            for (0..80) |b| {
                testRender(m, &ctx, &l, &r);
                ctx.note_in_count = 0;
                if (b >= 19 and b < 56) for (l) |x| {
                    e += @as(f64, x) * x;
                    n += 1;
                };
            }
            ctx.note_in = @ptrCast(&off);
            ctx.note_in_count = 1;
            for (0..40) |_| {
                testRender(m, &ctx, &l, &r);
                ctx.note_in_count = 0;
            }
            return 10 * std.math.log10(e / n + 1e-30);
        }
    };
    const at_root = S.level(mach, 60);
    const fifth = S.level(mach, 67); // 15 kHz
    const over = S.level(mach, 79); // 30 kHz: Hermite folded it to 18 kHz
    const way_over = S.level(mach, 96); // 80 kHz
    try testing.expect(@abs(fifth - at_root) < 1.0);
    try testing.expect(over - at_root < -60);
    try testing.expect(way_over - at_root < -60);
}

test "sampler: a ninth note steals a sounding voice without a step" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    keymap_test.mkdirs("steal");
    const path = keymap_test.dir ++ "/steal/tone.wav";
    try keymap_test.sine(testing.allocator, path, 110, 2.0, 60, .{ 4800, 4800 + 436 * 4 });
    try testing.expect(inst.loadAssetRuntime(0, path));

    var ev: [9]machine.NoteEvent = undefined;
    for (&ev, 0..) |*e, i| e.* = .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = @floatFromInt(48 + i), .velocity = 1 };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 128;
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    var prev: f32 = 0;
    var steady: f32 = 0;
    var at_steal: f32 = 0;
    for (0..120) |b| {
        ctx.note_in_count = 0;
        if (b == 0) {
            ctx.note_in = @ptrCast(&ev);
            ctx.note_in_count = 8;
        }
        if (b == 100) {
            ctx.note_in = @ptrCast(&ev[8]);
            ctx.note_in_count = 1;
        }
        testRender(mach, &ctx, &l, &r);
        for (l) |x| {
            const d = @abs(x - prev);
            prev = x;
            if (b >= 60 and b < 100) steady = @max(steady, d);
            if (b == 100) at_steal = @max(at_steal, d);
        }
    }
    // The steal may not jump further than the chord moves on its own.
    try testing.expect(steady > 0);
    try testing.expect(at_steal < 1.5 * steady);
}

const keymap_test = struct {
    extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern fn close(fd: c_int) c_int;
    extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    const O_WRONLY: c_int = 1;
    const O_CREAT: c_int = 0x200;
    const O_TRUNC: c_int = 0x400;
    const dir = ".zig-cache/tmp/keymap-test";

    fn z(buf: []u8, path: []const u8) [*:0]const u8 {
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return @ptrCast(buf.ptr);
    }

    fn mkdirs(sub: []const u8) void {
        var b: [256]u8 = undefined;
        _ = mkdir(z(&b, ".zig-cache/tmp"), 0o755);
        _ = mkdir(z(&b, dir), 0o755);
        var p: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&p, "{s}/{s}", .{ dir, sub }) catch return;
        _ = mkdir(z(&b, full), 0o755);
    }

    fn put(buf: []u8, at: *usize, bytes: []const u8) void {
        @memcpy(buf[at.*..][0..bytes.len], bytes);
        at.* += bytes.len;
    }

    fn le32(v: u32) [4]u8 {
        return .{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), @truncate(v >> 24) };
    }

    /// 16-bit mono WAV of a sine at hz for secs, with a smpl chunk when
    /// root or loop is given.
    fn sine(alloc: std.mem.Allocator, path: []const u8, hz: f64, secs: f64, root: ?u32, loop: ?[2]u32) !void {
        const sr: u32 = 48_000;
        const n: usize = @intFromFloat(secs * sr);
        const smpl_len: u32 = if (root != null or loop != null) 36 + (if (loop != null) @as(u32, 24) else 0) else 0;
        const total = 12 + 24 + (if (smpl_len > 0) 8 + smpl_len else 0) + 8 + n * 2;
        const buf = try alloc.alloc(u8, total);
        defer alloc.free(buf);
        @memset(buf, 0);
        var at: usize = 0;
        put(buf, &at, "RIFF");
        put(buf, &at, &le32(@intCast(total - 8)));
        put(buf, &at, "WAVEfmt ");
        put(buf, &at, &le32(16));
        put(buf, &at, &.{ 1, 0, 1, 0 });
        put(buf, &at, &le32(sr));
        put(buf, &at, &le32(sr * 2));
        put(buf, &at, &.{ 2, 0, 16, 0 });
        if (smpl_len > 0) {
            put(buf, &at, "smpl");
            put(buf, &at, &le32(smpl_len));
            const base = at;
            at += smpl_len;
            @memcpy(buf[base + 12 ..][0..4], &le32(root orelse 60));
            if (loop) |lp| {
                @memcpy(buf[base + 28 ..][0..4], &le32(1));
                @memcpy(buf[base + 44 ..][0..4], &le32(lp[0]));
                @memcpy(buf[base + 48 ..][0..4], &le32(lp[1] - 1));
            }
        }
        put(buf, &at, "data");
        put(buf, &at, &le32(@intCast(n * 2)));
        for (0..n) |i| {
            const t: f64 = @as(f64, @floatFromInt(i)) / sr;
            const v: i16 = @intFromFloat(@round(0.5 * 32767 * @sin(2 * std.math.pi * hz * t)));
            const u: u16 = @bitCast(v);
            put(buf, &at, &.{ @truncate(u), @truncate(u >> 8) });
        }
        try writeAll(path, buf);
    }

    fn writeAll(path: []const u8, bytes: []const u8) !void {
        var b: [512]u8 = undefined;
        const fd = open(z(&b, path), O_WRONLY | O_CREAT | O_TRUNC, @as(c_int, 0o644));
        if (fd < 0) return error.OpenFailed;
        defer _ = close(fd);
        if (write(fd, bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) return error.WriteFailed;
    }

    /// Play `events` into the first block, render `blocks`, return L.
    fn play(inst: *FyRawMachine, events: []machine.NoteEvent, blocks: usize, out: []f32) void {
        inst.publishZoneEdits();
        defer inst.readZoneMeters();
        const mach = inst.machineInterface();
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.block_size = 512;
        ctx.note_in = @ptrCast(events.ptr);
        ctx.note_in_count = @intCast(events.len);
        var r: [512]f32 = @splat(0);
        for (0..blocks) |bi| {
            testRender(mach, &ctx, out[bi * 512 ..][0..512], &r);
            ctx.note_in_count = 0;
        }
    }

    /// Rising zero crossings per second over x.
    fn freq(x: []const f32) f64 {
        var n: usize = 0;
        var first: ?usize = null;
        var last: usize = 0;
        for (1..x.len) |i| if (x[i - 1] <= 0 and x[i] > 0) {
            if (first == null) first = i;
            last = i;
            n += 1;
        };
        if (n < 2) return 0;
        return @as(f64, @floatFromInt(n - 1)) * 48_000 / @as(f64, @floatFromInt(last - first.?));
    }

    fn rms(x: []const f32) f64 {
        var acc: f64 = 0;
        for (x) |v| acc += @as(f64, v) * v;
        return @sqrt(acc / @as(f64, @floatFromInt(@max(x.len, 1))));
    }

    fn on(pitch: f32, vel: f32) machine.NoteEvent {
        return .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = pitch, .velocity = vel };
    }
    fn off(pitch: f32) machine.NoteEvent {
        return .{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = pitch, .velocity = 0 };
    }
};

test "sampler keymap: a folder of note-named samples maps by key, pitch follows the root" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("tones");
    try T.sine(a, T.dir ++ "/tones/tone_C3.wav", 130.8128, 1.0, null, null);
    try T.sine(a, T.dir ++ "/tones/tone_C5.wav", 523.2511, 1.0, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/tones"));
    try testing.expectEqual(@as(usize, 2), inst.asset_keymap[0].count);

    var out: [(512 * 16)]f32 = @splat(0);
    // E3 falls in C3's half (0..60): 130.81 * 2^(4/12)
    var e1 = [_]machine.NoteEvent{T.on(52, 1)};
    T.play(inst, &e1, 16, &out);
    try testing.expectApproxEqRel(@as(f64, 164.81), T.freq(out[2048..]), 0.01);
    var e1o = [_]machine.NoteEvent{T.off(52)};
    T.play(inst, &e1o, 16, &out);
    // A4 falls in C5's half: 523.25 * 2^(-3/12)
    var e2 = [_]machine.NoteEvent{T.on(69, 1)};
    T.play(inst, &e2, 16, &out);
    try testing.expectApproxEqRel(@as(f64, 440.0), T.freq(out[2048..]), 0.01);
}

test "sampler viewport, snap and key slices publish the playing pool position" {
    var view = WaveView{};
    view.window(0.75, 0.25, 0, 48000);
    try testing.expectEqual(@as(f64, 0.5625), view.left);
    view.window(0, 1, 100, 48000);
    try testing.expectEqual(@as(f64, 0.75), view.left);
    try testing.expectEqual(@as(f64, 0.5), nearestCrossing(&.{ -1, -1, 1, 1 }, 0.25));
    const T = keymap_test;
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    applyControlValue(inst, "smp-slices", 4);
    applyControlValue(inst, "smp-stop", 0.5);
    applyControlValue(inst, "smp-loop", 2);
    const z = inst.asset_keymap[0].zones[0];
    var ev = [_]machine.NoteEvent{T.on(61, 1)};
    var out: [512 * 16]f32 = undefined;
    inst.requestDisplay();
    T.play(inst, &ev, 1, &out);
    inst.requestDisplay();
    try testing.expectApproxEqAbs(z.start + z.len / 8 + 512, inst.display().heads[0], 1.0);
    T.play(inst, &.{}, 16, &out);
    try testing.expect(T.rms(out[15 * 512 ..]) < 0.0001);
}

test "sampler crossfades survive repeated wraps on all clocks" {
    const T = keymap_test;
    const a = testing.allocator;
    for (0..3) |clock| {
        const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, a);
        applyControlValue(inst, "smp-engine", @floatFromInt(clock));
        applyControlValue(inst, "smp-loop", 2);
        applyControlValue(inst, "smp-loop-end", 0.05);
        applyControlValue(inst, "smp-xfade", 0.02);
        var ev = [_]machine.NoteEvent{T.on(57, 1)};
        var out: [512 * 24]f32 = undefined;
        T.play(inst, &ev, 24, &out);
        try testing.expect(T.rms(out[512 * 20 ..]) > 0.01);
        for (out) |x| try testing.expect(std.math.isFinite(x) and @abs(x) < 2);
    }
}

test "sampler keymap: smpl root and loop hold a note past the sample's end" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("");
    // 0.1 s of 480 Hz recorded as B4 (71), looped over its second half
    try T.sine(a, T.dir ++ "/loop.wav", 480, 0.1, 71, .{ 2400, 4800 });
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/loop.wav"));
    const z = inst.asset_keymap[0].zones[0];
    try testing.expectEqual(@as(f64, 71), z.root);
    try testing.expectEqual(keymap.LOOP_ON, z.loop_mode);
    var out: [(512 * 24)]f32 = @splat(0);
    var ev = [_]machine.NoteEvent{T.on(71, 1)};
    T.play(inst, &ev, 24, &out);
    // 0.25 s in, long past the 0.1 s sample, still sounding at pitch
    const tail = out[512 * 20 ..];
    try testing.expect(T.rms(tail) > 0.1);
    try testing.expectApproxEqRel(@as(f64, 480), T.freq(tail), 0.01);
}

test "sampler keymap: drum folder, one-shots ignore note-off, closed hat chokes open" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("kit");
    try T.sine(a, T.dir ++ "/kit/kick.wav", 60, 0.5, null, null);
    try T.sine(a, T.dir ++ "/kit/open hat.wav", 3000, 1.0, null, null);
    try T.sine(a, T.dir ++ "/kit/closed hat.wav", 5000, 0.01, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/kit"));
    try testing.expectEqual(@as(usize, 3), inst.asset_keymap[0].count);

    var out: [(512 * 8)]f32 = @splat(0);
    // kick on and straight off: a one-shot keeps playing
    var k = [_]machine.NoteEvent{ T.on(36, 1), T.off(36) };
    T.play(inst, &k, 8, &out);
    try testing.expect(T.rms(out[512 * 6 ..]) > 0.05);
    try testing.expectApproxEqRel(@as(f64, 60), T.freq(out[512..]), 0.02);
    // let the kick finish
    var none = [_]machine.NoteEvent{};
    var long: [(512 * 48)]f32 = @splat(0);
    T.play(inst, &none, 48, &long);

    // open hat rings; a closed hat silences it within a few ms
    var oh = [_]machine.NoteEvent{T.on(46, 1)};
    T.play(inst, &oh, 4, &out);
    try testing.expect(T.rms(out[512 * 2 .. 512 * 4]) > 0.1);
    var ch = [_]machine.NoteEvent{T.on(42, 1)};
    T.play(inst, &ch, 8, &out);
    // the 10 ms closed hat is over and the open hat is gone
    try testing.expect(T.rms(out[512 * 3 ..]) < 0.001);
}

test "sampler MODEL sets the engine knobs; VARI and FIXED at a low RATE stay in tune" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("clk");
    try T.sine(a, T.dir ++ "/clk/tone_A4.wav", 440, 1.0, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/clk"));
    const find = struct {
        fn of(m: *FyRawMachine, id: []const u8) usize {
            for (m.desc.controls[0..m.desc.control_count], 0..) |*ctl, i| if (std.mem.eql(u8, ctl.idSlice(), id)) return i;
            unreachable;
        }
    }.of;

    // SP-1200: FIXED clock, 26.04 kHz, 12 bits
    const model = find(inst, "smp-model");
    const sp = for (0..inst.desc.controls[model].option_count) |i| {
        if (std.mem.eql(u8, std.mem.span(inst.desc.controls[model].optionLabelZ(i)), "SP-1200")) break i;
    } else unreachable;
    pickOption(inst, model, sp);
    const rate = find(inst, "smp-rate");
    try testing.expectApproxEqRel(@as(f64, 26040), normToValue(inst.desc.controls[rate], inst.controlNorm(rate)), 1e-3);
    try testing.expectEqual(@as(usize, 2), switchIndex(inst.desc.controls[find(inst, "smp-engine")], inst.controlNorm(find(inst, "smp-engine"))));

    var vari: [(512 * 8)]f32 = @splat(0);
    var fixed: [(512 * 8)]f32 = @splat(0);
    var none = [_]machine.NoteEvent{};
    var tail: [(512 * 64)]f32 = @splat(0);
    // the filter keeps the images out of the zero-crossing count
    applyControlValue(inst, "smp-filter", 2000);
    applyControlValue(inst, "smp-rate", 8000);
    // a fifth up: 659 Hz off an 8 kHz store
    var ev = [_]machine.NoteEvent{T.on(76, 1)};
    applyControlValue(inst, "smp-engine", 2);
    T.play(inst, &ev, 8, &fixed);
    T.play(inst, &none, 64, &tail);
    applyControlValue(inst, "smp-engine", 1);
    T.play(inst, &ev, 8, &vari);
    for (fixed, vari) |x, y| try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
    try testing.expectApproxEqRel(@as(f64, 659.26), T.freq(vari[512 .. 512 * 6]), 0.02);
    try testing.expectApproxEqRel(@as(f64, 659.26), T.freq(fixed[512 .. 512 * 6]), 0.02);
    // the two clocks put different steps on the output
    var diff: f64 = 0;
    for (fixed[512..], vari[512..]) |x, y| diff += @abs(@as(f64, x) - y);
    try testing.expect(diff / @as(f64, @floatFromInt(fixed.len - 512)) > 1e-3);
}

test "sampler zones: CUT overrides the pack's choke per zone" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("cutkit");
    try T.sine(a, T.dir ++ "/cutkit/snare.wav", 200, 0.01, null, null);
    try T.sine(a, T.dir ++ "/cutkit/open hat.wav", 3000, 1.0, null, null);
    try T.sine(a, T.dir ++ "/cutkit/closed hat.wav", 5000, 0.01, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/cutkit"));
    const km = &inst.asset_keymap[0];
    const idx = struct {
        fn of(k: *const keymap.Keymap, name: []const u8) usize {
            for (k.names[0..k.count], 0..) |nm, i| if (std.mem.eql(u8, nm.slice(), name)) return i;
            unreachable;
        }
    }.of;
    var out: [(512 * 8)]f32 = @splat(0);
    var none = [_]machine.NoteEvent{};
    var long: [(512 * 96)]f32 = @splat(0);

    // OFF on the open hat: the closed hat no longer cuts it
    inst.zone_edits.cut[idx(km, "open hat")] = 1;
    var oh = [_]machine.NoteEvent{T.on(46, 1)};
    T.play(inst, &oh, 2, &out);
    var ch = [_]machine.NoteEvent{T.on(42, 1)};
    T.play(inst, &ch, 8, &out);
    try testing.expect(T.rms(out[512 * 3 ..]) > 0.1);
    T.play(inst, &none, 96, &long);

    // snare and open hat in group 1: the snare cuts the hat
    inst.zone_edits.cut[idx(km, "open hat")] = 2;
    inst.zone_edits.cut[idx(km, "snare")] = 2;
    T.play(inst, &oh, 2, &out);
    var sn = [_]machine.NoteEvent{T.on(38, 1)};
    T.play(inst, &sn, 8, &out);
    try testing.expect(T.rms(out[512 * 3 ..]) < 0.001);
}

test "sampler zones: a reversed copy loads from the zones JSON, plays and writes back" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("revkit");
    try T.sine(a, T.dir ++ "/revkit/snare.wav", 200, 0.05, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/revkit"));
    const km = &inst.asset_keymap[0];
    try testing.expectEqual(@as(usize, 1), km.count);
    const snare_key = km.zones[0].lo_key;

    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"snare":{"level":-3},"snare 2":{"level":-6,"copy":"snare","key":60,"reverse":true}}
    , .{});
    defer parsed.deinit();
    applyZonesJsonImpl(inst, parsed.value);
    try testing.expectEqual(@as(usize, 2), km.count);
    const fwd = km.samples(km.zones[0]);
    const back = km.samples(km.zones[1]);
    try testing.expectEqual(fwd.len, back.len);
    for (fwd, 0..) |v, i| try testing.expectEqual(v, back[back.len - 1 - i]);
    try testing.expectEqual(@as(f64, 60), km.zones[1].lo_key);
    try testing.expectEqual(snare_key, km.zones[0].lo_key);
    try testing.expectEqual(@as(f64, -6), inst.zone_edits.level[1]);
    try testing.expectEqual(@as(f64, -3), inst.zone_edits.level[0]);

    var out: [(512 * 4)]f32 = @splat(0);
    var ev = [_]machine.NoteEvent{T.on(60, 1)};
    T.play(inst, &ev, 4, &out);
    try testing.expect(T.rms(out[0..]) > 0.01);

    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(a);
    try writeZonesJsonImpl(inst, &json, a);
    try testing.expect(std.mem.indexOf(u8, json.items, "\"snare 2\":{\"level\":-6") != null);
    try testing.expect(std.mem.indexOf(u8, json.items, "\"reverse\":true,\"copy\":\"snare\",\"key\":60}") != null);

    // a preset without zones drops the copy
    resetZoneEdits(inst);
    try testing.expectEqual(@as(usize, 1), km.count);
}

test "sampler keymap: sfz round robin alternates per key" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("rr");
    try T.sine(a, T.dir ++ "/rr/one.wav", 220, 0.2, null, null);
    try T.sine(a, T.dir ++ "/rr/two.wav", 330, 0.2, null, null);
    try T.writeAll(T.dir ++ "/rr/test.sfz",
        \\<group> key=57 seq_length=2 loop_mode=one_shot
        \\<region> sample=one.wav seq_position=1
        \\<region> sample=two.wav seq_position=2
    );
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/rr/test.sfz"));
    var out: [(512 * 24)]f32 = @splat(0);
    var ev = [_]machine.NoteEvent{T.on(57, 1)};
    for ([_]f64{ 220, 330, 220, 330 }) |want| {
        // 24 blocks outlast the 0.2 s one-shot, so notes don't overlap
        T.play(inst, &ev, 24, &out);
        try testing.expectApproxEqRel(want, T.freq(out[512 .. 512 * 12]), 0.01);
    }
}

test "sampler keymap: a release zone plays at note-off, in the same voice" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("relz");
    try T.sine(a, T.dir ++ "/relz/body.wav", 220, 2.0, null, null);
    try T.sine(a, T.dir ++ "/relz/thump.wav", 330, 0.3, null, null);
    try T.writeAll(T.dir ++ "/relz/test.sfz",
        \\<region> sample=body.wav key=57
        \\<region> sample=thump.wav key=57 trigger=release rt_decay=20
    );
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/relz/test.sfz"));
    applyControlValue(inst, "smp-rel", 0.01);
    var out: [(512 * 12)]f32 = @splat(0);
    // held: only the body, at pitch
    var on = [_]machine.NoteEvent{T.on(57, 1)};
    T.play(inst, &on, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 220), T.freq(out[1024..]), 0.01);
    const held_s: f64 = 12.0 * 512.0 / 48000.0;
    // released: the body's 10 ms release is over, the thump rings
    var off = [_]machine.NoteEvent{T.off(57)};
    T.play(inst, &off, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 330), T.freq(out[2048 .. 512 * 8]), 0.01);
    try testing.expect(!inst.voice_idle[0]);
    // rt_decay: 20 dB per second held
    const want = 0.5 * std.math.pow(f64, 10, -20 * held_s / 20) * 0.7 / std.math.sqrt2;
    try testing.expectApproxEqRel(want, T.rms(out[2048 .. 512 * 8]), 0.1);
    // a second note-off starts nothing
    var none = [_]machine.NoteEvent{};
    var tail: [(512 * 32)]f32 = @splat(0);
    T.play(inst, &none, 32, &tail);
    var again: [(512 * 8)]f32 = @splat(0);
    T.play(inst, &off, 8, &again);
    try testing.expect(T.rms(&again) < 1e-4);
}

test "sampler keymap: swapping to a smaller keymap mid-note doesn't read the old pool" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("swap");
    try T.sine(a, T.dir ++ "/swap/long_A3.wav", 220, 3.0, null, null);
    try T.sine(a, T.dir ++ "/swap/short_A3.wav", 220, 0.05, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/swap/long_A3.wav"));
    var out: [(512 * 200)]f32 = @splat(0);
    // a note deep into the 3 s sample, far past the short one's end
    var ev = [_]machine.NoteEvent{T.on(57, 1)};
    T.play(inst, &ev, 200, &out);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/swap/short_A3.wav"));
    var none = [_]machine.NoteEvent{};
    var after: [(512 * 4)]f32 = @splat(0);
    T.play(inst, &none, 4, &after);
    for (after) |x| try testing.expectEqual(@as(f32, 0), x);
    // and the new map plays
    T.play(inst, &ev, 4, &after);
    try testing.expect(T.rms(&after) > 0.01);
}

test "unfairlight edits stay in RAM and only affect the selected segments" {
    const T = keymap_test;
    const a = testing.allocator;
    var dry: [4096]f32 = undefined;
    for (0..5) |edit| {
        for (0..800) |idx| {
            const j: i32 = @intCast(idx);
            const addr = segmentAddress(edit, j, 128, 710);
            if (j < 128 or j >= 710) try testing.expectEqual(j, addr) else try testing.expect(addr >= 128 and addr < 710);
        }
        const inst = try FyRawMachine.create(a, "machines/unfairlight/unfairlight.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, a);
        applyControlValue(inst, "cmi-edit", @floatFromInt(edit));
        applyControlValue(inst, "cmi-loop-start", 4);
        applyControlValue(inst, "cmi-loop-end", 9);
        var ev = [_]machine.NoteEvent{T.on(57, 1)};
        var out: [4096]f32 = undefined;
        T.play(inst, &ev, 8, &out);
        if (edit == 0) dry = out else {
            try testing.expectEqualSlices(f32, dry[0..960], out[0..960]);
            try testing.expect(!std.mem.eql(f32, dry[1536..2560], out[1536..2560]));
            for (out) |x| try testing.expect(std.math.isFinite(x));
        }
    }
}

test "unfairlight: 16 KB of voice RAM at RATE, segment loops, in tune on the card's clock" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("cmi");
    try T.sine(a, T.dir ++ "/cmi/tone_A3.wav", 220, 3.0, null, null);
    const inst = try FyRawMachine.create(a, "machines/unfairlight/unfairlight.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/cmi/tone_A3.wav"));
    applyControlValue(inst, "cmi-rate", 16384);
    applyControlValue(inst, "cmi-filter", 255);
    var out: [(512 * 150)]f32 = @splat(0);
    var tail: [(512 * 40)]f32 = @splat(0);
    // a fifth up, held: in tune, and the RAM (16384 samples at 16384 Hz,
    // 1 s at the root, 2/3 s a fifth up) runs out
    var ev = [_]machine.NoteEvent{T.on(64, 1)};
    T.play(inst, &ev, 150, &out);
    try testing.expectApproxEqRel(@as(f64, 329.63), T.freq(out[512 .. 512 * 50]), 0.003);
    try testing.expect(T.rms(out[512 * 20 .. 512 * 55]) > 0.05);
    try testing.expect(T.rms(out[512 * 66 ..]) < 1e-4);
    var off = [_]machine.NoteEvent{T.off(64)};
    T.play(inst, &off, 40, &tail);
    // looped on segments 0..127: still sounding past the RAM's end
    applyControlValue(inst, "cmi-loop", 1);
    T.play(inst, &ev, 150, &out);
    try testing.expect(T.rms(out[512 * 100 ..]) > 0.05);
    for (out) |x| try testing.expect(std.math.isFinite(x));
    T.play(inst, &off, 40, &tail);

    // START: 96 segments in, unlooped, the note runs out after the last 32
    applyControlValue(inst, "cmi-loop", 0);
    applyControlValue(inst, "cmi-start", 96);
    var at_root = [_]machine.NoteEvent{T.on(57, 1)};
    T.play(inst, &at_root, 150, &out);
    try testing.expect(T.rms(out[512 * 2 .. 512 * 20]) > 0.05);
    try testing.expect(T.rms(out[512 * 40 ..]) < 1e-4);
    var off57 = [_]machine.NoteEvent{T.off(57)};
    T.play(inst, &off57, 40, &tail);

    // VIB: a semitone of vibrato at 2 Hz sweeps the pitch around the root
    applyControlValue(inst, "cmi-start", 0);
    applyControlValue(inst, "cmi-loop", 1);
    applyControlValue(inst, "cmi-vib-depth", 1);
    applyControlValue(inst, "cmi-vib-rate", 2);
    T.play(inst, &at_root, 150, &out);
    // a quarter cycle in (125 ms) the pitch is near its top, at 3/4 near its bottom
    const top = T.freq(out[512 * 10 .. 512 * 14]);
    const bottom = T.freq(out[512 * 33 .. 512 * 37]);
    try testing.expect(top > 220.0 * 1.03);
    try testing.expect(bottom < 220.0 / 1.03);
    // over whole cycles it centres on the root
    try testing.expectApproxEqRel(@as(f64, 220), T.freq(out[0 .. 512 * 94]), 0.01);
}

test "sampler keymap: sfz velocity layers and ranges" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("sfz");
    try T.sine(a, T.dir ++ "/sfz/soft.wav", 220, 0.5, null, null);
    try T.sine(a, T.dir ++ "/sfz/hard.wav", 330, 0.5, null, null);
    try T.writeAll(T.dir ++ "/sfz/test.sfz",
        \\<group> lokey=0 hikey=127 pitch_keycenter=a3
        \\<region> sample=soft.wav hivel=63
        \\<region> sample=hard.wav lovel=64
    );
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/sfz/test.sfz"));
    try testing.expectEqual(@as(usize, 2), inst.asset_keymap[0].count);
    var out: [(512 * 12)]f32 = @splat(0);
    var soft = [_]machine.NoteEvent{T.on(57, 0.3)};
    T.play(inst, &soft, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 220), T.freq(out[1024..]), 0.01);
    var so = [_]machine.NoteEvent{T.off(57)};
    T.play(inst, &so, 12, &out);
    var hard = [_]machine.NoteEvent{T.on(57, 0.9)};
    T.play(inst, &hard, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 330), T.freq(out[1024..]), 0.01);
}

test "sampler CLOCK engine: drop-sample playback at BITS stays in tune" {
    const T = keymap_test;
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    applyControlValue(inst, "smp-engine", 1);
    applyControlValue(inst, "smp-bits", 8);
    applyControlValue(inst, "smp-filter", 8000);
    applyControlValue(inst, "smp-trk", 1);
    var out: [(512 * 8)]f32 = @splat(0);
    // the bundled pluck is A3 = 220 Hz; an octave up
    var ev = [_]machine.NoteEvent{T.on(69, 1)};
    T.play(inst, &ev, 8, &out);
    for (out) |x| try testing.expect(std.math.isFinite(x));
    try testing.expect(T.rms(out[512..]) > 0.01);
    try testing.expectApproxEqRel(@as(f64, 440), T.freq(out[512 .. 512 * 5]), 0.02);
}

test "sampler zones: per-zone level, tune and decay; kit labels; edits follow names" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("kit2");
    try T.sine(a, T.dir ++ "/kit2/kick.wav", 100, 1.0, null, null);
    try T.sine(a, T.dir ++ "/kit2/clap.wav", 400, 1.0, null, null);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/kit2"));
    const km = &inst.asset_keymap[0];
    // clap sorts first: zone 0 = clap on 39, zone 1 = kick on 36
    try testing.expectEqualStrings("clap", km.names[0].slice());

    // The piano roll gets the kit's names, sorted by key.
    const labels = mach.noteLabels();
    try testing.expectEqual(@as(usize, 2), labels.len);
    try testing.expectEqual(@as(u8, 36), labels[0].pitch);
    try testing.expectEqualStrings("KICK", labels[0].labelSlice());
    try testing.expectEqualStrings("CLAP", labels[1].labelSlice());

    var out: [(512 * 8)]f32 = @splat(0);
    var ev = [_]machine.NoteEvent{T.on(39, 1)};
    T.play(inst, &ev, 8, &out);
    const flat = T.rms(out[512 * 2 ..]);
    var none = [_]machine.NoteEvent{};
    var long: [(512 * 96)]f32 = @splat(0);
    T.play(inst, &none, 96, &long);

    // LEVEL -12 dB on the clap only, +12 st TUNE on it
    inst.zone_edits.level[0] = -12;
    inst.zone_edits.tune[0] = 12;
    T.play(inst, &ev, 8, &out);
    try testing.expectApproxEqRel(flat * 0.2512, T.rms(out[512 * 2 ..]), 0.03);
    try testing.expectApproxEqRel(@as(f64, 800), T.freq(out[512 * 2 ..]), 0.01);
    try testing.expectEqual(@as(f64, 0), inst.zone_edits.last); // the panel sees which zone played
    T.play(inst, &none, 96, &long);

    // DECAY 50 ms on the kick: gone 0.2 s in
    inst.zone_edits.decay[1] = 0.05;
    var k = [_]machine.NoteEvent{T.on(36, 1)};
    var kout: [(512 * 24)]f32 = @splat(0);
    T.play(inst, &k, 24, &kout);
    try testing.expect(T.rms(kout[512 * 20 ..]) < 1e-4);
    try testing.expect(T.rms(kout[0..1024]) > 0.05);

    // Edits by name: JSON out, reload the kit, they come back.
    var js: std.ArrayList(u8) = .empty;
    defer js.deinit(a);
    try writeZonesJsonImpl(inst, &js, a);
    try testing.expect(std.mem.indexOf(u8, js.items, "\"clap\":{\"level\":-12") != null);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/kit2"));
    try testing.expectEqual(@as(f64, -12), inst.zone_edits.level[0]);
    try testing.expectEqual(@as(f64, 0.05), inst.zone_edits.decay[1]);
    resetZoneEdits(inst);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, js.items, .{});
    defer parsed.deinit();
    applyZonesJsonImpl(inst, parsed.value);
    try testing.expectEqual(@as(f64, 12), inst.zone_edits.tune[0]);

    // A melodic keymap keeps the chromatic roll.
    try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/default.wav"));
    try testing.expectEqual(@as(usize, 0), mach.noteLabels().len);
}

test "raw machine presets: scan factory, save round-trip, apply restores" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Factory presets present and sorted.
    try testing.expect(inst.presets.count >= 2);
    try testing.expect(inst.presets.contains("808-boom"));
    try testing.expect(inst.presets.contains("909-punch"));

    // Move a knob, save, perturb, apply — value comes back. Without a
    // project the save goes to the library: a home folder of the test's.
    var home = try TestHome.init();
    defer home.deinit();
    inst.setControlNorm(0, 0.25);
    const before = normToValue(inst.desc.controls[0], inst.controlNorm(0));
    const idx = savePresetImpl(inst) orelse return error.PresetSaveFailed;
    try testing.expectEqualStrings("User/user-1", inst.presets.names[idx].slice());
    inst.setControlNorm(0, 0.9);
    applyPresetImpl(inst, idx);
    const after = normToValue(inst.desc.controls[0], inst.controlNorm(0));
    try testing.expectApproxEqAbs(before, after, 0.001);
    try testing.expect(inst.presets.contains("808-boom"));
}

/// A home folder of the test's own, so preset saves stay out of the
/// user's (docs/25: Save goes to the library without a project).
const TestHome = struct {
    tmp: std.testing.TmpDir,
    buf: [storage.MAX_PATH]u8 = undefined,
    len: usize = 0,

    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;

    fn init() !TestHome {
        var h = TestHome{ .tmp = std.testing.tmpDir(.{}) };
        var rb: [storage.MAX_PATH]u8 = undefined;
        const rel = try std.fmt.bufPrint(&rb, ".zig-cache/tmp/{s}", .{h.tmp.sub_path});
        const abs = storage.absolute(&h.buf, rel);
        h.len = abs.len;
        var zb: [storage.MAX_PATH]u8 = undefined;
        _ = setenv("SLAB_HOME", (try std.mem.printSentinel(&zb, "{s}", .{abs}, 0)).ptr, 1);
        return h;
    }

    fn path(self: *const TestHome) []const u8 {
        return self.buf[0..self.len];
    }

    fn deinit(self: *TestHome) void {
        _ = unsetenv("SLAB_HOME");
        self.tmp.cleanup();
    }
};

test "raw machine presets: a project's presets live in its package, the library's in the home folder" {
    var home = try TestHome.init();
    defer home.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [storage.MAX_PATH]u8 = undefined;
    const rel = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/Song.slab/project.json", .{tmp.sub_path});
    var ab: [storage.MAX_PATH]u8 = undefined;
    defer storage.setProject(null);
    storage.setProject(storage.absolute(&ab, rel));

    const inst = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    inst.setControlNorm(0, 0.4);
    const p = savePresetNamedImpl(inst, "kick-fat") orelse return error.PresetSaveFailed;
    try testing.expectEqualStrings("Project/kick-fat", inst.presets.names[p].slice());
    const l = savePresetLibraryImpl(inst, "kick-fat") orelse return error.PresetSaveFailed;
    try testing.expectEqualStrings("User/kick-fat", inst.presets.names[l].slice());

    var fb: [storage.MAX_PATH]u8 = undefined;
    const in_pkg = try std.mem.printSentinel(&fb, "{s}/presets/drum2/kick-fat.preset", .{storage.projectDir()}, 0);
    try testing.expect(std.c.access(in_pkg.ptr, 0) == 0);
    var hb: [storage.MAX_PATH]u8 = undefined;
    const in_home = try std.mem.printSentinel(&hb, "{s}/Presets/drum2/kick-fat.preset", .{home.path()}, 0);
    try testing.expect(std.c.access(in_home.ptr, 0) == 0);

    // A new instance sees both banks; factory presets can't be renamed.
    const other = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const om = other.machineInterface();
    defer om.deinit.?(om.state, testing.allocator);
    try testing.expect(other.presets.contains("Project/kick-fat") and other.presets.contains("User/kick-fat"));
    var fi: machine.PresetIndex = 0;
    while (!std.mem.eql(u8, other.presets.names[fi].slice(), "808-boom")) fi += 1;
    try testing.expectEqual(@as(?machine.PresetIndex, null), renamePresetImpl(other, fi, "mine"));
}

test "raw machine presets: modified once a knob leaves the preset, clean when it returns" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/funk/funk.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var idx: ?machine.PresetIndex = null;
    for (inst.presets.names[0..inst.presets.count], 0..) |*pn, i| {
        if (std.mem.eql(u8, pn.slice(), "touch-wah")) idx = @intCast(i);
    }
    const ti = idx orelse return error.PresetMissing;

    try testing.expect(!presetModifiedImpl(inst)); // no preset: never "modified"
    applyPresetImpl(inst, ti);
    try testing.expect(!presetModifiedImpl(inst));
    const at = inst.controlNorm(0);
    inst.setControlNorm(0, 0.9);
    try testing.expect(presetModifiedImpl(inst));
    inst.setControlNorm(0, at);
    try testing.expect(!presetModifiedImpl(inst));
    // A switch counts too.
    inst.setControlRaw(1, 2.0);
    try testing.expect(presetModifiedImpl(inst));

    // A project load marks the preset its settings came from: compared
    // with the file, so settings changed before the save still show.
    inst.setControlNorm(0, 0.9);
    markPresetImpl(inst, @intCast(ti));
    try testing.expect(presetModifiedImpl(inst));
    applyPresetImpl(inst, ti);
    markPresetImpl(inst, @intCast(ti));
    try testing.expect(!presetModifiedImpl(inst));
}

test "raw machine presets: named save + rename round-trip" {
    var home = try TestHome.init();
    defer home.deinit();
    const inst = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);

    // Named save lands a file at the chosen stem and selects it.
    inst.setControlNorm(0, 0.3);
    const before = normToValue(inst.desc.controls[0], inst.controlNorm(0));
    const idx = savePresetNamedImpl(inst, "zz-test-named") orelse return error.PresetSaveFailed;
    try testing.expectEqualStrings("User/zz-test-named", inst.presets.names[idx].slice());

    // Invalid names are refused.
    try testing.expectEqual(@as(?machine.PresetIndex, null), savePresetNamedImpl(inst, "   "));
    try testing.expectEqual(@as(?machine.PresetIndex, null), savePresetNamedImpl(inst, "has/slash"));

    // Rename moves the file; the value survives an apply afterwards.
    const ridx = renamePresetImpl(inst, idx, "zz-test-renamed") orelse return error.PresetRenameFailed;
    try testing.expectEqualStrings("User/zz-test-renamed", inst.presets.names[ridx].slice());
    try testing.expect(!inst.presets.contains("User/zz-test-named"));
    inst.setControlNorm(0, 0.95);
    applyPresetImpl(inst, ridx);
    try testing.expectApproxEqAbs(before, normToValue(inst.desc.controls[0], inst.controlNorm(0)), 0.001);
}

test "automation drives a knob per chunk, follows the curve, and yields to a hand override" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var ci: usize = 0;
    while (!std.mem.eql(u8, inst.desc.controls[ci].idSlice(), "jn-level")) ci += 1;

    // One lane on jn-level: 0 at beat 0 up to 1 at beat 4.
    var snap = std.mem.zeroes(snapshot.TrackSnapshot);
    snap.auto_points[0] = .{ .beat = 0, .value = 0 };
    snap.auto_points[1] = .{ .beat = 4, .value = 1 };
    snap.auto_point_count = 2;
    snap.lanes[0] = .{ .kind = .inst, .control = @intCast(ci), .points_start = 0, .points_count = 2 };
    snap.lane_count = 1;
    var cursors: [snapshot.MAX_LANES_PER_TRACK]u32 = @splat(0);
    const view = snapshot.AutoView{ .snap = &snap, .cursors = &cursors, .kind = .inst };

    const block = 256;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.tempo_bpm = 120;
    ctx.block_size = block;
    ctx.automation = &view;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    inst.setControlNormSnap(ci, 0.9);

    // Playing forward from beat 2: it glides onto the curve, then follows it
    // exactly at each 32-sample chunk.
    const bps = 120.0 / (60.0 * 48_000.0);
    var beat: f64 = 2.0;
    for (0..20) |_| {
        ctx.ppq_position = beat;
        testRender(mach, &ctx, &l, &r);
        beat += block * bps;
    }
    const last_chunk = beat - 32 * bps;
    try testing.expect(inst.auto_locked[ci]);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(last_chunk / 4)), inst.smooth_norm[ci], 1e-5);

    // A held override: the knob goes back to its hand-set base.
    inst.auto_override[ci].store(1, .monotonic);
    for (0..80) |_| {
        ctx.ppq_position = beat;
        testRender(mach, &ctx, &l, &r);
        beat += block * bps;
    }
    try testing.expectApproxEqAbs(@as(f32, 0.9), inst.smooth_norm[ci], 1e-3);
    try testing.expect(!inst.auto_locked[ci]);

    // A machine without its lane in the view ignores it.
    const other = snapshot.AutoView{ .snap = &snap, .cursors = &cursors, .kind = .fx, .fx_uid = 7 };
    try testing.expect(!other.any());
}

test "note ids: a note-off finds its voice by id after the voice was bent" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(inst.note_expr_caller != null);

    const block = 64;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.tempo_bpm = 120;
    ctx.block_size = block;
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    // Two notes, then bend note 1 onto note 2's pitch: they're one pitch now.
    var evs = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 2, .pitch = 67, .velocity = 0.9 },
        .{ .sample_offset = 10, .kind = .expression, .channel = 0, .note_id = 1, .pitch = 67, .velocity = 0 },
    };
    ctx.note_in = &evs;
    ctx.note_in_count = evs.len;
    testRender(mach, &ctx, &l, &r);

    var v1: ?usize = null;
    for (0..inst.regionCount()) |v| if (inst.voice_note_id[v] == 1) {
        v1 = v;
    };
    const voice = v1.?;
    // The bend reached the voice: its advance grew by 7 semitones.
    // SamplerState (kernels/06-voices/sampler.fy): inc, inc0 and bend are
    // its 18th-20th f64 fields.
    const bend = inst.readStateF64(voice, 19 * 8);
    try testing.expectApproxEqAbs(@as(f64, 7), bend, 1e-9);
    const inc = inst.readStateF64(voice, 17 * 8);
    const inc0 = inst.readStateF64(voice, 18 * 8);
    try testing.expectApproxEqAbs(std.math.pow(f64, 2, 7.0 / 12.0), inc / inc0, 1e-6);

    // Releasing note 1 releases its own voice, not note 2's.
    var off = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_off, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0 }};
    ctx.note_in = &off;
    ctx.note_in_count = 1;
    testRender(mach, &ctx, &l, &r);
    try testing.expect(!inst.voice_gate[voice]);
    var still: usize = 0;
    for (0..inst.regionCount()) |v| still += @intFromBool(inst.voice_gate[v] and inst.voice_note_id[v] == 2);
    try testing.expectEqual(@as(usize, 1), still);
}

test "every pitched voice machine takes note expression" {
    const files = [_][]const u8{
        "machines/sampler/sampler.fy", "machines/unfairlight/unfairlight.fy",
        "machines/juno2/juno2.fy",     "machines/fm86/fm86.fy",
        "machines/rhodes/rhodes.fy",   "machines/ms20/ms20.fy",
        "machines/cream/cream.fy",     "machines/profit5/profit5.fy",
    };
    for (files) |f| {
        const inst = try FyRawMachine.create(testing.allocator, f);
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        testing.expect(inst.note_expr_caller != null) catch |err| {
            std.debug.print("{s}: no note-expr word\n", .{f});
            return err;
        };
        // A note, bent an octave up, renders finite.
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.tempo_bpm = 120;
        ctx.block_size = 256;
        var l: [256]f32 = @splat(0);
        var r: [256]f32 = @splat(0);
        var evs = [_]machine.NoteEvent{
            .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 3, .pitch = 48, .velocity = 0.9 },
            .{ .sample_offset = 128, .kind = .expression, .channel = 0, .note_id = 3, .pitch = 60, .velocity = 0 },
        };
        ctx.note_in = &evs;
        ctx.note_in_count = evs.len;
        testRender(mach, &ctx, &l, &r);
        for (l) |x| try testing.expect(std.math.isFinite(x));
    }
}

test "an automated cutoff sweep renders like the knob set by hand at each chunk" {
    const a = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const ma = a.machineInterface();
    defer ma.deinit.?(ma.state, testing.allocator);
    const b = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mb = b.machineInterface();
    defer mb.deinit.?(mb.state, testing.allocator);
    var ci: usize = 0;
    while (!std.mem.eql(u8, a.desc.controls[ci].idSlice(), "jn-cutoff")) ci += 1;

    // Lane: cutoff knob 0.2 → 0.8 over two beats. Gentle enough that each
    // 32-sample chunk moves well under AUTO_JUMP: a steep start would
    // (rightly) glide instead of following, and then the two differ.
    var snap = std.mem.zeroes(snapshot.TrackSnapshot);
    snap.auto_points[0] = .{ .beat = 0, .value = 0.2, .shape = .curve, .tension = -0.3 };
    snap.auto_points[1] = .{ .beat = 2, .value = 0.8 };
    snap.auto_point_count = 2;
    snap.lanes[0] = .{ .kind = .inst, .control = @intCast(ci), .points_start = 0, .points_count = 2 };
    snap.lane_count = 1;
    var cursors: [snapshot.MAX_LANES_PER_TRACK]u32 = @splat(0);
    const view = snapshot.AutoView{ .snap = &snap, .cursors = &cursors, .kind = .inst };
    a.setControlNormSnap(ci, 0.2);
    b.setControlNormSnap(ci, 0.2);

    const sr = 48_000.0;
    const bps = 120.0 / (60.0 * sr);
    const block = 256;
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = sr;
    ctx.tempo_bpm = 120;
    var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 48, .velocity = 0.9 }};
    var la: [block]f32 = @splat(0);
    var ra: [block]f32 = @splat(0);
    var lb: [32]f32 = @splat(0);
    var rb: [32]f32 = @splat(0);
    var max_diff: f32 = 0;
    var energy: f32 = 0;
    var pos: usize = 0;
    while (pos < 48_000) : (pos += block) {
        // A: the lane, one 256-sample block at a time.
        ctx.block_size = block;
        ctx.ppq_position = @as(f64, @floatFromInt(pos)) * bps;
        ctx.automation = &view;
        ctx.note_in = if (pos == 0) &on else null;
        ctx.note_in_count = if (pos == 0) 1 else 0;
        testRender(ma, &ctx, &la, &ra);
        // B: the same values set by hand before each 32-sample chunk.
        var k: usize = 0;
        while (k < block) : (k += 32) {
            const beat = @as(f64, @floatFromInt(pos + k)) * bps;
            b.setControlNormSnap(ci, automation.eval(snap.auto_points[0..2], beat));
            ctx.block_size = 32;
            ctx.ppq_position = beat;
            ctx.automation = null;
            ctx.note_in = if (pos == 0 and k == 0) &on else null;
            ctx.note_in_count = if (pos == 0 and k == 0) 1 else 0;
            testRender(mb, &ctx, &lb, &rb);
            for (la[k .. k + 32], lb) |x, y| {
                max_diff = @max(max_diff, @abs(x - y));
                energy = @max(energy, @abs(x));
            }
        }
    }
    if (max_diff >= 1e-4) std.debug.print("sweep: max diff {d} (energy {d})\n", .{ max_diff, energy });
    try testing.expect(energy > 0.01);
    try testing.expect(max_diff < 1e-4);
}

test "per-note gain scales the sampler voice from its onset" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.tempo_bpm = 120;
    ctx.block_size = 64;
    var l: [64]f32 = @splat(0);
    var r: [64]f32 = @splat(0);
    var evs = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0.9 },
        .{ .sample_offset = 0, .kind = .expression, .channel = 0, .note_id = 1, .pitch = 60, .velocity = 0, .value = -30 },
    };
    ctx.note_in = &evs;
    ctx.note_in_count = evs.len;
    testRender(mach, &ctx, &l, &r);
    for (0..inst.regionCount()) |v| if (inst.voice_note_id[v] == 1) {
        // SamplerState: gain is field 7, gain0 field 22.
        const g = inst.readStateF64(v, 6 * 8);
        const g0 = inst.readStateF64(v, 21 * 8);
        try testing.expect(g0 > 0);
        try testing.expectApproxEqRel(g0 * std.math.pow(f64, 10, -1.5), g, 1e-6);
    };
}

test "sidechain: comp2 compresses its input by the key's level" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/comp2/comp2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(mach.takes_key);

    // A quiet input (far under the -18 dB threshold) and a loud key: keyed,
    // the key's level sets the gain; unkeyed, the input passes ~1:1.
    const block = 512;
    var in_l: [block]f32 = undefined;
    var key_l: [block]f32 = undefined;
    const ports = [_][*]const f32{ &in_l, &in_l, &key_l, &key_l };
    var gains: [2]f64 = undefined;
    for (&gains, [_]u32{ 4, 2 }) |*g, count| {
        mach.reset(mach.state);
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.block_size = block;
        ctx.audio_in = @ptrCast(&ports[0]);
        ctx.audio_in_count = count;
        var l: [block]f32 = undefined;
        var r: [block]f32 = undefined;
        var phase: f64 = 0;
        for (0..40) |blk| {
            for (&in_l, &key_l) |*a, *k| {
                const s = @sin(phase);
                phase += 2.0 * std.math.pi * 1000.0 / 48_000.0;
                a.* = @floatCast(0.02 * s);
                k.* = @floatCast(0.9 * s);
            }
            testRender(mach, &ctx, &l, &r);
            if (blk == 39) {
                var in_e: f64 = 0;
                var out_e: f64 = 0;
                for (in_l, l) |x, y| {
                    in_e += @as(f64, x) * x;
                    out_e += @as(f64, y) * y;
                }
                g.* = 10.0 * std.math.log10(out_e / in_e);
            }
        }
    }
    try testing.expect(gains[0] < -8.0); // keyed: the loud key pulls it down
    try testing.expect(@abs(gains[1]) < 1.0); // unkeyed: untouched
}

test "sidechain: multi2 keyed by its own input is bit-exact, a low key ducks only the lows" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/multi2/multi2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(mach.takes_key);
    for (inst.desc.controls[0..inst.desc.control_count], 0..) |*ctl, i| {
        // every band at 4:1 from -30 dB
        if (std.mem.endsWith(u8, ctl.idSlice(), "-ratio")) inst.setControlNormSnap(i, valueToNorm(ctl.*, 4.0));
        if (std.mem.endsWith(u8, ctl.idSlice(), "-thresh")) inst.setControlNormSnap(i, valueToNorm(ctl.*, -30.0));
    }

    // Input: 60 Hz + 1 kHz at -12 dB each. Key: 60 Hz at 0 dB, or the input.
    const block = 512;
    const blocks = 100;
    var in_l: [block]f32 = undefined;
    var key_l: [block]f32 = undefined;
    var ports = [_][*]const f32{ &in_l, &in_l, &key_l, &key_l };
    const KeyMode = enum { unkeyed, self_key, low_key };
    var outs: [3][block * blocks]f32 = undefined;
    for (&outs, [_]KeyMode{ .unkeyed, .self_key, .low_key }) |*o, mode| {
        mach.reset(mach.state);
        var ctx = std.mem.zeroes(machine.MachineCtx);
        ctx.sample_rate = 48_000;
        ctx.block_size = block;
        ctx.audio_in = @ptrCast(&ports[0]);
        ctx.audio_in_count = if (mode == .unkeyed) 2 else 4;
        ports[2] = if (mode == .self_key) &in_l else &key_l;
        ports[3] = ports[2];
        var l: [block]f32 = undefined;
        var r: [block]f32 = undefined;
        for (0..blocks) |blk| {
            for (&in_l, &key_l, 0..) |*a, *k, i| {
                const t: f64 = @as(f64, @floatFromInt(blk * block + i)) / 48_000.0;
                const lo = @sin(2.0 * std.math.pi * 60.0 * t);
                a.* = @floatCast(0.25 * lo + 0.25 * @sin(2.0 * std.math.pi * 1000.0 * t));
                k.* = @floatCast(lo);
            }
            testRender(mach, &ctx, &l, &r);
            @memcpy(o[blk * block ..][0..block], &l);
        }
    }
    try testing.expectEqualSlices(f32, &outs[0], &outs[1]);

    // Level of one frequency over the last half second [a single-bin DFT].
    const bin = struct {
        fn db(x: []const f32, hz: f64) f64 {
            var re: f64 = 0;
            var im: f64 = 0;
            for (x, 0..) |v, i| {
                const w = 2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / 48_000.0;
                re += @as(f64, v) * @cos(w);
                im += @as(f64, v) * @sin(w);
            }
            return 20.0 * std.math.log10(@sqrt(re * re + im * im) * 2.0 / @as(f64, @floatFromInt(x.len)));
        }
    };
    const tail = block * blocks - 24_000;
    const lo_un = bin.db(outs[0][tail..], 60.0);
    const lo_key = bin.db(outs[2][tail..], 60.0);
    const hi_un = bin.db(outs[0][tail..], 1000.0);
    const hi_key = bin.db(outs[2][tail..], 1000.0);
    try testing.expect(lo_key < lo_un - 4.0); // the loud low key pulls the lows down [-5.9 dB]
    try testing.expect(hi_key > hi_un + 6.0); // the key has no mids: they open up [+9.3 dB]
}

test "sidechain: verb2 GATED opens on the key, not the input" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/verb2/verb2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(mach.takes_key);

    // An impulse fills the tank at block 0; the key stays silent until a
    // hit at block 8. Wet only, so what comes out is the gated tail.
    const block = 512;
    var in_l: [block]f32 = @splat(0);
    var key_l: [block]f32 = @splat(0);
    const ports = [_][*]const f32{ &in_l, &in_l, &key_l, &key_l };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = block;
    ctx.audio_in = @ptrCast(&ports[0]);
    ctx.audio_in_count = 4;
    mach.set_param.?(mach.state, "verb-mode", 1); // GATED
    mach.set_param.?(mach.state, "verb-mix", 1.0);
    mach.set_param.?(mach.state, "verb-decay", 0.95);
    var l: [block]f32 = @splat(0);
    var r: [block]f32 = @splat(0);
    var before: f64 = 0;
    var after: f64 = 0;
    for (0..16) |blk| {
        in_l[0] = if (blk == 0) 0.9 else 0;
        key_l[0] = if (blk == 8) 0.9 else 0;
        testRender(mach, &ctx, &l, &r);
        for (l) |x| {
            if (blk < 8) before += @abs(x) else after += @abs(x);
        }
    }
    // The input's own hit doesn't open the gate: only the key's does.
    try testing.expect(before < 1e-3);
    try testing.expect(after > 0.05);
}

test "limiter2, sat2 and funk report their latency to the host" {
    const cases = .{
        .{ "machines/limiter2/limiter2.fy", 97 }, // LOOK 2 ms at 48 kHz, read a sample late
        .{ "machines/sat2/sat2.fy", 5 },
        .{ "machines/funk/funk.fy", 5 },
    };
    inline for (cases) |cs| {
        const inst = try FyRawMachine.create(testing.allocator, cs[0]);
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        try testing.expectEqual(@as(u32, cs[1]), mach.latencySamples());
    }
}

test "idle hold: a delay holds on for its ring, a limiter for its lookahead, an eq for the default" {
    const cases = .{
        .{ "machines/delay2/delay2.fy", 148_800 }, // the 3.1 s rings at 48 kHz
        .{ "machines/limiter2/limiter2.fy", 576 + 97 }, // 12 ms ring + its latency
        .{ "machines/eq2/eq2.fy", 100 },
    };
    inline for (cases) |cs| {
        const inst = try FyRawMachine.create(testing.allocator, cs[0]);
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        try testing.expectEqual(@as(u32, cs[1]), mach.idleHold(48_000, 100));
    }
}

test "a reset keeps the latency a machine reports" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/limiter2/limiter2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    mach.reset(mach.state);
    try testing.expectEqual(@as(u32, 97), mach.latencySamples());
}

test "NEON lanes: every dual-mono effect renders the same samples as its two scalar passes" {
    const effects = [_][]const u8{
        "machines/eq2/eq2.fy",           "machines/sat2/sat2.fy",   "machines/chorus2/chorus2.fy",
        "machines/limiter2/limiter2.fy", "machines/gate2/gate2.fy", "machines/era/era.fy",
    };
    const block = 256;
    const blocks = 24;
    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    const ports = [_][*]const f32{ &in_l, &in_r };
    defer neon_lanes = true;
    for (effects) |path| {
        var outs: [2][2][block * blocks]f32 = undefined;
        var laned = false;
        for ([_]bool{ false, true }, 0..) |lanes, v| {
            neon_lanes = lanes;
            const inst = try FyRawMachine.create(testing.allocator, path);
            const mach = inst.machineInterface();
            defer mach.deinit.?(mach.state, testing.allocator);
            if (lanes) laned = inst.render_lanes_caller != null;
            var ctx = std.mem.zeroes(machine.MachineCtx);
            ctx.sample_rate = 48_000;
            ctx.block_size = block;
            ctx.tempo_bpm = 120;
            ctx.audio_in = @ptrCast(&ports[0]);
            ctx.audio_in_count = 2;
            var seed: u32 = 7;
            for (0..blocks) |b| {
                for (&in_l, &in_r, 0..) |*a, *b2, i| {
                    const t: f32 = @floatFromInt(b * block + i);
                    seed = seed *% 1664525 +% 1013904223;
                    const noise = @as(f32, @floatFromInt(seed >> 9)) / 8388608.0 - 1.0;
                    // Different on each side, loud in bursts, then silent.
                    const on: f32 = if (b < blocks - 6) 1 else 0;
                    a.* = on * (0.7 * @sin(t * 0.0144) + 0.1 * noise);
                    b2.* = on * (0.9 * @sin(t * 0.0437) * @cos(t * 0.0021));
                }
                testRender(mach, &ctx, outs[v][0][b * block ..][0..block], outs[v][1][b * block ..][0..block]);
            }
        }
        testing.expect(laned) catch |e| {
            std.debug.print("{s}: no lane caller\n", .{path});
            return e;
        };
        for (0..2) |ch| {
            for (outs[0][ch], outs[1][ch], 0..) |a, b, i| if (@as(u32, @bitCast(a)) != @as(u32, @bitCast(b))) {
                std.debug.print("{s}: channel {} differs at {}: {d} vs {d}\n", .{ path, ch, i, a, b });
                return error.TestExpectedEqual;
            };
        }
        // And the channels really are different signals.
        try testing.expect(!std.mem.eql(f32, &outs[1][0], &outs[1][1]));
    }
}

test "NEON lanes: voices rendered in pairs sum to the same samples as one at a time" {
    const synths = [_][]const u8{
        "machines/profit5/profit5.fy", "machines/juno2/juno2.fy", "machines/fm86/fm86.fy",
        "machines/rhodes/rhodes.fy",
    };
    const block = 256;
    const blocks = 40;
    defer neon_lanes = true;
    for (synths) |path| {
        var outs: [2][2][block * blocks]f32 = undefined;
        var laned = false;
        for ([_]bool{ false, true }, 0..) |lanes, v| {
            neon_lanes = lanes;
            const inst = try FyRawMachine.create(testing.allocator, path);
            const mach = inst.machineInterface();
            defer mach.deinit.?(mach.state, testing.allocator);
            if (lanes) laned = inst.render_lanes_caller != null;
            var ctx = std.mem.zeroes(machine.MachineCtx);
            ctx.sample_rate = 48_000;
            ctx.block_size = block;
            ctx.tempo_bpm = 120;
            for (0..blocks) |b| {
                // Five notes (one voice renders alone) starting mid-block at
                // different offsets, then released one by one.
                var evs: [8]machine.NoteEvent = undefined;
                var n: usize = 0;
                const pitches = [_]f32{ 48, 55, 60, 64, 71 };
                for (pitches, 0..) |p, k| {
                    if (b == k * 2) {
                        evs[n] = .{ .sample_offset = @intCast(17 + 41 * k), .kind = .note_on, .channel = 0, .note_id = @intCast(k), .pitch = p, .velocity = 0.5 + 0.1 * @as(f32, @floatFromInt(k)) };
                        n += 1;
                    }
                    if (b == 22 + k * 3) {
                        evs[n] = .{ .sample_offset = @intCast(5 + 30 * k), .kind = .note_off, .channel = 0, .note_id = @intCast(k), .pitch = p, .velocity = 0 };
                        n += 1;
                    }
                }
                ctx.note_in = if (n > 0) @ptrCast(&evs[0]) else null;
                ctx.note_in_count = @intCast(n);
                testRender(mach, &ctx, outs[v][0][b * block ..][0..block], outs[v][1][b * block ..][0..block]);
            }
        }
        testing.expect(laned) catch |e| {
            std.debug.print("{s}: no lane caller\n", .{path});
            return e;
        };
        for (0..2) |ch| {
            for (outs[0][ch], outs[1][ch], 0..) |x, y, i| if (@as(u32, @bitCast(x)) != @as(u32, @bitCast(y))) {
                std.debug.print("{s}: channel {} differs at {}: {d} vs {d}\n", .{ path, ch, i, x, y });
                return error.TestExpectedEqual;
            };
        }
        var peak: f32 = 0;
        for (outs[1][0]) |x| peak = @max(peak, @abs(x));
        try testing.expect(peak > 0.01);
    }
}

// ── Unison (docs/08 §Unison) ─────────────────────────────────────────

fn uniNote(kind: machine.NoteKind, pitch: f32) machine.NoteEvent {
    return .{ .sample_offset = 0, .kind = kind, .channel = 0, .note_id = -1, .pitch = pitch, .velocity = if (kind == .note_on) 0.8 else 0 };
}

fn uniBlock(mach: machine.Machine, evs: []const machine.NoteEvent, l: []f32, r: []f32) void {
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.tempo_bpm = 120;
    ctx.block_size = @intCast(l.len);
    ctx.note_in = if (evs.len > 0) evs.ptr else null;
    ctx.note_in_count = @intCast(evs.len);
    testRender(mach, &ctx, l, r);
}

fn uniGroup(inst: *const FyRawMachine, pitch: f32) usize {
    var n: usize = 0;
    for (0..inst.pool) |v| {
        if (inst.voice_gate[v] and inst.voice_pitch[v] == pitch) n += 1;
    }
    return n;
}

test "unison: a poly note takes a group from the pool, steals and releases whole groups" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const u = mach.unison.?;
    try testing.expect(u.isDefault());
    u.setCount(4);
    try testing.expectEqual(@as(u8, 2), u.notes());

    var l: [128]f32 = @splat(0);
    var r: [128]f32 = @splat(0);
    uniBlock(mach, &.{uniNote(.note_on, 60)}, &l, &r);
    try testing.expectEqual(@as(usize, 4), uniGroup(inst, 60));
    uniBlock(mach, &.{uniNote(.note_on, 64)}, &l, &r);
    try testing.expectEqual(@as(usize, 4), uniGroup(inst, 64));
    // A third note steals the oldest group whole.
    uniBlock(mach, &.{uniNote(.note_on, 67)}, &l, &r);
    try testing.expectEqual(@as(usize, 4), uniGroup(inst, 67));
    try testing.expectEqual(@as(usize, 0), uniGroup(inst, 60));
    try testing.expectEqual(@as(usize, 4), uniGroup(inst, 64));
    // Each group holds places 0..3 of four.
    var places: [4]bool = @splat(false);
    for (0..inst.pool) |v| if (inst.voice_gate[v] and inst.voice_pitch[v] == 67) {
        try testing.expectEqual(@as(u8, 4), inst.voice_uni_n[v]);
        places[inst.voice_uni_k[v]] = true;
    };
    for (places) |p| try testing.expect(p);
    uniBlock(mach, &.{uniNote(.note_off, 64)}, &l, &r);
    try testing.expectEqual(@as(usize, 0), uniGroup(inst, 64));
    try testing.expectEqual(@as(usize, 4), uniGroup(inst, 67));

    // VOICES grows the pool: 16 voices at 4 a note play 4 notes.
    u.setPool(16);
    uniBlock(mach, &.{}, &l, &r);
    try testing.expectEqual(@as(usize, 16), inst.pool);
    for ([_]f32{ 48, 52, 55 }) |p| uniBlock(mach, &.{uniNote(.note_on, p)}, &l, &r);
    for ([_]f32{ 67, 48, 52, 55 }) |p| try testing.expectEqual(@as(usize, 4), uniGroup(inst, p));
    // Shrinking it stops the voices it drops.
    u.setPool(8);
    uniBlock(mach, &.{}, &l, &r);
    try testing.expectEqual(@as(usize, 8), inst.pool);
    for (8..16) |v| try testing.expect(inst.voice_idle[v] and !inst.voice_gate[v]);
}

test "unison: DETUNE spreads a group's pitch and retunes it while held" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const u = mach.unison.?;
    u.setCount(3);
    u.setDetune(0);
    const hz_off = try fyFieldOffset(inst, "JunoState.note-hz");
    var l: [128]f32 = @splat(0);
    var r: [128]f32 = @splat(0);
    uniBlock(mach, &.{uniNote(.note_on, 69)}, &l, &r);
    var hz: [3]f64 = undefined;
    for (0..inst.pool) |v| if (inst.voice_gate[v]) {
        hz[inst.voice_uni_k[v]] = inst.readStateF64(v, hz_off);
    };
    for (hz) |h| try testing.expectApproxEqAbs(@as(f64, 440), h, 1e-9);

    u.setDetune(100);
    uniBlock(mach, &.{}, &l, &r);
    for (0..inst.pool) |v| if (inst.voice_gate[v]) {
        hz[inst.voice_uni_k[v]] = inst.readStateF64(v, hz_off);
    };
    // Lowest to highest spans the 100 cents, each nudged by under a fifth
    // of the 50-cent step.
    const cents = struct {
        fn of(h: f64) f64 {
            return 1200 * @log2(h / 440);
        }
    }.of;
    try testing.expectApproxEqAbs(@as(f64, -50), cents(hz[0]), 10.01);
    try testing.expectApproxEqAbs(@as(f64, 0), cents(hz[1]), 10.01);
    try testing.expectApproxEqAbs(@as(f64, 50), cents(hz[2]), 10.01);
}

fn uniRms(x: []const f32) f64 {
    var acc: f64 = 0;
    for (x) |v| acc += @as(f64, v) * v;
    return @sqrt(acc / @as(f64, @floatFromInt(x.len)));
}

test "unison: SPREAD widens the stack, at 0 it stays centred, the level holds" {
    const n = 48_128;
    const block = 256;
    var out: [3][2][]f32 = undefined;
    for (0..3) |case| {
        const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        const u = mach.unison.?;
        if (case > 0) {
            u.setCount(4); // two notes of four
            u.setSpread(if (case == 1) 0 else 1);
        }
        out[case] = .{ try testing.allocator.alloc(f32, n), try testing.allocator.alloc(f32, n) };
        var at: usize = 0;
        while (at < n) : (at += block) {
            const on = [_]machine.NoteEvent{ uniNote(.note_on, 48), uniNote(.note_on, 55) };
            uniBlock(mach, if (at == 0) &on else &.{}, out[case][0][at .. at + block], out[case][1][at .. at + block]);
        }
    }
    defer for (out) |o| {
        testing.allocator.free(o[0]);
        testing.allocator.free(o[1]);
    };
    const tail = n / 4; // past the attack
    const ref = uniRms(out[0][0][tail..]);
    try testing.expect(ref > 1e-3);
    // SPREAD 0: one channel twice, at about one voice's level.
    try testing.expectEqualSlices(f32, out[1][0], out[1][1]);
    const db_c = 20 * @log10(uniRms(out[1][0][tail..]) / ref);
    try testing.expect(@abs(db_c) < 3);
    // SPREAD 1: the sides differ, each still near the level.
    var diff: f64 = 0;
    for (out[2][0][tail..], out[2][1][tail..]) |a, b| diff = @max(diff, @abs(a - b));
    try testing.expect(diff > 0.01);
    for (0..2) |ch| {
        const db = 20 * @log10(uniRms(out[2][ch][tail..]) / ref);
        try testing.expect(@abs(db) < 3);
    }
}

fn passengerAttack(body: f64, depth: f64, velocity: f32, analog: bool) ![512]f32 {
    return passengerAttackAt(body, depth, velocity, analog, false, 0.45, 0.35);
}

test "Passenger oscillator spread preserves the center including stacked voices" {
    for ([_]u8{ 1, 3 }) |count| {
        var dry: [512]f32 = undefined;
        for ([_]f64{ 0, 1 }) |spread| {
            const inst = try FyRawMachine.create(testing.allocator, "machines/cream/cream.fy");
            const mach = inst.machineInterface();
            defer mach.deinit.?(mach.state, testing.allocator);
            const u = mach.unison.?;
            u.setCount(count);
            u.setSpread(0);
            applyControlValue(inst, "cr-spread", spread);
            applyControlValue(inst, "cr-osc3-mode", 1);
            applyControlValue(inst, "cr-lvl3", 0.3);
            var l: [512]f32 = @splat(0);
            var r: [512]f32 = @splat(0);
            uniBlock(mach, &.{uniNote(.note_on, 48)}, &l, &r);
            if (spread == 0) dry = l;
            var width: f32 = 0;
            for (l, r, dry) |a, b, mid| {
                try testing.expectApproxEqAbs(mid, (a + b) * 0.5, 0.000001);
                width = @max(width, @abs(a - b));
            }
            try testing.expect(if (spread == 0) width == 0 else width > 0.001);
        }
    }
}

fn passengerAttackAt(body: f64, depth: f64, velocity: f32, analog: bool, sweet: bool, drive: f64, emphasis: f64) ![512]f32 {
    const inst = try FyRawMachine.create(testing.allocator, "machines/cream/cream.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "cr-body", body);
    applyControlValue(inst, "cr-vel", depth);
    applyControlValue(inst, "cr-vco", if (analog) 1 else 0);
    applyControlValue(inst, "cr-ladder", if (sweet) 1 else 0);
    applyControlValue(inst, "cr-drive", drive);
    applyControlValue(inst, "cr-emphasis", emphasis);
    var note = uniNote(.note_on, 48);
    note.velocity = velocity;
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    uniBlock(mach, &.{note}, &l, &r);
    return l;
}

test "Passenger sweet ladder changes quiet drive but preserves hot drive and oscillation" {
    for ([_][2]f64{ .{ 0.15, 0.6 }, .{ 0.8, 0.6 }, .{ 0.15, 1.05 } }, 0..) |setting, i| {
        const standard = try passengerAttackAt(0, 0, 1, true, false, setting[0], setting[1]);
        const sweet = try passengerAttackAt(0, 0, 1, true, true, setting[0], setting[1]);
        var delta: f32 = 0;
        for (standard, sweet) |x, y| {
            try testing.expect(std.math.isFinite(y));
            delta += @abs(x - y);
        }
        if (i == 0) {
            try testing.expect(delta > 0.1);
        } else {
            try testing.expectEqualSlices(f32, &standard, &sweet);
        }
    }
}

test "Passenger velocity scales the contour only below full velocity and BODY colors the mix" {
    const plain = try passengerAttack(0, 0, 1, false);
    const hard = try passengerAttack(0, 1, 1, false);
    try testing.expectEqualSlices(f32, &plain, &hard);
    const soft = try passengerAttack(0, 0, 0.4, false);
    const sensitive = try passengerAttack(0, 1, 0.4, false);
    const hot = try passengerAttack(1, 0, 1, false);
    var contour_diff: f32 = 0;
    var body_diff: f32 = 0;
    for (plain, soft, sensitive, hot) |a, b, sens, d| {
        contour_diff += @abs(b - sens);
        body_diff += @abs(a - d);
        try testing.expect(std.math.isFinite(d));
    }
    try testing.expect(contour_diff > 0.1);
    try testing.expect(body_diff > 0.1);
}

test "Passenger analog oscillators change the dry attack without BODY or velocity modulation" {
    const classic = try passengerAttack(0, 0, 1, false);
    const analog = try passengerAttack(0, 0, 1, true);
    var difference: f32 = 0;
    for (classic, analog) |x, y| {
        try testing.expect(std.math.isFinite(y));
        difference += @abs(x - y);
    }
    try testing.expect(difference > 0.1);
}

test "unison: a mono machine plays its clones as one voice, legato and all" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/cream/cream.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const u = mach.unison.?;
    try testing.expect(u.mono());
    u.setCount(3);
    var l: [128]f32 = @splat(0);
    var r: [128]f32 = @splat(0);
    uniBlock(mach, &.{uniNote(.note_on, 48)}, &l, &r);
    try testing.expectEqual(@as(usize, 3), inst.pool);
    try testing.expectEqual(@as(usize, 3), uniGroup(inst, 48));
    // A second held note slides the whole stack; releasing it falls back.
    uniBlock(mach, &.{uniNote(.note_on, 50)}, &l, &r);
    try testing.expectEqual(@as(usize, 3), uniGroup(inst, 50));
    uniBlock(mach, &.{uniNote(.note_off, 50)}, &l, &r);
    try testing.expectEqual(@as(usize, 3), uniGroup(inst, 48));
    uniBlock(mach, &.{uniNote(.note_off, 48)}, &l, &r);
    for (0..3) |v| try testing.expect(!inst.voice_gate[v]);
    // The clones drift apart: their drift generators were seeded apart.
    const rng = try fyFieldOffset(inst, "CreamState.dr1");
    try testing.expect(inst.readStateF64(0, rng) != inst.readStateF64(1, rng));
}

test "unison: presets and projects carry the stack; a preset without one plays single" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const u = mach.unison.?;
    var content: [presets_mod.MAX_FILE]u8 = undefined;
    const plain = buildPresetContent(inst, &content, .user).?;
    try testing.expect(std.mem.indexOf(u8, content[0..plain], "unison") == null);

    u.setCount(6);
    u.setDetune(33);
    u.setPool(12);
    const len = buildPresetContent(inst, &content, .user).?;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, content[0..len], .{});
    defer parsed.deinit();
    const uv = parsed.value.object.get("unison").?;
    var copy = machine.Unison.init(8);
    copy.applyJson(uv);
    try testing.expectEqual(@as(u8, 6), copy.voices());
    try testing.expectEqual(@as(u8, 12), copy.pool.load(.monotonic));
    try testing.expectApproxEqAbs(@as(f32, 33), copy.detune(), 1e-4);

    // A preset that has no stack (lush-pad) plays single.
    const plain_i = for (inst.presets.names[0..inst.presets.count], 0..) |*pn, i| {
        if (std.mem.endsWith(u8, pn.slice(), "lush-pad")) break i;
    } else return error.TestUnexpectedResult;
    mach.apply_preset.?(mach.state, @intCast(plain_i));
    try testing.expect(u.isDefault());
    // Drums can't stack.
    const drums = try FyRawMachine.create(testing.allocator, "machines/drum2/drum2.fy");
    const dm = drums.machineInterface();
    defer dm.deinit.?(dm.state, testing.allocator);
    try testing.expect(dm.unison == null);
}

test "wavetable editor: LIBRARY copies the table into the home folder, the project keeps its own" {
    const alloc = testing.allocator;
    var home = try TestHome.init();
    defer home.deinit();
    const inst = try FyRawMachine.create(alloc, "machines/concoction/concoction.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, alloc);
    const ai = inst.assetIndexByName("wt-a").?;
    const bank = inst.assetIndexByName("bank").?;
    openTableEditor(inst, ai, "OSC A", .{ .data = inst.asset_wt[bank].data, .first = 32, .count = 16 }, "SYNC");
    syncTableDoc(inst, ai);

    saveTableToLibrary(inst, ai);
    saveTableToLibrary(inst, ai); // a second copy doesn't overwrite the first
    var pb: [storage.MAX_PATH]u8 = undefined;
    const first = try std.mem.printSentinel(&pb, "{s}/Wavetables/sync.wav", .{home.path()}, 0);
    try testing.expect(std.c.access(first.ptr, 0) == 0);
    var qb: [storage.MAX_PATH]u8 = undefined;
    const second = try std.mem.printSentinel(&qb, "{s}/Wavetables/sync-2.wav", .{home.path()}, 0);
    try testing.expect(std.c.access(second.ptr, 0) == 0);
    try testing.expectEqualStrings("sync-2", inst.wt_lib[0..inst.wt_lib_len]);
    // Still the project's table, still to be written with the project.
    try testing.expect(inst.wt_unsaved[ai]);
    try testing.expect(inst.loadAssetRuntime(bank, first));
    try testing.expectEqual(@as(usize, 16), inst.asset_wt[bank].frames);
}

test "wavetable editor: an edited table plays at once, saves beside the project and loads back" {
    const alloc = testing.allocator;
    const inst = try FyRawMachine.create(alloc, "machines/concoction/concoction.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, alloc);
    const ai = inst.assetIndexByName("wt-a").?;
    const bank = inst.assetIndexByName("bank").?;
    const S = wavetable.STRIDE;

    // EDIT on a bank table: its 16 frames become the USER table.
    openTableEditor(inst, ai, "OSC A", .{ .data = inst.asset_wt[bank].data, .first = 32, .count = 16 }, "SYNC");
    try testing.expectEqual(@as(usize, 16), inst.asset_wt[ai].frames);
    try testing.expect(inst.wt_unsaved[ai]);
    try testing.expectApproxEqAbs(inst.asset_wt[bank].data[37 * S + 100], inst.asset_wt[ai].data[5 * S + 100], 1e-5);

    // An edit reaches the played table: frame 5's top level is now a
    // square's fundamental, 4/π.
    const doc = inst.wt_docs[ai].?;
    doc.setShape(5, .square);
    syncTableDoc(inst, ai);
    const top = wavetable.mipOffset(10);
    try testing.expectApproxEqAbs(4.0 / std.math.pi, inst.asset_wt[ai].data[5 * S + top + 4], 1e-3);
    // The host hears of it once: the project is unsaved.
    try testing.expect(mach.takeEdited());
    try testing.expect(!mach.takeEdited());
    syncTableDoc(inst, ai);
    try testing.expect(!mach.takeEdited());

    // Project save writes it to the package's tables/ and points the asset there.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [256]u8 = undefined;
    const project = try std.fmt.bufPrint(&pb, ".zig-cache/tmp/{s}/song.slab", .{tmp.sub_path});
    saveFilesImpl(inst, project, "Acid Bass");
    var eb: [256]u8 = undefined;
    const rel = try std.fmt.bufPrint(&eb, ".zig-cache/tmp/{s}/song.slab/tables/acid-bass-wt-a.wav", .{tmp.sub_path});
    var wb: [storage.MAX_PATH]u8 = undefined;
    const want = storage.absolute(&wb, rel);
    try testing.expectEqualStrings(want, inst.assetPath(ai));
    try testing.expect(!inst.wt_unsaved[ai]);

    // A second edit overwrites the same file.
    doc.setShape(6, .saw);
    syncTableDoc(inst, ai);
    saveFilesImpl(inst, project, "Acid Bass");
    try testing.expectEqualStrings(want, inst.assetPath(ai));

    // Another instance loads it at the drawn levels.
    const other = try FyRawMachine.create(alloc, "machines/concoction/concoction.fy");
    const om = other.machineInterface();
    defer om.deinit.?(om.state, alloc);
    try testing.expect(other.loadAssetRuntime(ai, want));
    try testing.expectEqual(@as(usize, 16), other.asset_wt[ai].frames);
    for ([_]usize{ 5, 6, 9 }) |f| {
        try testing.expectApproxEqAbs(inst.asset_wt[ai].data[f * S + top + 4], other.asset_wt[ai].data[f * S + top + 4], 1e-5);
        try testing.expectApproxEqAbs(inst.asset_wt[ai].data[f * S + 300], other.asset_wt[ai].data[f * S + 300], 1e-5);
    }
}

test "poly legato: an overlapping single note takes over the ringing voice" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(inst.desc.legato_span > 0);

    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48_000;
    ctx.block_size = 4096;
    var l: [4096]f32 = @splat(0);
    var r: [4096]f32 = @splat(0);
    const gated = struct {
        fn count(m: *FyRawMachine) usize {
            var n: usize = 0;
            for (0..m.regionCount()) |v| n += @intFromBool(m.voice_gate[v]);
            return n;
        }
    }.count;

    // G3, then A3 50 ms later while G3 is still held: a hammer-on on the
    // same voice; G3's note-off afterwards leaves it sounding A3.
    var hammer = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 55, .velocity = 0.8 },
        .{ .sample_offset = 2400, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 57, .velocity = 0.8 },
        .{ .sample_offset = 3000, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 55, .velocity = 0 },
    };
    ctx.note_in = @ptrCast(hammer[0..].ptr);
    ctx.note_in_count = hammer.len;
    testRender(mach, &ctx, &l, &r);
    try testing.expectEqual(@as(usize, 1), gated(inst));
    var playing: ?usize = null;
    for (0..inst.regionCount()) |v| if (inst.voice_gate[v]) {
        playing = v;
    };
    try testing.expectEqual(@as(f32, 57), inst.voice_pitch[playing.?]);
    for (0..inst.regionCount()) |v| if (v != playing.?) try testing.expect(inst.voice_idle[v]);

    // A chord, and a note 10 ms after another: each note its own voice.
    resetImpl(inst);
    var chord = [_]machine.NoteEvent{
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 52, .velocity = 0.8 },
        .{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 56, .velocity = 0.8 },
        .{ .sample_offset = 2000, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 52, .velocity = 0 },
        .{ .sample_offset = 2000, .kind = .note_off, .channel = 0, .note_id = -1, .pitch = 56, .velocity = 0 },
        .{ .sample_offset = 2400, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 60, .velocity = 0.8 },
        .{ .sample_offset = 2880, .kind = .note_on, .channel = 0, .note_id = -1, .pitch = 62, .velocity = 0.8 },
    };
    ctx.note_in = @ptrCast(chord[0..].ptr);
    ctx.note_in_count = chord.len;
    testRender(mach, &ctx, &l, &r);
    try testing.expectEqual(@as(usize, 2), gated(inst));
}

// Industrial audio effects: exercise the same adapter, rings, reset and
// parameter mapping as project playback, with spectral/behavioral checks.
fn industrialStream(mach: machine.Machine, sr: f64, block: usize, il: []const f32, ir: []const f32, ol: []f32, or_: []f32) void {
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = sr;
    ctx.tempo_bpm = 120;
    ctx.audio_in_count = 2;
    var pos: usize = 0;
    while (pos < il.len) {
        const n = @min(block, il.len - pos);
        const ports = [_][*]const f32{ il[pos..].ptr, ir[pos..].ptr };
        ctx.audio_in = @ptrCast(&ports[0]);
        ctx.block_size = @intCast(n);
        ctx.ppq_position = @as(f64, @floatFromInt(pos)) / sr * 2;
        testRender(mach, &ctx, ol[pos..][0..n], or_[pos..][0..n]);
        pos += n;
    }
}

fn industrialPower(xs: []const f32, hz: f64, sr: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    for (xs, 0..) |x, i| {
        const phase = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        re += x * @cos(phase);
        im += x * @sin(phase);
    }
    const n: f64 = @floatFromInt(xs.len);
    return (re * re + im * im) / (n * n);
}

fn industrialEnergy(xs: []const f32) f64 {
    var e: f64 = 0;
    for (xs) |x| e += @as(f64, x) * x;
    return e / @as(f64, @floatFromInt(xs.len));
}

test "industrial shift2: signed shift rejects the opposite sideband at three sample rates" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/shift2/shift2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    mach.set_param.?(mach.state, "shift-mix", 1);
    mach.set_param.?(mach.state, "shift-tone", 20000);
    const n = 48000;
    const il = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(il);
    const zero = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(zero);
    @memset(zero, 0);
    const ol = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(ol);
    const or_ = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(or_);
    for ([_]f64{ 44100, 48000, 96000 }) |sr| {
        for (il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(i)) / sr));
        for ([_]f64{ -250, 250 }) |shift| {
            mach.set_param.?(mach.state, "shift-hz", shift);
            mach.reset(mach.state);
            industrialStream(mach, sr, 257, il, zero, ol, or_);
            const wanted = industrialPower(ol[12000..], 1000 + shift, sr);
            const image = industrialPower(ol[12000..], 1000 - shift, sr);
            try testing.expect(wanted > 0.007);
            try testing.expect(image / wanted < 0.0001); // >40 dB rejection
            for (or_) |x| try testing.expectEqual(@as(f32, 0), x);
        }
    }
}

test "industrial shift2: ring modulation keeps both sidebands and dry bypass is exact" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/shift2/shift2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    mach.set_param.?(mach.state, "shift-mode", 1);
    mach.set_param.?(mach.state, "shift-hz", 250);
    mach.set_param.?(mach.state, "shift-mix", 1);
    const n = 24000;
    var il: [n]f32 = undefined;
    for (&il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(i)) / 48000));
    var ol: [n]f32 = undefined;
    var or_: [n]f32 = undefined;
    industrialStream(mach, 48000, 256, &il, &il, &ol, &or_);
    const upper = industrialPower(ol[6000..], 1250, 48000);
    const lower = industrialPower(ol[6000..], 750, 48000);
    try testing.expect(upper > 0.002);
    try testing.expectApproxEqRel(upper, lower, 0.02);
    mach.set_param.?(mach.state, "shift-mix", 0);
    industrialStream(mach, 48000, 256, &il, &il, &ol, &or_);
    try testing.expectEqualSlices(f32, &il, &ol);
    try testing.expectEqualSlices(f32, &il, &or_);
}

test "industrial resonator2: tuned harmonic modes and T60 decay with isolated stereo" {
    const sets = [_]ParamSet{ .{ "rs-hz", 440 }, .{ "rs-material", 0 }, .{ "rs-inharm", 0 }, .{ "rs-damp", 0 }, .{ "rs-decay", 1 }, .{ "rs-mix", 1 }, .{ "rs-drive", 0 }, .{ "rs-out", 0 } };
    const out = try renderEffectImpulse("machines/resonator2/resonator2.fy", &sets, 1, 0, 96000);
    defer for (out) |o| testing.allocator.free(o);
    const fundamental = industrialPower(out[0][4800..9600], 440, 48000);
    const second = industrialPower(out[0][4800..9600], 880, 48000);
    const off = industrialPower(out[0][4800..9600], 477, 48000);
    // Peak-normalized modes intentionally have a small impulse response.
    // Compare its demodulated amplitude with the normalized pole decay.
    const pole = @exp(-@log(@as(f64, 1000)) / 48000);
    var weight_sum: f64 = 0;
    for (1..9) |i| weight_sum += 0.25 / @sqrt(@as(f64, @floatFromInt(i)));
    const amplitude = std.math.tanh(@as(f64, 1)) * 0.5 / 4800 / weight_sum *
        std.math.pow(f64, pole, 4800) * (1 - std.math.pow(f64, pole, 4800));
    try testing.expectApproxEqRel(amplitude * amplitude / 4, fundamental, 0.1);
    try testing.expect(second > 1e-11);
    try testing.expect(off < fundamental * 0.01);
    const early = industrialEnergy(out[0][4800..9600]);
    const late = industrialEnergy(out[0][52800..57600]);
    try testing.expectApproxEqAbs(@as(f64, -60), 10 * @log10(late / early), 0.5);
    for (out[0], out[1]) |l, r| {
        try testing.expect(std.math.isFinite(l));
        try testing.expectEqual(@as(f32, 0), r);
    }
}

test "industrial buffer2: frozen repeat survives new input, reverses, and reset clears capture" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/buffer2/buffer2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expectEqual(@as(usize, 2), inst.desc.buffer_count);
    mach.set_param.?(mach.state, "buf-mode", 1);
    mach.set_param.?(mach.state, "buf-span", 0.05);
    mach.set_param.?(mach.state, "buf-mix", 1);
    const n = 24000;
    var il: [n]f32 = undefined;
    for (&il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 400 * @as(f64, @floatFromInt(i)) / 48000));
    const zero: [n]f32 = @splat(0);
    var ol: [n]f32 = undefined;
    var or_: [n]f32 = undefined;
    industrialStream(mach, 48000, 128, &il, &zero, &ol, &or_);
    const req = inst.desc.buffers[0];
    const head = try fyFieldOffset(inst, "BufferState.write");
    const frozen_head = inst.readStateF64(0, head);
    try testing.expectEqual(@as(f64, n), frozen_head);
    const captured = try testing.allocator.dupe(f64, inst.buffer_mem[0][0]);
    defer testing.allocator.free(captured);
    mach.set_param.?(mach.state, "buf-freeze", 1);
    industrialStream(mach, 48000, 257, &zero, &zero, &ol, &or_);
    try testing.expect(industrialEnergy(ol[12000..]) > 0.01);
    try testing.expectEqual(frozen_head, inst.readStateF64(0, head));
    try testing.expectEqualSlices(f64, captured, inst.buffer_mem[0][0]);
    for (or_) |x| try testing.expectEqual(@as(f32, 0), x);
    mach.set_param.?(mach.state, "buf-reverse", 1);
    industrialStream(mach, 48000, 128, &zero, &zero, &ol, &or_);
    try testing.expect(industrialPower(ol[12000..], 400, 48000) > 0.005);
    mach.reset(mach.state);
    const ptr_bits: *align(8) const usize = @ptrCast(@alignCast(&inst.state_buf[req.ptr_offset]));
    try testing.expectEqual(@intFromPtr(inst.buffer_mem[0][0].ptr), ptr_bits.*);
    industrialStream(mach, 48000, 256, &zero, &zero, &ol, &or_);
    for (ol, or_) |l, r| {
        try testing.expectEqual(@as(f32, 0), l);
        try testing.expectEqual(@as(f32, 0), r);
    }
}

test "industrial buffer2: grains preserve pitch, stereo isolation, and block partitioning" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/buffer2/buffer2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    mach.set_param.?(mach.state, "buf-mix", 1);
    mach.set_param.?(mach.state, "buf-width", 0);
    mach.set_param.?(mach.state, "buf-spray", 0);
    mach.set_param.?(mach.state, "buf-pitch", 12);
    // Phase-aligned launches isolate pitch from the intentional interference
    // of overlapping grains: 400 Hz has exactly 50 cycles per 8 Hz launch.
    mach.set_param.?(mach.state, "buf-density", 8);
    mach.set_param.?(mach.state, "buf-grain", 80);
    const n = 48000;
    const il = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(il);
    const zero = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(zero);
    @memset(zero, 0);
    for (il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 400 * @as(f64, @floatFromInt(i)) / 48000));
    const a = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(b);
    const r = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(r);
    industrialStream(mach, 48000, 128, il, zero, a, r);
    try testing.expect(industrialPower(a[24000..], 800, 48000) > 0.0008);
    for (r) |x| try testing.expectEqual(@as(f32, 0), x);
    mach.reset(mach.state);
    industrialStream(mach, 48000, 257, il, zero, b, r);
    for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 1e-6);
    mach.set_param.?(mach.state, "buf-mix", 0);
    industrialStream(mach, 48000, 512, il, zero, a, r);
    try testing.expectEqualSlices(f32, il, a);
}

test "industrial effects: factory presets render finite audio and declare stored tails" {
    const n = 8192;
    var il: [n]f32 = undefined;
    var ir: [n]f32 = undefined;
    var ol: [n]f32 = undefined;
    var or_: [n]f32 = undefined;
    for (&il, &ir, 0..) |*l, *r, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000;
        l.* = @floatCast(0.15 * @sin(2 * std.math.pi * 110 * t) + 0.12 * @sin(2 * std.math.pi * 1800 * t));
        r.* = @floatCast(0.1 * @sin(2 * std.math.pi * 750 * t));
    }
    inline for (.{ "shift2", "resonator2", "buffer2" }) |id| {
        const inst = try FyRawMachine.create(testing.allocator, "machines/" ++ id ++ "/" ++ id ++ ".fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        try testing.expect(inst.presets.count > 0);
        if (comptime std.mem.eql(u8, id, "buffer2")) {
            try testing.expectEqual(machine.TAIL_FOREVER, mach.idleHold(48000, 0));
        } else if (comptime std.mem.eql(u8, id, "resonator2")) {
            try testing.expectEqual(@as(u32, 18 * 48000), mach.idleHold(48000, 0));
        }
        for (0..inst.presets.count) |p| {
            const name = inst.presets.names[p].slice();
            if (std.mem.startsWith(u8, name, "User/") or std.mem.startsWith(u8, name, "Project/")) continue;
            mach.apply_preset.?(mach.state, @intCast(p));
            mach.reset(mach.state);
            industrialStream(mach, 48000, 256, &il, &ir, &ol, &or_);
            try testing.expect(!inst.failed);
            for (ol, or_) |l, r| {
                try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
                try testing.expect(@abs(l) < 32 and @abs(r) < 32);
            }
        }
    }
}

test "industrial buffer2: dense pitch-jitter feedback stays bounded and frozen-empty stays silent" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/buffer2/buffer2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    for ([_]ParamSet{ .{ "buf-density", 32 }, .{ "buf-grain", 250 }, .{ "buf-pitch", 24 }, .{ "buf-jitter", 12 }, .{ "buf-spray", 1 }, .{ "buf-width", 1 }, .{ "buf-fb", 0.85 }, .{ "buf-mix", 1 } }) |p|
        mach.set_param.?(mach.state, p[0], p[1]);
    var il: [256]f32 = undefined;
    for (&il, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i % 31)) / 31 - 0.5;
    const zero: [256]f32 = @splat(0);
    var ol: [256]f32 = undefined;
    var or_: [256]f32 = undefined;
    for ([_]f64{ 44100, 48000, 96000 }) |sr| {
        mach.reset(mach.state);
        for (0..180) |k| {
            if (k == 100) mach.set_param.?(mach.state, "buf-freeze", 1);
            if (k == 130) mach.set_param.?(mach.state, "buf-reverse", 1);
            industrialStream(mach, sr, 256, &il, &zero, &ol, &or_);
            for (ol, or_) |l, r| {
                try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
                try testing.expect(@abs(l) < 4 and @abs(r) < 4);
            }
        }
        mach.set_param.?(mach.state, "buf-freeze", 1);
        mach.reset(mach.state);
        industrialStream(mach, sr, 256, &zero, &zero, &ol, &or_);
        for (ol, or_) |l, r| {
            try testing.expectEqual(@as(f32, 0), l);
            try testing.expectEqual(@as(f32, 0), r);
        }
        mach.set_param.?(mach.state, "buf-freeze", 0);
    }
}

// Fit both sine quadratures rather than taking a finite-window DFT bin.
// The gram matrix removes leakage bias when the window isn't whole cycles.
fn phaserSineAmplitudeSquared(xs: []const f32, hz: f64, sr: f64) f64 {
    var cc: f64 = 0;
    var ss: f64 = 0;
    var cs: f64 = 0;
    var xc: f64 = 0;
    var xs_: f64 = 0;
    for (xs, 0..) |x, i| {
        const phase = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr;
        const c_ = @cos(phase);
        const s_ = @sin(phase);
        cc += c_ * c_;
        ss += s_ * s_;
        cs += c_ * s_;
        xc += x * c_;
        xs_ += x * s_;
    }
    const det = cc * ss - cs * cs;
    const re = (xc * ss - xs_ * cs) / det;
    const im = (xs_ * cc - xc * cs) / det;
    return re * re + im * im;
}

test "phaser2: static 4/6/12-stage notch positions and feedback response at three sample rates" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    mach.set_param.?(mach.state, "ph-hz", 800);
    mach.set_param.?(mach.state, "ph-depth", 0);
    mach.set_param.?(mach.state, "ph-spread", 0);
    const n = 24000;
    var il: [n]f32 = undefined;
    const zero: [n]f32 = @splat(0);
    var ol: [n]f32 = undefined;
    var or_: [n]f32 = undefined;
    for ([_]f64{ 44100, 48000, 96000 }) |sr| {
        const g = @tan(std.math.pi * 800 / sr);
        for ([_]f64{ 4, 6, 12 }, 0..) |stages, index| {
            mach.set_param.?(mach.state, "ph-stages", @floatFromInt(index));
            for ([_]f64{ 0, 0.8, -0.8 }) |fb| {
                mach.set_param.?(mach.state, "ph-feedback", fb);
                for (0..@as(usize, @intFromFloat(stages / 2))) |k| {
                    const hz = sr / std.math.pi * std.math.atan(g * @tan((2 * @as(f64, @floatFromInt(k)) + 1) * std.math.pi / (2 * stages)));
                    for (&il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr));
                    mach.reset(mach.state);
                    industrialStream(mach, sr, 257, &il, &zero, &ol, &or_);
                    try testing.expect(!inst.failed);
                    try testing.expect(industrialEnergy(ol[12000..]) < 1e-8);
                    for (or_) |x| try testing.expectEqual(@as(f32, 0), x);
                }
                // Independently derived transfer: (1-|fb|)(1+H)/2(1-fb H).
                const hz: f64 = 333;
                const angle = -2 * stages * std.math.atan(@tan(std.math.pi * hz / sr) / g);
                const power_ratio = (1 - @abs(fb)) * (1 - @abs(fb)) *
                    (2 + 2 * @cos(angle)) / (4 * (1 + fb * fb - 2 * fb * @cos(angle)));
                for (&il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / sr));
                mach.reset(mach.state);
                industrialStream(mach, sr, 128, &il, &zero, &ol, &or_);
                try testing.expectApproxEqAbs(power_ratio, phaserSineAmplitudeSquared(ol[12000..], hz, sr) / phaserSineAmplitudeSquared(il[12000..], hz, sr), 0.0001);
            }
        }
    }
}

test "phaser2: exact dry, mono compatibility, stereo modulation and complementary output" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const n = 24000;
    var il: [n]f32 = undefined;
    var a: [n]f32 = undefined;
    var b: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (&il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 700 * @as(f64, @floatFromInt(i)) / 48000));
    mach.set_param.?(mach.state, "ph-mix", 0);
    mach.reset(mach.state);
    industrialStream(mach, 48000, 128, &il, &il, &a, &r);
    try testing.expectEqualSlices(f32, &il, &a);
    try testing.expectEqualSlices(f32, &il, &r);
    mach.set_param.?(mach.state, "ph-mix", 1);
    mach.set_param.?(mach.state, "ph-spread", 0);
    mach.set_param.?(mach.state, "ph-feedback", 0);
    mach.set_param.?(mach.state, "ph-rate", 2);
    mach.reset(mach.state);
    industrialStream(mach, 48000, 128, &il, &il, &a, &r);
    try testing.expectEqualSlices(f32, &a, &r);
    mach.set_param.?(mach.state, "ph-mode", 1);
    mach.reset(mach.state);
    industrialStream(mach, 48000, 128, &il, &il, &b, &r);
    for (il, a, b) |x, main, aux| try testing.expectApproxEqAbs(x, main + aux, 1e-6);
    mach.set_param.?(mach.state, "ph-mode", 0);
    mach.set_param.?(mach.state, "ph-spread", 180);
    mach.reset(mach.state);
    industrialStream(mach, 48000, 128, &il, &il, &b, &r);
    var difference: f64 = 0;
    for (b, r) |l, right| difference += @abs(l - right);
    try testing.expect(difference / n > 0.01);
}

test "phaser2: free and beat-locked sweeps are block-invariant and synced rate ignores Hz" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const n = 96000;
    const il = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(il);
    const a = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(b);
    const r = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(r);
    for (il, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 400 * @as(f64, @floatFromInt(i)) / 48000));
    mach.set_param.?(mach.state, "ph-div", 4); // one quarter note
    for ([_]f64{ 0, 1 }) |sync| {
        mach.set_param.?(mach.state, "ph-sync", sync);
        mach.set_param.?(mach.state, "ph-rate", 1);
        mach.reset(mach.state);
        industrialStream(mach, 48000, 128, il, il, a, r);
        mach.reset(mach.state);
        industrialStream(mach, 48000, 257, il, il, b, r);
        for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 1e-6);
        if (sync == 1) {
            // 120 BPM / quarter note: exactly 24000 frames per sweep.
            for (a[48000..72000], a[72000..96000]) |x, y| try testing.expectApproxEqAbs(x, y, 1e-6);
            mach.set_param.?(mach.state, "ph-rate", 200);
            mach.reset(mach.state);
            industrialStream(mach, 48000, 257, il, il, b, r);
            for (a, b) |x, y| try testing.expectApproxEqAbs(x, y, 1e-6);
        }
    }
}

test "phaser2: factory presets and extreme automated stage/resonance changes stay finite" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    try testing.expect(inst.presets.count >= 9);
    try testing.expectEqual(@as(u32, 20 * 48000), mach.idleHold(48000, 0));
    var il: [1024]f32 = undefined;
    var ir: [1024]f32 = undefined;
    var ol: [1024]f32 = undefined;
    var or_: [1024]f32 = undefined;
    for (&il, &ir, 0..) |*l, *r, i| {
        const t = @as(f64, @floatFromInt(i)) / 48000;
        l.* = @floatCast(0.3 * @sin(2 * std.math.pi * 110 * t) + 0.2 * @sin(2 * std.math.pi * 1800 * t));
        r.* = @floatCast(0.4 * @sin(2 * std.math.pi * 750 * t));
    }
    for (0..inst.presets.count) |p| {
        const name = inst.presets.names[p].slice();
        if (std.mem.startsWith(u8, name, "User/") or std.mem.startsWith(u8, name, "Project/")) continue;
        mach.apply_preset.?(mach.state, @intCast(p));
        mach.reset(mach.state);
        industrialStream(mach, 48000, 256, &il, &ir, &ol, &or_);
        try testing.expect(!inst.failed);
        for (ol, or_) |l, r| try testing.expect(std.math.isFinite(l) and std.math.isFinite(r) and @abs(l) < 2 and @abs(r) < 2);
    }
    mach.set_param.?(mach.state, "ph-out", 0);
    mach.set_param.?(mach.state, "ph-depth", 3);
    mach.set_param.?(mach.state, "ph-spread", 180);
    mach.set_param.?(mach.state, "ph-rate", 250);
    for ([_]f64{ 44100, 48000, 96000 }) |sr| {
        mach.reset(mach.state);
        for (0..100) |i| {
            mach.set_param.?(mach.state, "ph-stages", @floatFromInt(i % 3));
            mach.set_param.?(mach.state, "ph-hz", if (i % 2 == 0) 30 else 8000);
            mach.set_param.?(mach.state, "ph-feedback", if (i % 2 == 0) -0.9 else 0.9);
            mach.set_param.?(mach.state, "ph-mode", @floatFromInt(i % 2));
            mach.set_param.?(mach.state, "ph-drive", if (i % 2 == 0) 0 else 24);
            industrialStream(mach, sr, 257, &il, &ir, &ol, &or_);
            try testing.expect(!inst.failed);
            for (ol, or_) |l, r| try testing.expect(std.math.isFinite(l) and std.math.isFinite(r) and @abs(l) < 4 and @abs(r) < 4);
        }
    }
}

test "phaser2: maximum fixed resonance decays within the declared tail" {
    const sets = [_]ParamSet{ .{ "ph-hz", 30 }, .{ "ph-depth", 0 }, .{ "ph-stages", 2 }, .{ "ph-feedback", 0.9 }, .{ "ph-spread", 0 }, .{ "ph-drive", 0 } };
    const out = try renderEffectImpulse("machines/phaser2/phaser2.fy", &sets, 1, 0, 960000);
    defer for (out) |o| testing.allocator.free(o);
    for (out[0][955200..]) |x| try testing.expect(@abs(x) < 1e-6);
    for (out[1]) |x| try testing.expectEqual(@as(f32, 0), x);
}

test "phaser2: no-op automation keeps the synchronized sweep aligned at a nonzero beat" {
    const a = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const ma = a.machineInterface();
    defer ma.deinit.?(ma.state, testing.allocator);
    const b = try FyRawMachine.create(testing.allocator, "machines/phaser2/phaser2.fy");
    const mb = b.machineInterface();
    defer mb.deinit.?(mb.state, testing.allocator);
    for ([_]machine.Machine{ ma, mb }) |m| {
        m.set_param.?(m.state, "ph-sync", 1);
        m.set_param.?(m.state, "ph-div", 4);
        m.set_param.?(m.state, "ph-out", 0);
        m.reset(m.state);
    }
    var ci: usize = 0;
    while (!std.mem.eql(u8, b.desc.controls[ci].idSlice(), "ph-out")) ci += 1;
    const norm = valueToNorm(b.desc.controls[ci], 0);
    var snap = std.mem.zeroes(snapshot.TrackSnapshot);
    snap.auto_points[0] = .{ .beat = 0, .value = norm };
    snap.auto_points[1] = .{ .beat = 100, .value = norm };
    snap.auto_point_count = 2;
    snap.lanes[0] = .{ .kind = .inst, .control = @intCast(ci), .points_start = 0, .points_count = 2 };
    snap.lane_count = 1;
    var cursors: [snapshot.MAX_LANES_PER_TRACK]u32 = @splat(0);
    const view = snapshot.AutoView{ .snap = &snap, .cursors = &cursors, .kind = .inst };
    const block = 256;
    var input: [block]f32 = undefined;
    var la: [block]f32 = undefined;
    var ra: [block]f32 = undefined;
    var lb: [block]f32 = undefined;
    var rb: [block]f32 = undefined;
    const ports = [_][*]const f32{ &input, &input };
    var ctx = std.mem.zeroes(machine.MachineCtx);
    ctx.sample_rate = 48000;
    ctx.tempo_bpm = 143;
    ctx.block_size = block;
    ctx.audio_in_count = 2;
    ctx.audio_in = @ptrCast(&ports[0]);
    for (0..256) |blk| {
        for (&input, 0..) |*x, i| x.* = @floatCast(0.2 * @sin(2 * std.math.pi * 333 * @as(f64, @floatFromInt(blk * block + i)) / 48000));
        ctx.ppq_position = 13.375 + @as(f64, @floatFromInt(blk * block)) * 143 / (60 * 48000);
        ctx.automation = null;
        testRender(ma, &ctx, &la, &ra);
        ctx.automation = &view;
        testRender(mb, &ctx, &lb, &rb);
        for (la, lb, ra, rb) |l1, l2, r1, r2| {
            try testing.expectApproxEqAbs(l1, l2, 1e-6);
            try testing.expectApproxEqAbs(r1, r2, 1e-6);
        }
    }
    const beat_off = try fyFieldOffset(b, "PhaserState.beat");
    try testing.expectApproxEqAbs(ctx.ppq_position + @as(f64, block) * 143 / (60.0 * 48000), b.readStateF64(0, beat_off), 1e-10);
}

test "realtime: asset publication coalesces safely and render never uses its allocator" {
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const m = inst.machineInterface();
    defer m.deinit.?(m.state, a);
    const old = inst.asset_versions.current().bindings[0].ptr;
    for (0..4) |_| try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/default.wav"));
    try testing.expectEqual(old, inst.asset_versions.current().bindings[0].ptr);
    try testing.expectEqual(@as(usize, 4), inst.asset_retired.len);
    const generation = inst.asset_generation;
    var failing = testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    inst.alloc = failing.allocator();
    defer inst.alloc = a;
    var l: [128]f32 = undefined;
    var rr: [128]f32 = undefined;
    const event = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 57, .velocity = 1 }};
    const ctx = machine.MachineCtx{ .sample_rate = 48_000, .block_size = 128, .block_start = 0, .tempo_bpm = 120, .ppq_position = 0, .transport_state = .playing, .note_in = &event, .note_in_count = 1 };
    testRender(m, &ctx, &l, &rr);
    try testing.expectEqual(@as(usize, 0), failing.allocations);
    try testing.expectEqual(generation, inst.asset_retired.ack.load(.acquire));
    for (l) |v| try testing.expect(std.math.isFinite(v));
    inst.alloc = a;
    inst.asset_retired.collect(inst, FyRawMachine.disposeAsset);
    try testing.expectEqual(@as(usize, 0), inst.asset_retired.len);
}

test "realtime: grouped controls are adopted together and code definitions stay sealed" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/juno2/juno2.fy");
    const m = inst.machineInterface();
    defer m.deinit.?(m.state, testing.allocator);
    const before = inst.audio_control_bits;
    inst.beginControlEdit();
    inst.setControlNorm(0, 0.25);
    inst.adoptControls(); // control thread suspended mid-transaction
    try testing.expectEqualSlices(u32, &before, &inst.audio_control_bits);
    inst.setControlNorm(1, 0.75);
    inst.endControlEdit();
    inst.adoptControls();
    try testing.expectEqual(@as(f32, 0.25), inst.audioNorm(0));
    try testing.expectEqual(@as(f32, 0.75), inst.audioNorm(1));
    try testing.expectError(error.PublishedCode, inst.host.compile("dsp: changed 1.0 ;"));
    try testing.expectError(error.PublishedCode, inst.host.startHotPatchServer());
    try testing.expectError(error.PublishedCode, inst.host.createAudioCallback(inst.desc.renderWord()));
}

test "realtime: rendering survives concurrent asset replacement and private compilation" {
    const a = testing.allocator;
    const inst = try FyRawMachine.createIsolated(a, "machines/sampler/sampler.fy");
    const m = inst.machineInterface();
    defer m.deinit.?(m.state, a);
    const Runner = struct {
        started: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        blocks: std.atomic.Value(u64) = .init(0),
        valid: bool = true,
        fn run(self: *@This(), mach: machine.Machine) void {
            var l: [128]f32 = undefined;
            var rr: [128]f32 = undefined;
            const notes = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 57, .velocity = 1 }};
            var ctx = machine.MachineCtx{ .sample_rate = 48_000, .block_size = 128, .block_start = 0, .tempo_bpm = 120, .ppq_position = 0, .transport_state = .playing, .note_in = &notes, .note_in_count = 1 };
            while (!self.stop.load(.acquire)) {
                mach.render(mach.state, &ctx, &l, &rr);
                for (l, rr) |x, y| if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
                    self.valid = false;
                };
                ctx.note_in_count = 0;
                ctx.block_start += 128;
                _ = self.blocks.fetchAdd(1, .monotonic);
                self.started.store(true, .release);
            }
        }
    };
    const Sleep = struct {
        extern "c" fn usleep(us: c_uint) c_int;
    };
    var runner = Runner{};
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ &runner, m });
    var joined = false;
    defer if (!joined) {
        runner.stop.store(true, .release);
        thread.join();
    };
    while (!runner.started.load(.acquire)) _ = Sleep.usleep(1000);
    for (0..40) |_| try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/default.wav"));
    const before_compile = runner.blocks.load(.monotonic);
    const prepared = try FyRawMachine.createIsolated(a, "machines/raw_fixtures/oscillator.fy");
    defer deinitImpl(prepared, a);
    try testing.expect(inst.host != prepared.host);
    const after_compile = runner.blocks.load(.monotonic);
    runner.stop.store(true, .release);
    thread.join();
    joined = true;
    try testing.expect(runner.valid);
    try testing.expect(after_compile > before_compile);
    inst.asset_retired.collect(inst, FyRawMachine.disposeAsset);
}

test "realtime: UI display holds an owned voice and scope version across renders" {
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/concoction/concoction.fy");
    defer deinitImpl(inst, a);
    inst.requestDisplay(); // UI prepares telemetry storage before rendering
    const note = [_]machine.NoteEvent{.{ .sample_offset = 0, .channel = 0, .note_id = 1, .kind = .note_on, .pitch = 60, .velocity = 0.8 }};
    var ctx = machine.MachineCtx{ .sample_rate = 48000, .block_size = 128, .block_start = 0, .tempo_bpm = 120, .ppq_position = 0, .transport_state = .playing, .note_in = &note, .note_in_count = 1 };
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    renderImpl(inst, &ctx, &l, &r);
    inst.requestDisplay(); // adopt the completed block and hold it
    const held = inst.display();
    try testing.expect(held.voice != null);
    try testing.expectEqual(@as(f64, 60), held.pitch);
    const state_hash = std.hash.Wyhash.hash(0, &held.selected_state);
    const scope_hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&held.scope));
    const old_head = held.scope_head;
    ctx.note_in_count = 0;
    // Poison the instance allocator: all subsequent display publications
    // are bounded copies into UI-prepared storage, even if UI is suspended.
    var poison = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    inst.alloc = poison.allocator();
    defer inst.alloc = a;
    const t = inst.display_telemetry.load(.acquire).?;
    for (0..100) |_| {
        t.requested.store(true, .release);
        renderImpl(inst, &ctx, &l, &r);
        try testing.expectEqual(state_hash, std.hash.Wyhash.hash(0, &held.selected_state));
        try testing.expectEqual(scope_hash, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&held.scope)));
        try testing.expectEqual(old_head, held.scope_head);
    }
    try testing.expectEqual(@as(usize, 0), poison.allocations);
    inst.requestDisplay();
    try testing.expect(inst.display().scope_head > old_head);
}

test "realtime: spectrum windows are copied from DSP into owned UI storage" {
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/geq8/geq8.fy");
    defer deinitImpl(inst, a);
    inst.requestDisplay();
    var il: [256]f32 = @splat(0.25);
    var ir: [256]f32 = @splat(-0.25);
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    const ports = [2][*]const f32{ &il, &ir };
    const ctx = machine.MachineCtx{ .sample_rate = 48000, .block_size = 256, .block_start = 0, .tempo_bpm = 120, .ppq_position = 0, .transport_state = .playing, .audio_in = &ports, .audio_in_count = 2 };
    renderImpl(inst, &ctx, &l, &r);
    inst.requestDisplay();
    const t = inst.display_telemetry.load(.acquire).?;
    try testing.expectEqual(@as(usize, 1), t.count);
    const di = t.probes[0].display;
    const held = inst.display().graphics[di].?;
    try testing.expectEqual(@as(usize, GRAPHIC_FFT), held[0].len);
    const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(held[0]));
    @memset(&il, 0.75);
    @memset(&ir, -0.75);
    for (0..40) |_| {
        t.requested.store(true, .release);
        renderImpl(inst, &ctx, &l, &r);
        try testing.expectEqual(hash, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(held[0])));
    }
    inst.requestDisplay();
    try testing.expect(hash != std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(inst.display().graphics[di].?[0])));
}

test "realtime: raw render and adoption leave interpreter TLS untouched" {
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/juno2/juno2.fy");
    defer deinitImpl(inst, a);
    const saved = Fy.Builtins.fyPtr;
    defer Fy.Builtins.fyPtr = saved;
    Fy.Builtins.fyPtr = 0;
    const note = [_]machine.NoteEvent{.{ .sample_offset = 0, .channel = 0, .note_id = 1, .kind = .note_on, .pitch = 60, .velocity = 0.8 }};
    const ctx = machine.MachineCtx{ .sample_rate = 48000, .block_size = 128, .block_start = 0, .tempo_bpm = 120, .ppq_position = 0, .transport_state = .playing, .note_in = &note, .note_in_count = 1 };
    var l: [128]f32 = undefined;
    var r: [128]f32 = undefined;
    adoptImpl(inst);
    renderImpl(inst, &ctx, &l, &r);
    try testing.expectEqual(@as(usize, 0), Fy.Builtins.fyPtr);
    for (l, r) |x, y| try testing.expect(std.math.isFinite(x) and std.math.isFinite(y));
}

test "Concoction LFO sync uses beats for short divisions and preserves Hz mode" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/concoction/concoction.fy");
    defer inst.machineInterface().deinit.?(inst, testing.allocator);
    const first = try fyFieldOffset(inst, "ConcoctionParams.l1-inc");
    const second = try fyFieldOffset(inst, "ConcoctionParams.l2-inc");
    applyControlValue(inst, "cn-l1-sync", 7);
    applyControlValue(inst, "cn-l2-sync", 8);
    adoptImpl(inst);
    for ([_]f64{ 90, 120 }) |tempo| {
        inst.syncRawParams(48_000, tempo);
        const beats = tempo / 60 * 32 / 48_000;
        try testing.expectApproxEqAbs(beats / 0.25, inst.readParamF64(first), 1e-10);
        try testing.expectApproxEqAbs(beats / 0.125, inst.readParamF64(second), 1e-10);
    }
    applyControlValue(inst, "cn-l1-sync", 0);
    adoptImpl(inst);
    inst.syncRawParams(48_000, 90);
    try testing.expectApproxEqAbs(@as(f64, 2 * 32.0 / 48_000.0), inst.readParamF64(first), 1e-8);
}

test "Prism neutral, moving stereo and mono compatibility" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/prism/prism.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var x: [8192]f32 = undefined;
    var y: [8192]f32 = undefined;
    var l: [8192]f32 = undefined;
    var r: [8192]f32 = undefined;
    for (&x, &y, 0..) |*a, *b, i| {
        a.* = @sin(@as(f32, @floatFromInt(i)) * 0.11) * 0.25;
        b.* = @cos(@as(f32, @floatFromInt(i)) * 0.09) * 0.25;
    }
    industrialStream(mach, 48000, 127, &x, &y, &l, &r);
    try testing.expectEqualSlices(f32, &x, &l);
    try testing.expectEqualSlices(f32, &y, &r);
    applyControlValue(inst, "pr-motion", 0.6);
    applyControlValue(inst, "pr-rate", 2);
    applyControlValue(inst, "pr-air", 0.4);
    applyControlValue(inst, "pr-bass", 140);
    industrialStream(mach, 48000, 128, &x, &x, &l, &r);
    var width: f32 = 0;
    for (x, l, r) |a, b, right| {
        try testing.expectApproxEqAbs(a, (b + right) * 0.5, 1e-6);
        width = @max(width, @abs(b - right));
    }
    try testing.expect(width > 0.05);
}

test "Prism isolates the side and attenuates bass without narrowing the highs" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/prism/prism.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const n = 12000;
    var x: [n]f32 = undefined;
    var y: [n]f32 = undefined;
    var l: [n]f32 = undefined;
    var r: [n]f32 = undefined;
    for (&x, &y, 0..) |*a, *b, i| {
        const t = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 48000;
        const diff = 0.2 * (@sin(40 * t) + @sin(4000 * t));
        a.* = @floatCast(0.1 * @sin(600 * t) + diff);
        b.* = @floatCast(0.1 * @sin(600 * t) - diff);
    }
    applyControlValue(inst, "pr-bass", 200);
    applyControlValue(inst, "pr-listen", 2);
    industrialStream(mach, 48000, 127, &x, &y, &l, &r);
    try testing.expectEqualSlices(f32, &l, &r);
    const tail = l[6000..];
    try testing.expect(industrialPower(tail, 40, 48000) < 0.000025);
    try testing.expect(industrialPower(tail, 600, 48000) < 1e-10);
    try testing.expect(industrialPower(tail, 4000, 48000) > 0.009);
    applyControlValue(inst, "pr-listen", 1);
    industrialStream(mach, 48000, 256, &x, &y, &l, &r);
    for (x, y, l, r) |a, b, left, right| {
        try testing.expectEqual(left, right);
        try testing.expectApproxEqAbs((a + b) * 0.5, left, 1e-6);
    }
}

test "Profit-5 Rev 3 keeps the bottom octave and sustains low resonance" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/profit5/profit5.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "p5-lvl-b", 0);
    applyControlValue(inst, "p5-vel", 0);
    applyControlValue(inst, "p5-age", 0);
    applyControlValue(inst, "p5-a-sus", 1);
    applyControlValue(inst, "p5-env", 0);
    applyControlValue(inst, "p5-kbd", 0);
    applyControlValue(inst, "p5-res", 0);
    applyControlValue(inst, "p5-cutoff", 18000);
    var power: [2]f64 = undefined;
    var l: [24000]f32 = undefined;
    var r: [256]f32 = undefined;
    for ([_]f32{ 24, 48, 36 }, 0..) |pitch, i| {
        mach.reset(mach.state);
        if (i == 2) {
            applyControlValue(inst, "p5-res", 1.05);
            applyControlValue(inst, "p5-cutoff", 39);
        }
        const on = [_]machine.NoteEvent{uniNote(.note_on, pitch)};
        var start: usize = 0;
        while (start < l.len) : (start += r.len) {
            const n = @min(r.len, l.len - start);
            uniBlock(mach, if (start == 0) &on else &.{}, l[start..][0..n], r[0..n]);
        }
        for (l) |sample| try testing.expect(std.math.isFinite(sample) and @abs(sample) < 2);
        if (i < 2) {
            power[i] = industrialPower(l[12000..], midiToHz(pitch), 48000);
        } else {
            try testing.expect(industrialPower(l[12000..], 39, 48000) > 0.0001);
        }
    }
    try testing.expect(power[1] > 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 1), power[0] / power[1], 0.14);
}

test "Profit-5 Rev 3 sync leaves a pulse high when the master resets before its falling edge" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/profit5/profit5.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "p5-lvl-b", 0);
    applyControlValue(inst, "p5-fine-b", 0);
    applyControlValue(inst, "p5-age", 0);
    applyControlValue(inst, "p5-cutoff", 18000);
    applyControlValue(inst, "p5-env", 0);
    applyControlValue(inst, "p5-res", 0);
    applyControlValue(inst, "p5-freq-a", -12);
    applyControlValue(inst, "p5-saw-a", 0);
    applyControlValue(inst, "p5-pul-a", 1);
    applyControlValue(inst, "p5-pw-a", 0.65);
    applyControlValue(inst, "p5-sync", 1);
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    uniBlock(mach, &.{uniNote(.note_on, 93)}, &l, &r);
    // Let the DC blockers settle, then move the edge inside the cycle.
    for (0..160) |_| uniBlock(mach, &.{}, &l, &r);
    try testing.expect(industrialEnergy(&l) < 1e-7);
    applyControlValue(inst, "p5-pw-a", 0.25);
    for (0..8) |_| uniBlock(mach, &.{}, &l, &r);
    try testing.expect(industrialEnergy(&l) > 1e-4);
}

test "Profit-5 Rev 3 keeps oscillator phases bounded under stacked audio-rate Poly-Mod" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/profit5/profit5.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    for ([_][]const u8{ "p5-pul-b", "p5-tri-b", "p5-pm-oscb", "p5-pm-fenv", "p5-pm-dfa", "p5-pm-dpw", "p5-pm-dfl", "p5-pul-a" }) |id| applyControlValue(inst, id, 1);
    applyControlValue(inst, "p5-freq-a", 24);
    applyControlValue(inst, "p5-freq-b", 24);
    const pha = try fyFieldOffset(inst, "P5State.pha");
    const phb = try fyFieldOffset(inst, "P5State.phb");
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    uniBlock(mach, &.{uniNote(.note_on, 108)}, &l, &r);
    for (0..32) |_| {
        uniBlock(mach, &.{}, &l, &r);
        for (l) |v| try testing.expect(std.math.isFinite(v) and @abs(v) < 4);
        for ([_]usize{ pha, phb }) |off| {
            const phase = inst.readStateF64(0, off);
            try testing.expect(phase >= 0 and phase < 1);
        }
    }
}

test "Juniper IR3109 second pole passes more top end and both taps stay bounded" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/jp8/jp8.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "jp-mix", 0);
    applyControlValue(inst, "jp-env-mod", 0);
    applyControlValue(inst, "jp-kf", 0);
    applyControlValue(inst, "jp-age", 0);
    applyControlValue(inst, "jp-cutoff", 3);
    var power: [2]f64 = undefined;
    var l: [12000]f32 = undefined;
    var r: [256]f32 = undefined;
    for (0..4) |i| {
        mach.reset(mach.state);
        applyControlValue(inst, "jp-slope", @floatFromInt(i % 2));
        applyControlValue(inst, "jp-res", if (i < 2) 0 else 10);
        const on = [_]machine.NoteEvent{uniNote(.note_on, 69)};
        var start: usize = 0;
        while (start < l.len) : (start += r.len) {
            const n = @min(r.len, l.len - start);
            uniBlock(mach, if (start == 0) &on else &.{}, l[start..][0..n], r[0..n]);
        }
        for (l) |sample| try testing.expect(std.math.isFinite(sample) and @abs(sample) < 2);
        if (i < 2) power[i] = industrialPower(l[6000..], 1320, 48000);
    }
    try testing.expect(power[1] > 0.000001 and power[1] > 4 * power[0]);
}

test "C-Beam M Board stays bounded with both filters at full resonance" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/cs80/cs80.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    applyControlValue(inst, "cb-reso", 10);
    applyControlValue(inst, "cb1-saw", 1);
    applyControlValue(inst, "cb1-sqr", 1);
    applyControlValue(inst, "cb1-pw", 6);
    applyControlValue(inst, "cb1-a-a", 0.01);
    applyControlValue(inst, "cb1-il", 8);
    applyControlValue(inst, "cb1-al", 10);
    applyControlValue(inst, "cb1-f-a", 0.06);
    applyControlValue(inst, "cb1-f-d", 0.3);
    applyControlValue(inst, "cb1-hpf", 2);
    applyControlValue(inst, "cb1-lpf", 8);
    applyControlValue(inst, "cb-age", 1);
    var l: [256]f32 = undefined;
    var r: [256]f32 = undefined;
    for ([_]f32{ 28, 68, 109 }) |pitch| {
        mach.reset(mach.state);
        const on = [_]machine.NoteEvent{uniNote(.note_on, pitch)};
        var peak: f32 = 0;
        for (0..96) |i| {
            uniBlock(mach, if (i == 0) &on else &.{}, &l, &r);
            for (l, r) |a, b| {
                try testing.expect(std.math.isFinite(a) and std.math.isFinite(b));
                peak = @max(peak, @abs(a), @abs(b));
            }
        }
        try testing.expect(peak > 0.001 and peak < 2);
    }
}

test "Rhodes Stage touch sheds more of the strike before the long ring" {
    var ratios: [2]f64 = undefined;
    for (&ratios, 0..) |*ratio, mode| {
        const inst = try FyRawMachine.create(testing.allocator, "machines/rhodes/rhodes.fy");
        const mach = inst.machineInterface();
        defer mach.deinit.?(mach.state, testing.allocator);
        try testing.expectEqual(@as(f32, 0), inst.controlNorm(mach.controlIndex("rd-touch").?));
        applyControlValue(inst, "rd-touch", @floatFromInt(mode));
        applyControlValue(inst, "rd-bar-detune", 0);
        adoptImpl(inst);
        var on = [_]machine.NoteEvent{.{ .sample_offset = 0, .kind = .note_on, .channel = 0, .note_id = 1, .pitch = 50, .velocity = 0.96 }};
        const strike = try testEnergy(mach, &on, 20);
        _ = try testEnergy(mach, &.{}, 80);
        const ring = try testEnergy(mach, &.{}, 20);
        try testing.expect(strike > 0.1 and ring > 0.1);
        ratio.* = ring / strike;
    }
    try testing.expect(ratios[1] < ratios[0]);
}

test "sampler mapping: repeated labels, velocity, root, held note and JSON recall" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("map");
    try T.sine(a, T.dir ++ "/map/tone.wav", 240, 1, null, null);
    try T.writeAll(T.dir ++ "/map/pair.sfz",
        \\<region> sample=tone.wav key=60 hivel=63 region_label=Pair
        \\<region> sample=tone.wav key=60 lovel=64 region_label=Pair
    );
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/map/pair.sfz"));
    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"Pair":{"map":[null,[71,73,90,127,60]]}}
    , .{});
    defer parsed.deinit();
    applyZonesJsonImpl(inst, parsed.value);
    const km = &inst.asset_keymap[0];
    try testing.expectEqual(@as(f64, 60), inst.mapped(km, 0).lo_key);
    try testing.expectEqual(@as(f64, 71), inst.mapped(km, 1).lo_key);
    try testing.expectEqual(@as(f64, 60), km.zones[1].lo_key);
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(a);
    try writeZonesJsonImpl(inst, &json, a);
    var saved = try std.json.parseFromSlice(std.json.Value, a, json.items, .{});
    defer saved.deinit();
    resetZoneEdits(inst);
    try testing.expectEqual(@as(f64, 60), inst.mapped(km, 1).lo_key);
    applyZonesJsonImpl(inst, saved.value);
    var out: [512 * 12]f32 = undefined;
    var miss = [_]machine.NoteEvent{T.on(72, 0.5)};
    T.play(inst, &miss, 12, &out);
    try testing.expect(T.rms(&out) < 0.00001);
    var hit = [_]machine.NoteEvent{T.on(72, 1)};
    T.play(inst, &hit, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 480), T.freq(out[2048..]), 0.01);
    resetZoneEdits(inst);
    T.play(inst, &.{}, 12, &out);
    try testing.expectApproxEqRel(@as(f64, 480), T.freq(out[2048..]), 0.01);
}

test "sampler mapping: full 256-region preset fits and recalls every range" {
    const T = keymap_test;
    const a = testing.allocator;
    T.mkdirs("maxmap");
    try T.sine(a, T.dir ++ "/maxmap/test.wav", 240, 0.1, null, null);
    var sfz: std.ArrayList(u8) = .empty;
    defer sfz.deinit(a);
    for (0..keymap.MAX_ZONES) |i| {
        try sfz.print(a, "<region> sample=test.wav key={d} region_label=layer-{d}\n", .{ i % 128, i });
    }
    try T.writeAll(T.dir ++ "/maxmap/all.sfz", sfz.items);
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    try testing.expect(inst.loadAssetRuntime(0, T.dir ++ "/maxmap/all.sfz"));
    try testing.expectEqual(keymap.MAX_ZONES, inst.asset_keymap[0].count);
    for (&inst.map_edits, 0..) |*r, i| {
        const k: i32 = @intCast(i % 128);
        r.* = .{ .low = k, .high = k, .root = k, .soft = if (i < 128) 0 else 64, .hard = if (i < 128) 63 else 127 };
    }
    const before = inst.map_edits;
    var content: [presets_mod.MAX_FILE]u8 = undefined;
    const n = buildPresetContent(inst, &content, .user).?;
    try testing.expect(n > 8192);
    var doc = try std.json.parseFromSlice(std.json.Value, a, content[0..n], .{});
    defer doc.deinit();
    inst.map_edits = mapping.empty;
    applyZonesJsonImpl(inst, doc.value.object.get("zones").?);
    try testing.expect(std.meta.eql(before, inst.map_edits));
}

test "sampler gutter: chromatic Weresax uses piano keys, acoustic kit keeps names" {
    const a = testing.allocator;
    const inst = try FyRawMachine.create(a, "machines/sampler/sampler.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, a);
    const km = &inst.asset_keymap[0];
    try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/karoryfer/weresax-alto.sfz"));
    try testing.expect(!km.isKit());
    try testing.expectEqual(@as(usize, 0), mach.noteLabels().len);
    inst.gutter = .names;
    inst.rebuildLabels(0);
    try testing.expectEqual(@as(usize, 32), mach.noteLabels().len);
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(a);
    try writeZonesJsonImpl(inst, &json, a);
    var saved = try std.json.parseFromSlice(std.json.Value, a, json.items, .{});
    defer saved.deinit();
    resetZoneEdits(inst);
    try testing.expectEqual(@as(usize, 0), mach.noteLabels().len);
    applyZonesJsonImpl(inst, saved.value);
    try testing.expectEqual(@as(usize, 32), mach.noteLabels().len);
    resetZoneEdits(inst);
    try testing.expect(inst.loadAssetRuntime(0, "machines/sampler/assets/vcsl/acoustic-kit.sfz"));
    try testing.expect(km.isKit());
    try testing.expectEqualStrings("KICK", mach.noteLabels()[0].labelSlice());
    inst.gutter = .piano;
    inst.rebuildLabels(0);
    try testing.expectEqual(@as(usize, 0), mach.noteLabels().len);
}

test "Ampstack distance defaults close, alters the cab and leaves bypass intact" {
    const path = "machines/amp2/amp2.fy";
    const original = try renderEffectImpulse(path, &.{}, 0.1, 0, 2048);
    defer for (original) |channel| testing.allocator.free(channel);
    for ([_]f64{ 0, 1 }) |cab| {
        const close = try renderEffectImpulse(path, &.{ .{ "amp-cab", cab }, .{ "amp-distance", 0 } }, 0.1, 0, 2048);
        defer for (close) |channel| testing.allocator.free(channel);
        const far = try renderEffectImpulse(path, &.{ .{ "amp-cab", cab }, .{ "amp-distance", 1 } }, 0.1, 0, 2048);
        defer for (far) |channel| testing.allocator.free(channel);
        if (cab == 0) {
            try testing.expectEqualSlices(f32, close[0], far[0]);
        } else {
            try testing.expectEqualSlices(f32, original[0], close[0]);
            var delta: f64 = 0;
            for (close[0], far[0]) |a, b| delta += @abs(a - b);
            try testing.expect(delta > 0.001 and std.math.isFinite(delta));
        }
    }
}

test "Ampstack additional voices remain silent at idle and differ from their base families" {
    const path = "machines/amp2/amp2.fy";
    for ([_]f64{ 4, 5 }, [_]f64{ 3, 0 }) |voice, base| {
        const settings = [_]ParamSet{ .{ "amp-voice", voice }, .{ "amp-cab", 5 } };
        const idle = try renderEffectImpulse(path, &settings, 0, 0, 512);
        defer for (idle) |ch| testing.allocator.free(ch);
        for (idle[0]) |x| try testing.expect(@abs(x) < 1e-7);
        const hit = try renderEffectImpulse(path, &settings, 0.4, 0, 4096);
        defer for (hit) |ch| testing.allocator.free(ch);
        const old = try renderEffectImpulse(path, &.{ .{ "amp-voice", base }, .{ "amp-cab", 5 } }, 0.4, 0, 4096);
        defer for (old) |ch| testing.allocator.free(ch);
        var delta: f64 = 0;
        for (hit[0], old[0]) |x, y| delta += @abs(x - y);
        try testing.expect(delta > 0.001 and std.math.isFinite(delta));
    }
}

test "Ampstack cabinet chain: Convo zero predelay passes the early wet response" {
    const path = "machines/convo/convo.fy";
    const zero = try renderEffectImpulse(path, &.{ .{ "convo-mix", 1 }, .{ "convo-predelay", 0 } }, 0.3, 0, 8192);
    defer for (zero) |channel| testing.allocator.free(channel);
    const delayed = try renderEffectImpulse(path, &.{ .{ "convo-mix", 1 }, .{ "convo-predelay", 1 } }, 0.3, 0, 8192);
    defer for (delayed) |channel| testing.allocator.free(channel);
    var peak: f32 = 0;
    for (zero[0][0..8144], delayed[0][48..]) |a, b| {
        peak = @max(peak, @abs(a));
        try testing.expectApproxEqAbs(a, b, 0.00001);
    }
    try testing.expect(peak > 0.00001);
}

test "Fretwire guitar adds bounded wrist motion to humanized fretted treble notes" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const bend = try fyFieldOffset(inst, "StringState.bend");
    applyControlValue(inst, "gt-hand", 0);
    for ([_]u8{ 64, 76, 76, 76 }, [_]f64{ 1, 0, 1, 1 }, [_]f64{ 0, 0, 3, 0 }, 0..) |key, amount, body, i| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-humanize", amount);
        applyControlValue(inst, "gt-body", body);
        var on = [_]machine.NoteEvent{keymap_test.on(key, 0.9)};
        try testing.expect(try testEnergy(mach, &on, 50) > 0);
        const voice = for (0..inst.regionCount()) |v| {
            if (inst.voice_gate[v]) break v;
        } else return error.NoActiveVoice;
        var peak: f64 = 0;
        for (0..100) |_| {
            _ = try testEnergy(mach, &.{}, 1);
            peak = @max(peak, @abs(inst.readStateF64(voice, bend)));
        }
        if (i == 3) try testing.expect(peak > 5 and peak <= 23.7) else try testing.expect(peak <= 1.7);
    }
}

test "Fretwire palm damps held notes and feedback releases" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    var levels: [3]f64 = undefined;
    for (0..3) |i| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-palm", if (i == 1) 1 else 0);
        applyControlValue(inst, "gt-feedback", if (i == 2) 1 else 0);
        var on = [_]machine.NoteEvent{keymap_test.on(59, 0.9)};
        _ = try testEnergy(mach, &on, 150);
        levels[i] = try testEnergy(mach, &.{}, 30);
        var off = [_]machine.NoteEvent{keymap_test.off(59)};
        _ = try testEnergy(mach, &off, 260);
        try testing.expect((try testEnergy(mach, &.{}, 8)) < 0.00001);
    }
    try testing.expect(levels[1] < levels[0] and levels[0] < levels[2] and std.math.isFinite(levels[2]));
}

test "Fretwire whammy moves held and released strings together and returns to pitch" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const delay = try fyFieldOffset(inst, "StringState.dl");
    applyControlValue(inst, "gt-release", 2);
    var chord = [_]machine.NoteEvent{ keymap_test.on(52, 0.9), keymap_test.on(64, 0.85) };
    _ = try testEnergy(mach, &chord, 20);
    var voices: [2]usize = undefined;
    var count: usize = 0;
    for (0..inst.regionCount()) |v| {
        if (!inst.voice_gate[v]) continue;
        try testing.expect(count < voices.len);
        voices[count] = v;
        count += 1;
    }
    try testing.expectEqual(voices.len, count);
    var off = [_]machine.NoteEvent{keymap_test.off(52)};
    _ = try testEnergy(mach, &off, 3);
    try testing.expect(inst.voice_gate[voices[0]] != inst.voice_gate[voices[1]]);
    var initial: [2]f64 = undefined;
    for (voices, &initial) |v, *d| d.* = inst.readStateF64(v, delay);
    for ([_]f64{ -3, 2, 0 }) |bar| {
        applyControlValue(inst, "gt-whammy", bar);
        try testing.expect(try testEnergy(mach, &.{}, 20) > 0);
        for (voices, initial) |v, d| {
            const ratio = inst.readStateF64(v, delay) / d;
            try testing.expectApproxEqAbs(@exp2(-bar / 12), ratio, @as(f64, if (bar == 0) 0.001 else 0.025));
        }
    }
}

test "Fretwire dead velocity latches damping at the split for the whole stroke" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const choke = try fyFieldOffset(inst, "StringState.choke");
    var levels: [3]f64 = undefined;
    for ([_]f64{ 0, 64, 63 }, 0..) |limit, i| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-dead-vel", limit);
        var on = [_]machine.NoteEvent{keymap_test.on(59, 64.0 / 127.0)};
        try testing.expect(try testEnergy(mach, &on, 4) > 0);
        applyControlValue(inst, "gt-dead-vel", 0);
        _ = try testEnergy(mach, &.{}, 16);
        levels[i] = try testEnergy(mach, &.{}, 5);
        for (0..inst.regionCount()) |v| {
            if (inst.voice_gate[v]) try testing.expectEqual(i == 1, inst.readStateF64(v, choke) > 0);
        }
    }
    try testing.expect(levels[1] < levels[0] * 0.1);
    try testing.expect(levels[2] > levels[0] * 0.9);
}

test "Fretwire finger lift staggers a chord only with humanize" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const lag = try fyFieldOffset(inst, "StringState.lift-lag");
    const loss = try fyFieldOffset(inst, "StringState.lift-loss");
    const stop = try fyFieldOffset(inst, "StringState.stop-at");
    for ([_]f64{ 0, 1 }) |amount| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-humanize", amount);
        var chord = [_]machine.NoteEvent{ keymap_test.on(55, 0.8), keymap_test.on(59, 0.8), keymap_test.on(64, 0.8) };
        _ = try testEnergy(mach, &chord, 20);
        var off = [_]machine.NoteEvent{ keymap_test.off(55), keymap_test.off(59), keymap_test.off(64) };
        _ = try testEnergy(mach, &off, 1);
        var first: f64 = 1e9;
        var last: f64 = 0;
        var count: usize = 0;
        for (0..inst.regionCount()) |v| {
            const contact = inst.readStateF64(v, stop);
            if (contact <= 0) continue;
            const delay = inst.readStateF64(v, lag);
            const rate = inst.readStateF64(v, loss);
            try testing.expect(delay >= 0 and delay <= 0.023 * 48000 * amount);
            try testing.expect(@abs(rate - 1) <= 0.361 * amount);
            first = @min(first, contact);
            last = @max(last, contact);
            count += 1;
        }
        try testing.expectEqual(@as(usize, 3), count);
        try testing.expectEqual(amount > 0, last > first);
    }
}

test "Fretwire fundamental reinforces a fresh pluck and skips dead strokes" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const end = try fyFieldOffset(inst, "StringState.fund-end");
    for ([_]f64{ 0, 0.5, 0.5 }, 0..) |amount, i| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-fund", amount);
        applyControlValue(inst, "gt-dead-vel", if (i == 2) 100 else 0);
        var on = [_]machine.NoteEvent{keymap_test.on(64, 0.7)};
        try testing.expect(try testEnergy(mach, &on, 4) > 0);
        const v = for (0..inst.regionCount()) |voice| {
            if (inst.voice_gate[voice]) break voice;
        } else return error.NoActiveVoice;
        const samples = inst.readStateF64(v, end);
        if (i == 1) try testing.expect(samples > 145 and samples < 220) else try testing.expectEqual(@as(f64, 0), samples);
    }
}

test "Fretwire humanized sweep keeps string order and endpoints in either direction" {
    const inst = try FyRawMachine.create(testing.allocator, "machines/guitar/guitar.fy");
    const mach = inst.machineInterface();
    defer mach.deinit.?(mach.state, testing.allocator);
    const et = try fyFieldOffset(inst, "StringState.et");
    const si = try fyFieldOffset(inst, "StringState.si");
    for ([_]f64{ 10, -10 }) |strum| {
        mach.reset(mach.state);
        applyControlValue(inst, "gt-humanize", 1);
        applyControlValue(inst, "gt-strum", strum);
        var chord: [6]machine.NoteEvent = undefined;
        for (&chord, [_]u8{ 40, 45, 50, 55, 59, 64 }) |*ev, key| ev.* = keymap_test.on(key, 0.8);
        _ = try testEnergy(mach, &chord, 1);
        var delays: [6]f64 = @splat(-1);
        for (0..inst.regionCount()) |v| {
            if (!inst.voice_gate[v]) continue;
            const index: usize = @intFromFloat(inst.readStateF64(v, si));
            delays[if (strum > 0) index else 5 - index] = 256 - inst.readStateF64(v, et);
        }
        try testing.expectEqual(@as(f64, 0), delays[0]);
        try testing.expectEqual(@as(f64, 2400), delays[5]);
        for (1..6) |i| try testing.expect(delays[i] > delays[i - 1]);
        try testing.expect(delays[1] > 480 and delays[4] > 1920);
    }
}
