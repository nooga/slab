//! Machine descriptor walker.
//!
//! A machine .fy file defines a `manifest` word (vocabulary in
//! machines/lib/manifest.fy) that builds a MachineDesc graph on the fy heap.
//! This module calls `manifest` on a compiled host and copies the graph into
//! a flat, bounded `Desc` — the single Zig-side source of truth that replaces
//! the old pipe-delimited .manifest text files.
//!
//! Every descriptor struct field is a fy `ptr` slot, so the raw mirrors are
//! flat arrays of tagged i64 values: ints and pointers untag with >>2;
//! "float" slots dual-decode (float tag 0b10 → mask, else int >>2).

const std = @import("std");
const Fy = @import("fy").Fy;
const FyHost = @import("fy_host.zig").FyHost;
const machine = @import("machine.zig");

pub const MAX_NAME = 64;
pub const MAX_WORD = 64;
pub const MAX_TEXT = 24;
/// A switch option's label. Short, because a control holds MAX_OPTS of them and a descriptor holds
/// MAX_CONTROLS controls: at MAX_TEXT the manifest walk overflowed the main thread's stack.
pub const MAX_OPT_TEXT = 16;
pub const MAX_CONTROLS = 160;
pub const MAX_OPTS = 40;
/// `sets` entries across a machine's switch options.
pub const MAX_OPT_SETS = 256;
pub const MAX_CONSTS = 16;
pub const MAX_STRIPS = 40;
pub const MAX_DISPLAYS = 16;
pub const MAX_ROWS = 8;
pub const MAX_PAGES = 8;
pub const MAX_ROW_CELLS = 16;
pub const MAX_CELL_ITEMS = 6;
pub const MAX_NOTE_LABELS = 32;
pub const MAX_BUFFERS = 8;
/// Gated shared words a machine may declare (docs/04 §Shared state).
pub const MAX_GATED = 4;
pub const MAX_ASSETS = 4;
pub const MAX_PATH = 128;
/// Largest shared region a machine may ask for (docs/04 §Shared state).
pub const MAX_SHARED = 1 << 20;
/// Largest integer range a display select steps through.
pub const MAX_DISPLAY_STEPS = 128;

pub const Mode = enum {
    voice_sample,
    effect_block,
};

pub const ParamCurve = enum {
    linear,
    exp, // log taper: frequencies, times (min > 0)
    pow, // squared audio taper: levels, sends, 0-based ranges
};

pub const ParamKind = enum {
    direct_f64,
    switch_sel,
    // Integer selector over [min, max]: stores the raw integer, rendered as a
    // detented rotary with generated number labels. For ranges too wide for
    // switch_sel's option list (e.g. the 32 DX7 algorithms).
    int_range,
};

/// Which catalogue control a panel draws for a control (docs/15 §Controls).
/// `auto` picks from the kind: knobs for values, an LED latch for OFF/ON,
/// a lever for other pairs, a list for 3–6 options, a stepped knob beyond.
pub const Widget = enum {
    auto,
    knob,
    fader,
    lever,
    slide,
    list,
    radio,
    button,
    display,
    vradio,
};

/// Picking option `opt` of control `ctl` on the panel also sets control
/// `id` to `value` (manifest `sets`): value units as in a preset, an option
/// index for a switch.
pub const OptSet = struct {
    ctl: u16 = 0,
    opt: u8 = 0,
    id: [MAX_TEXT:0]u8 = @splat(0),
    id_len: usize = 0,
    value: f64 = 0,

    pub fn idSlice(self: *const OptSet) []const u8 {
        return self.id[0..self.id_len];
    }
};

pub const Control = struct {
    module: [MAX_TEXT:0]u8 = @splat(0),
    module_len: usize = 0,
    label: [MAX_TEXT:0]u8 = @splat(0),
    label_len: usize = 0,
    id: [MAX_TEXT:0]u8 = @splat(0),
    id_len: usize = 0,
    kind: ParamKind = .direct_f64,
    offset: usize = 0,
    min: f64 = 0,
    max: f64 = 1,
    default: f64 = 0,
    curve: ParamCurve = .linear,
    widget: Widget = .auto,
    /// Takes a whole column of its strip (`span-rows`).
    span_rows: bool = false,
    // switch_sel only: discrete options. The control stores the selected
    // index; sync writes option_values[index] to the param offset.
    option_count: usize = 0,
    option_values: [MAX_OPTS]f64 = @splat(0),
    option_labels: [MAX_OPTS][MAX_OPT_TEXT:0]u8 = @splat(@as([MAX_OPT_TEXT:0]u8, @splat(0))),

    pub fn optionLabelZ(self: *const Control, i: usize) [*:0]const u8 {
        return @ptrCast(&self.option_labels[i][0]);
    }

    pub fn moduleSlice(self: *const Control) []const u8 {
        return self.module[0..self.module_len];
    }

    pub fn moduleZ(self: *const Control) [*:0]const u8 {
        return @ptrCast(&self.module[0]);
    }

    pub fn labelZ(self: *const Control) [*:0]const u8 {
        return @ptrCast(&self.label[0]);
    }

    pub fn idSlice(self: *const Control) []const u8 {
        return self.id[0..self.id_len];
    }

    /// Centred range (-x..x): drawn from the middle out.
    pub fn bipolar(self: *const Control) bool {
        return self.kind == .direct_f64 and self.min < 0 and self.min == -self.max;
    }

    fn isOnOff(self: *const Control) bool {
        return self.option_count == 2 and
            std.mem.eql(u8, std.mem.span(self.optionLabelZ(0)), "OFF") and
            std.mem.eql(u8, std.mem.span(self.optionLabelZ(1)), "ON");
    }

    /// The widget the panel draws: the declared one, or the default for
    /// the kind.
    pub fn widgetFor(self: *const Control) Widget {
        if (self.widget != .auto) return self.widget;
        return switch (self.kind) {
            .direct_f64, .int_range => .knob,
            .switch_sel => if (self.isOnOff())
                .button
            else switch (self.option_count) {
                2 => .lever,
                3...6 => .list,
                else => .knob,
            },
        };
    }

    /// Whether `w` can edit this control: faders take values, buttons and
    /// levers two options, the selectors any option list.
    fn widgetFits(self: *const Control, w: Widget) bool {
        return switch (w) {
            .auto, .knob => true,
            .fader => self.kind == .direct_f64,
            .button, .lever => self.kind == .switch_sel and self.option_count == 2,
            .slide, .list, .radio, .vradio => self.kind == .switch_sel,
            .display => self.kind == .switch_sel or
                (self.kind == .int_range and self.max - self.min < MAX_DISPLAY_STEPS),
        };
    }
};

pub const ConstF64 = struct {
    offset: usize = 0,
    value: f64 = 0,
};

/// A host-allocated audio-rate f64 buffer the machine requests by length in
/// seconds. The host allocates per channel and writes the base pointer +
/// element count into that channel's state at the two introspected offsets.
pub const BufferReq = struct {
    name: [MAX_TEXT:0]u8 = @splat(0),
    name_len: usize = 0,
    ptr_offset: usize = 0,
    len_offset: usize = 0,
    seconds: f64 = 0,

    pub fn nameSlice(self: *const BufferReq) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// A read-only audio asset loaded from disk at create. The host writes the
/// base pointer, sample count, and native sample rate into PARAMS at the
/// three introspected offsets (shared across voices).
pub const AssetReq = struct {
    name: [MAX_TEXT:0]u8 = @splat(0),
    name_len: usize = 0,
    ptr_offset: usize = 0,
    len_offset: usize = 0,
    sr_offset: usize = 0,
    file: [MAX_PATH:0]u8 = @splat(0),
    file_len: usize = 0,
    /// `keymap` instead of `asset`: the three offsets take the sample
    /// pool's pointer, the zone table's pointer and the zone count.
    keymap: bool = false,
    /// `wavetable` instead of `asset`: the host band-limits the file into
    /// mipmapped frames (src/wavetable.zig) and writes the table's pointer
    /// at ptr_offset and its frame count at len_offset (sr_offset unused).
    wavetable: bool = false,
    /// `convolver` instead of `asset`: an impulse response, loaded as an
    /// asset (offsets as for one) and also convolved with the machine's
    /// input by the host, which hands the kernel io.cv-l / io.cv-r
    /// (src/convolver.zig).
    convolver: bool = false,
    /// Keymaps: where the per-zone edits pointer goes in PARAMS.
    edits_offset: usize = 0,
    /// Keymaps: low-pass the pool at `aa_ratio` x this control's value
    /// (`keymap-antialias`); empty = never.
    aa_control: [MAX_TEXT:0]u8 = @splat(0),
    aa_control_len: usize = 0,
    aa_ratio: f64 = 0,
    aa_cap: usize = 0,
    /// Native frames per keymap file, zero for full-length playback with mips.
    window: usize = 0,

    pub fn aaControl(self: *const AssetReq) []const u8 {
        return self.aa_control[0..self.aa_control_len];
    }

    pub fn fileSlice(self: *const AssetReq) []const u8 {
        return self.file[0..self.file_len];
    }

    pub fn nameSlice(self: *const AssetReq) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const Strip = struct {
    module: [MAX_TEXT:0]u8 = @splat(0),
    module_len: usize = 0,
    cols: usize = 1,

    pub fn moduleSlice(self: *const Strip) []const u8 {
        return self.module[0..self.module_len];
    }

    pub fn moduleZ(self: *const Strip) [*:0]const u8 {
        return @ptrCast(&self.module[0]);
    }
};

pub const DisplayKind = enum { adsr, waveform, meter, response, algo, eg4, zones, segments, dynamics, taps, decay, graphic, wavetable, filter, lfo, env, dock, scope, matrix, chorus, heads, sideband, tuning, rotor, sweep, tape, kit, rc_env, jp_env, cb_env, fm_env, drums, pitch, stereo_scope, amp };

/// Wavetable display slots: the newest voice's position and warp amount
/// (state byte offsets), then the frames in each bank table.
pub const WavetableOffset = enum(usize) { pos = 0, warp, frames };

/// Filter, LFO and envelope displays read two state f64s of the newest
/// voice: cutoff Hz and resonance, phase and value, level and stage.
pub const LiveOffset = enum(usize) { a = 0, b };

pub const MAX_MODS = 32;

/// A modulation source the dock offers, or a destination knob
/// (docs/15 §Modulation).
pub const Mod = struct {
    /// A dock source, a destination knob, or a built-in route (a knob
    /// that sets how much a source moves a destination outside the
    /// matrix, like a filter's ENV amount).
    kind: enum { source, dest, fixed } = .source,
    name: [MAX_TEXT:0]u8 = @splat(0),
    name_len: usize = 0,
    /// The matrix's SRC or DEST option index.
    index: usize = 0,
    /// State byte offset of the live value.
    offset: usize = 0,
    bipolar: bool = false,
    /// Destinations: the control the id names; built-in routes: their
    /// amount knob.
    control: usize = 0,
    /// Built-in routes: the DEST option (`index` is the SRC option).
    dst: usize = 0,

    pub fn nameSlice(self: *const Mod) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Algo display slots in `Display.offsets`, in the order `algo-display`
/// pushes them: operator count, row stride, then the row offsets (all in
/// f64 elements) of the modulation matrix m[carrier][modulator], the
/// carrier flags and the feedback flags.
pub const AlgoOffset = enum(usize) { ops = 0, stride, matrix, carriers, feedback };
pub const MAX_ALGO_OPS = 8;

/// Meter display state-offset slots (byte offsets into a region's state),
/// in the order the manifest `meter-display` word pushes them.
pub const METER_OFFSETS = 7;
pub const MeterOffset = enum(usize) { gmin = 0, ipk, opk, msm, mss, msum, mn };

/// Dynamics display state-offset slots, in `dyn-display`'s order; `knee`
/// is 0 unless `dyn-display-knee` set it.
pub const DynOffset = enum(usize) { gr = 0, lvl, knee };

pub const Display = struct {
    name: [MAX_TEXT:0]u8 = @splat(0),
    name_len: usize = 0,
    kind: DisplayKind = .adsr,
    source: [MAX_TEXT:0]u8 = @splat(0),
    source_len: usize = 0,
    /// Meter kind only: state byte offsets, see MeterOffset.
    offsets: [METER_OFFSETS]usize = @splat(0),

    pub fn nameSlice(self: *const Display) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn sourceSlice(self: *const Display) []const u8 {
        return self.source[0..self.source_len];
    }

    pub fn meterOffset(self: *const Display, o: MeterOffset) usize {
        return self.offsets[@intFromEnum(o)];
    }

    pub fn dynOffset(self: *const Display, o: DynOffset) usize {
        return self.offsets[@intFromEnum(o)];
    }

    pub fn algoOffset(self: *const Display, o: AlgoOffset) usize {
        return self.offsets[@intFromEnum(o)];
    }

    pub fn wtOffset(self: *const Display, o: WavetableOffset) usize {
        return self.offsets[@intFromEnum(o)];
    }

    pub fn liveOffset(self: *const Display, o: LiveOffset) usize {
        return self.offsets[@intFromEnum(o)];
    }
};

pub const LayoutItem = struct { is_display: bool = false, index: usize = 0, weight: f32 = 1 };
pub const LayoutCell = struct {
    items: [MAX_CELL_ITEMS]LayoutItem = undefined,
    item_count: usize = 0,
    weight: f32 = 1,
};
pub const LayoutRow = struct {
    cells: [MAX_ROW_CELLS]LayoutCell = undefined,
    cell_count: usize = 0,
    weight: f32 = 1,
};

/// One tab of a paged panel: a name and its own layout-row tree. Built only
/// when the manifest declares `page`s; otherwise the panel uses `Desc.rows`.
pub const Page = struct {
    name: [MAX_TEXT:0]u8 = @splat(0),
    name_len: usize = 0,
    rows: [MAX_ROWS]LayoutRow = undefined,
    row_count: usize = 0,

    pub fn nameSlice(self: *const Page) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn nameZ(self: *const Page) [*:0]const u8 {
        return @ptrCast(&self.name[0]);
    }
};

pub const Desc = struct {
    name: [MAX_NAME]u8 = @splat(0),
    name_len: usize = 0,
    mode: Mode = .voice_sample,
    render_word: [MAX_WORD]u8 = @splat(0),
    render_word_len: usize = 0,
    prepare_word: [MAX_WORD]u8 = @splat(0),
    prepare_word_len: usize = 0,
    note_on_word: [MAX_WORD]u8 = @splat(0),
    note_on_word_len: usize = 0,
    note_off_word: [MAX_WORD]u8 = @splat(0),
    note_off_word_len: usize = 0,
    block_prepare_word: [MAX_WORD]u8 = @splat(0),
    block_prepare_word_len: usize = 0,
    // Per-note expression hook (docs/22): retunes the voice to ctx.pitch.
    note_expr_word: [MAX_WORD]u8 = @splat(0),
    note_expr_word_len: usize = 0,
    /// A cheaper render word for blocks where the params f64 at
    /// `render_lite_sel` (byte offset) is exactly 0.
    render_lite_word: [MAX_WORD]u8 = @splat(0),
    render_lite_word_len: usize = 0,
    render_lite_sel: usize = 0,
    /// Params byte offset + 1 of the f64 the host sets to 1.0 while a
    /// sidechain key is connected (0.0 otherwise); 0 = the machine
    /// doesn't ask.
    key_flag: usize = 0,
    /// Voice machines: a control-rate word the host runs on each voice every
    /// `control_period` samples, counted from its note-on (docs/04).
    control_word: [MAX_WORD]u8 = @splat(0),
    control_word_len: usize = 0,
    control_period: usize = 0,
    /// Voice machines: one region shared by every voice (docs/04 §Shared
    /// state), and the render word that runs over it in lockstep with the
    /// voices, `shared_period` samples at a time. 0 / empty = none.
    shared_size: usize = 0,
    shared_word: [MAX_WORD]u8 = @splat(0),
    shared_word_len: usize = 0,
    shared_period: usize = 0,
    /// More render words over the shared region, each asleep until the
    /// f64 at its `gate` byte offset in the region is set nonzero.
    gated_word: [MAX_GATED][MAX_WORD]u8 = @splat(@splat(0)),
    gated_word_len: [MAX_GATED]usize = @splat(0),
    gated_gate: [MAX_GATED]usize = @splat(0),
    gated_count: usize = 0,
    /// State byte offset + 1 of the f64 a voice keeps at its own level,
    /// which idling watches besides its output; 0 = output only.
    voice_level_sel: usize = 0,
    /// Params byte offset + 1 of the f64 holding the machine's latency in
    /// samples (docs/07 §PDC); 0 = none.
    latency_sel: usize = 0,
    /// Seconds of silent output past which the machine still plays stored
    /// sound, beyond its buffers (docs/04 §Idle skipping); negative = never
    /// idle-skip it.
    tail_s: f64 = 0,
    /// Poly legato (manifest `legato-span!`): a note starting while exactly
    /// one note is held, within this many semitones of it and at least
    /// LEGATO_GAP_S after it, plays legato on that note's voice. 0 = off.
    legato_span: f64 = 0,
    // Generic derived-params hook: a dsp2 word (params derive-data --) the host
    // calls each block, plus an opaque machine-built data pointer. Lets a
    // machine keep all its specific logic in fy (e.g. FM-86 algorithm routing)
    // instead of the frame.
    derive_word: [MAX_WORD]u8 = @splat(0),
    derive_word_len: usize = 0,
    derive_data: usize = 0,
    state_size: usize = 0,
    params_size: usize = 0,
    panel_w: f32 = 128,
    controls: [MAX_CONTROLS]Control = undefined,
    control_count: usize = 0,
    opt_sets: [MAX_OPT_SETS]OptSet = undefined,
    opt_set_count: usize = 0,
    consts: [MAX_CONSTS]ConstF64 = undefined,
    const_count: usize = 0,
    strips: [MAX_STRIPS]Strip = undefined,
    strip_count: usize = 0,
    displays: [MAX_DISPLAYS]Display = undefined,
    display_count: usize = 0,
    rows: [MAX_ROWS]LayoutRow = undefined,
    row_count: usize = 0,
    // Tabbed panel: when non-empty, each page is a named tab carrying its own
    // row tree, and the top-level `rows` are unused.
    pages: [MAX_PAGES]Page = undefined,
    page_count: usize = 0,
    // note-on receives raw MIDI pitch instead of Hz (drum machines).
    note_pitch: bool = false,
    // Voices write out-l and out-r; effects get one true-stereo pass.
    stereo: bool = false,
    /// io.det can come from a sidechain key (docs/23 §Sidechain keys).
    sidechain: bool = false,
    note_labels: [MAX_NOTE_LABELS]machine.NoteLabel = undefined,
    note_label_count: usize = 0,
    buffers: [MAX_BUFFERS]BufferReq = undefined,
    buffer_count: usize = 0,
    // Voice count for polyphonic voice-sample machines; 1 = mono.
    voices: usize = 1,
    assets: [MAX_ASSETS]AssetReq = undefined,
    asset_count: usize = 0,
    mods: [MAX_MODS]Mod = undefined,
    mod_count: usize = 0,
    /// The mod matrix: slots of `<prefix><n>-src`, -dst, -amt controls.
    matrix: [MAX_TEXT:0]u8 = @splat(0),
    matrix_len: usize = 0,
    matrix_slots: usize = 0,

    pub fn matrixPrefix(self: *const Desc) []const u8 {
        return self.matrix[0..self.matrix_len];
    }

    pub fn noteLabels(self: *const Desc) []const machine.NoteLabel {
        return self.note_labels[0..self.note_label_count];
    }

    pub fn nameSlice(self: *const Desc) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn renderWord(self: *const Desc) []const u8 {
        return self.render_word[0..self.render_word_len];
    }

    pub fn prepareWord(self: *const Desc) ?[]const u8 {
        return if (self.prepare_word_len == 0) null else self.prepare_word[0..self.prepare_word_len];
    }

    pub fn noteOnWord(self: *const Desc) ?[]const u8 {
        return if (self.note_on_word_len == 0) null else self.note_on_word[0..self.note_on_word_len];
    }

    pub fn noteOffWord(self: *const Desc) ?[]const u8 {
        return if (self.note_off_word_len == 0) null else self.note_off_word[0..self.note_off_word_len];
    }

    pub fn noteExprWord(self: *const Desc) ?[]const u8 {
        return if (self.note_expr_word_len == 0) null else self.note_expr_word[0..self.note_expr_word_len];
    }

    pub fn controlWord(self: *const Desc) ?[]const u8 {
        return if (self.control_word_len == 0) null else self.control_word[0..self.control_word_len];
    }

    pub fn sharedWord(self: *const Desc) ?[]const u8 {
        return if (self.shared_word_len == 0) null else self.shared_word[0..self.shared_word_len];
    }

    pub fn renderLiteWord(self: *const Desc) ?[]const u8 {
        return if (self.render_lite_word_len == 0) null else self.render_lite_word[0..self.render_lite_word_len];
    }

    pub fn blockPrepareWord(self: *const Desc) ?[]const u8 {
        return if (self.block_prepare_word_len == 0) null else self.block_prepare_word[0..self.block_prepare_word_len];
    }

    pub fn deriveWord(self: *const Desc) ?[]const u8 {
        return if (self.derive_word_len == 0) null else self.derive_word[0..self.derive_word_len];
    }

    pub fn stripIndexByModule(self: *const Desc, name: []const u8) ?usize {
        for (self.strips[0..self.strip_count], 0..) |*s, i| {
            if (std.mem.eql(u8, s.moduleSlice(), name)) return i;
        }
        return null;
    }

    pub fn displayIndexByName(self: *const Desc, name: []const u8) ?usize {
        for (self.displays[0..self.display_count], 0..) |*d, i| {
            if (std.mem.eql(u8, d.nameSlice(), name)) return i;
        }
        return null;
    }
};

// ── fy-heap mirrors (field order matches machines/lib/manifest.fy) ────

const MachineDescRaw = extern struct {
    name: Fy.Value,
    mode: Fy.Value,
    render: Fy.Value,
    prepare: Fy.Value,
    note_on: Fy.Value,
    note_off: Fy.Value,
    block_prepare: Fy.Value,
    state_size: Fy.Value,
    params_size: Fy.Value,
    panel_w: Fy.Value,
    controls: Fy.Value,
    strips: Fy.Value,
    displays: Fy.Value,
    rows: Fy.Value,
    consts: Fy.Value,
    note_pitch: Fy.Value,
    note_labels: Fy.Value,
    buffers: Fy.Value,
    voices: Fy.Value,
    assets: Fy.Value,
    pages: Fy.Value,
    derive: Fy.Value,
    derive_data: Fy.Value,
    stereo: Fy.Value,
    note_expr: Fy.Value,
    sidechain: Fy.Value,
    render_lite: Fy.Value,
    render_lite_sel: Fy.Value,
    key_flag: Fy.Value,
    control: Fy.Value,
    control_period: Fy.Value,
    latency: Fy.Value,
    tail: Fy.Value,
    mods: Fy.Value,
    matrix: Fy.Value,
    matrix_slots: Fy.Value,
    legato_span: Fy.Value,
    shared: Fy.Value,
    shared_period: Fy.Value,
    shared_size: Fy.Value,
    voice_level: Fy.Value,
    gated: Fy.Value,
};

const GatedRaw = extern struct { next: Fy.Value, word: Fy.Value, gate: Fy.Value };

const ModRaw = extern struct { next: Fy.Value, kind: Fy.Value, name: Fy.Value, index: Fy.Value, offset: Fy.Value, flag: Fy.Value };

const PageRaw = extern struct { next: Fy.Value, name: Fy.Value, rows: Fy.Value };

const ControlRaw = extern struct {
    next: Fy.Value,
    module: Fy.Value,
    label: Fy.Value,
    id: Fy.Value,
    kind: Fy.Value,
    offset: Fy.Value,
    min: Fy.Value,
    max: Fy.Value,
    default: Fy.Value,
    curve: Fy.Value,
    options: Fy.Value,
    widget: Fy.Value,
    span: Fy.Value,
};

const OptionRaw = extern struct { next: Fy.Value, label: Fy.Value, value: Fy.Value, sets: Fy.Value };
const SetRaw = extern struct { next: Fy.Value, id: Fy.Value, value: Fy.Value };
const StripRaw = extern struct { next: Fy.Value, module: Fy.Value, cols: Fy.Value };
const DisplayRaw = extern struct {
    next: Fy.Value,
    name: Fy.Value,
    kind: Fy.Value,
    sources: Fy.Value,
    off0: Fy.Value,
    off1: Fy.Value,
    off2: Fy.Value,
    off3: Fy.Value,
    off4: Fy.Value,
    off5: Fy.Value,
    off6: Fy.Value,
};
const RowRaw = extern struct { next: Fy.Value, weight: Fy.Value, cells: Fy.Value };
const CellRaw = extern struct { next: Fy.Value, weight: Fy.Value, items: Fy.Value };
const ItemRaw = extern struct { next: Fy.Value, name: Fy.Value, weight: Fy.Value };
const ConstRaw = extern struct { next: Fy.Value, offset: Fy.Value, value: Fy.Value };
const NoteLabelRaw = extern struct { next: Fy.Value, pitch: Fy.Value, label: Fy.Value };
const BufferRaw = extern struct { next: Fy.Value, name: Fy.Value, ptr_offset: Fy.Value, len_offset: Fy.Value, seconds: Fy.Value };
const AssetRaw = extern struct { next: Fy.Value, name: Fy.Value, ptr_offset: Fy.Value, len_offset: Fy.Value, sr_offset: Fy.Value, file: Fy.Value, kind: Fy.Value, edits_offset: Fy.Value, aa_control: Fy.Value, aa_ratio: Fy.Value, aa_cap: Fy.Value, window: Fy.Value };

// ── tagged-value decode ───────────────────────────────────────────────

fn asInt(v: Fy.Value) i64 {
    return v >> 2;
}

// Dual decode: number slots may hold a float (tag 0b10) or an int literal.
fn asF64(v: Fy.Value) f64 {
    if ((v & 3) == 2) return @bitCast(@as(u64, @bitCast(v)) & ~@as(u64, 3));
    return @floatFromInt(v >> 2);
}

fn rawPtr(comptime T: type, v: Fy.Value) ?*const T {
    const p: usize = @intCast(@as(u64, @bitCast(v)) >> 2);
    if (p == 0) return null;
    return @ptrFromInt(p);
}

fn cstrSlice(v: Fy.Value) []const u8 {
    const p: usize = @intCast(@as(u64, @bitCast(v)) >> 2);
    if (p == 0) return "";
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(p)));
}

fn copyBuf(dest: []u8, src: []const u8) !usize {
    if (src.len > dest.len) return error.MachineDescStringTooLong;
    @memcpy(dest[0..src.len], src);
    return src.len;
}

fn copyText(dest: *[MAX_TEXT:0]u8, src: []const u8) !usize {
    if (src.len >= MAX_TEXT) return error.MachineDescStringTooLong;
    @memcpy(dest[0..src.len], src);
    dest[src.len] = 0;
    return src.len;
}

// An algo display reads its routing from the machine's derive-data table,
// one row per value of the selector control it names.
fn readAlgoDisplay(d: *const Desc, out: *Display, disp: *const DisplayRaw) !void {
    const raw = [_]Fy.Value{ disp.off0, disp.off1, disp.off2, disp.off3, disp.off4 };
    for (out.offsets[0..raw.len], raw) |*o, v| o.* = @intCast(asInt(v));
    const ops = out.algoOffset(.ops);
    const stride = out.algoOffset(.stride);
    if (d.derive_data == 0 or ops == 0 or ops > MAX_ALGO_OPS) return error.InvalidMachineDesc;
    if (out.algoOffset(.matrix) + ops * ops > stride or
        out.algoOffset(.carriers) + ops > stride or
        out.algoOffset(.feedback) + ops > stride) return error.InvalidMachineDesc;
    for (d.controls[0..d.control_count]) |*ctl| {
        if (std.mem.eql(u8, ctl.idSlice(), out.sourceSlice())) {
            if (ctl.kind != .int_range) return error.InvalidMachineDesc;
            return;
        }
    }
    return error.InvalidMachineDesc;
}

// ── walker ────────────────────────────────────────────────────────────

/// Call `manifest` on an already-compiled host and copy the descriptor
/// graph out of the fy heap into a flat Desc.
pub fn read(host: *FyHost) !Desc {
    const val = try host.callWord("manifest");
    const md = rawPtr(MachineDescRaw, val) orelse return error.InvalidMachineDesc;

    var d = Desc{};
    d.name_len = try copyBuf(d.name[0..], cstrSlice(md.name));
    if (d.name_len == 0) return error.InvalidMachineDesc;
    d.mode = switch (asInt(md.mode)) {
        0 => .voice_sample,
        2 => .effect_block,
        else => return error.InvalidMachineDesc,
    };
    d.render_word_len = try copyBuf(d.render_word[0..], cstrSlice(md.render));
    if (d.render_word_len == 0) return error.InvalidMachineDesc;
    d.prepare_word_len = try copyBuf(d.prepare_word[0..], cstrSlice(md.prepare));
    d.note_on_word_len = try copyBuf(d.note_on_word[0..], cstrSlice(md.note_on));
    d.note_off_word_len = try copyBuf(d.note_off_word[0..], cstrSlice(md.note_off));
    d.block_prepare_word_len = try copyBuf(d.block_prepare_word[0..], cstrSlice(md.block_prepare));
    d.derive_word_len = try copyBuf(d.derive_word[0..], cstrSlice(md.derive));
    d.note_expr_word_len = try copyBuf(d.note_expr_word[0..], cstrSlice(md.note_expr));
    d.render_lite_word_len = try copyBuf(d.render_lite_word[0..], cstrSlice(md.render_lite));
    d.render_lite_sel = @intCast(asInt(md.render_lite_sel));
    d.key_flag = @intCast(asInt(md.key_flag));
    d.latency_sel = @intCast(asInt(md.latency));
    d.tail_s = asF64(md.tail);
    if (d.mode == .voice_sample) d.legato_span = @max(0, asF64(md.legato_span));
    d.control_word_len = try copyBuf(d.control_word[0..], cstrSlice(md.control));
    d.control_period = @intCast(asInt(md.control_period));
    if (d.control_word_len > 0 and (d.mode != .voice_sample or d.control_period == 0)) return error.InvalidMachineDesc;
    d.shared_size = @intCast(@max(0, asInt(md.shared_size)));
    d.shared_word_len = try copyBuf(d.shared_word[0..], cstrSlice(md.shared));
    d.shared_period = @intCast(@max(0, asInt(md.shared_period)));
    if (d.shared_size > MAX_SHARED) return error.InvalidMachineDesc;
    if (d.shared_word_len > 0 and (d.mode != .voice_sample or d.shared_period == 0 or d.shared_size == 0))
        return error.InvalidMachineDesc;
    var gated_it = rawPtr(GatedRaw, md.gated);
    while (gated_it) |g| : (gated_it = rawPtr(GatedRaw, g.next)) {
        if (d.gated_count >= MAX_GATED) return error.InvalidMachineDesc;
        const gate = asInt(g.gate);
        if (d.mode != .voice_sample or d.shared_period == 0 or gate < 0 or @as(usize, @intCast(gate)) + 8 > d.shared_size)
            return error.InvalidMachineDesc;
        d.gated_word_len[d.gated_count] = try copyBuf(d.gated_word[d.gated_count][0..], cstrSlice(g.word));
        d.gated_gate[d.gated_count] = @intCast(gate);
        d.gated_count += 1;
    }
    d.voice_level_sel = @intCast(@max(0, asInt(md.voice_level)));
    // derive-data is an opaque heap pointer (fy `alloc` returns the raw address
    // as a tagged int); >>2 recovers it. 0 = none.
    d.derive_data = @intCast(@as(u64, @bitCast(md.derive_data)) >> 2);
    d.state_size = @intCast(asInt(md.state_size));
    d.params_size = @intCast(asInt(md.params_size));
    if (d.state_size == 0 or d.params_size == 0) return error.InvalidMachineDesc;
    const panel_w: f32 = @floatCast(asF64(md.panel_w));
    if (panel_w > 0) d.panel_w = panel_w;

    var ctl_it = rawPtr(ControlRaw, md.controls);
    while (ctl_it) |ctl| : (ctl_it = rawPtr(ControlRaw, ctl.next)) {
        if (d.control_count >= MAX_CONTROLS) return error.TooManyControls;
        const out = &d.controls[d.control_count];
        out.* = .{};
        out.module_len = try copyText(&out.module, cstrSlice(ctl.module));
        out.label_len = try copyText(&out.label, cstrSlice(ctl.label));
        out.id_len = try copyText(&out.id, cstrSlice(ctl.id));
        out.kind = switch (asInt(ctl.kind)) {
            0 => .direct_f64,
            1 => .switch_sel,
            2 => .int_range,
            else => return error.InvalidMachineDesc,
        };
        out.offset = @intCast(asInt(ctl.offset));
        out.min = asF64(ctl.min);
        out.max = asF64(ctl.max);
        out.default = asF64(ctl.default);
        out.curve = switch (asInt(ctl.curve)) {
            0 => .linear,
            1 => .exp,
            2 => .pow,
            else => return error.InvalidMachineDesc,
        };
        var opt_it = rawPtr(OptionRaw, ctl.options);
        while (opt_it) |opt| : (opt_it = rawPtr(OptionRaw, opt.next)) {
            if (out.option_count >= MAX_OPTS) return error.TooManyOptions;
            const label = cstrSlice(opt.label);
            if (label.len >= MAX_OPT_TEXT) return error.MachineDescStringTooLong;
            @memcpy(out.option_labels[out.option_count][0..label.len], label);
            out.option_labels[out.option_count][label.len] = 0;
            out.option_values[out.option_count] = asF64(opt.value);
            var set_it = rawPtr(SetRaw, opt.sets);
            while (set_it) |st| : (set_it = rawPtr(SetRaw, st.next)) {
                if (d.opt_set_count >= MAX_OPT_SETS) return error.TooManyOptions;
                const os = &d.opt_sets[d.opt_set_count];
                os.* = .{ .ctl = @intCast(d.control_count), .opt = @intCast(out.option_count), .value = asF64(st.value) };
                os.id_len = try copyText(&os.id, cstrSlice(st.id));
                d.opt_set_count += 1;
            }
            out.option_count += 1;
        }
        if (out.kind == .switch_sel and out.option_count == 0) return error.InvalidMachineDesc;
        if (out.kind == .int_range and !(out.max > out.min)) return error.InvalidMachineDesc;
        const widget = asInt(ctl.widget);
        if (widget < 0 or widget >= @typeInfo(Widget).@"enum".field_names.len) return error.InvalidMachineDesc;
        out.widget = @enumFromInt(widget);
        if (!out.widgetFits(out.widget)) return error.InvalidMachineDesc;
        out.span_rows = asInt(ctl.span) != 0;
        d.control_count += 1;
    }

    // every `sets` names a control of this machine
    for (d.opt_sets[0..d.opt_set_count]) |*os| {
        for (d.controls[0..d.control_count]) |*ctl| {
            if (std.mem.eql(u8, ctl.idSlice(), os.idSlice())) break;
        } else return error.InvalidMachineDesc;
    }

    var const_it = rawPtr(ConstRaw, md.consts);
    while (const_it) |cn| : (const_it = rawPtr(ConstRaw, cn.next)) {
        if (d.const_count >= MAX_CONSTS) return error.TooManyConsts;
        d.consts[d.const_count] = .{ .offset = @intCast(asInt(cn.offset)), .value = asF64(cn.value) };
        d.const_count += 1;
    }

    var strip_it = rawPtr(StripRaw, md.strips);
    while (strip_it) |s| : (strip_it = rawPtr(StripRaw, s.next)) {
        if (d.strip_count >= MAX_STRIPS) return error.TooManyStrips;
        const out = &d.strips[d.strip_count];
        out.* = .{};
        out.module_len = try copyText(&out.module, cstrSlice(s.module));
        out.cols = @intCast(@max(1, asInt(s.cols)));
        d.strip_count += 1;
    }

    var disp_it = rawPtr(DisplayRaw, md.displays);
    while (disp_it) |disp| : (disp_it = rawPtr(DisplayRaw, disp.next)) {
        if (d.display_count >= MAX_DISPLAYS) return error.TooManyDisplays;
        const out = &d.displays[d.display_count];
        out.* = .{};
        out.name_len = try copyText(&out.name, cstrSlice(disp.name));
        out.kind = switch (asInt(disp.kind)) {
            0 => .adsr,
            1 => .waveform,
            2 => .meter,
            3 => .response,
            4 => .algo,
            5 => .eg4,
            6 => .zones,
            7 => .segments,
            8 => .dynamics,
            9 => .taps,
            10 => .decay,
            11 => .graphic,
            12 => .wavetable,
            13 => .filter,
            14 => .lfo,
            15 => .env,
            16 => .dock,
            17 => .scope,
            18 => .matrix,
            19 => .chorus,
            20 => .heads,
            21 => .sideband,
            22 => .tuning,
            23 => .rotor,
            24 => .sweep,
            25 => .tape,
            26 => .kit,
            27 => .rc_env,
            28 => .jp_env,
            29 => .cb_env,
            30 => .fm_env,
            31 => .drums,
            32 => .pitch,
            33 => .stereo_scope,
            34 => .amp,
            else => return error.InvalidMachineDesc,
        };
        out.source_len = try copyText(&out.source, cstrSlice(disp.sources));
        if (out.kind == .algo) try readAlgoDisplay(&d, out, disp);
        if (out.kind == .dynamics) {
            const raw = [_]Fy.Value{ disp.off0, disp.off1, disp.off2 };
            for (out.offsets[0..3], raw) |*o, v| {
                const off: usize = @intCast(asInt(v));
                if (off + 8 > d.state_size) return error.InvalidMachineDesc;
                o.* = off;
            }
        }
        switch (out.kind) {
            .wavetable, .filter, .lfo, .env, .sweep => {
                const raw = [_]Fy.Value{ disp.off0, disp.off1 };
                for (out.offsets[0..2], raw) |*o, v| {
                    const off: usize = @intCast(asInt(v));
                    if (off + 8 > d.state_size) return error.InvalidMachineDesc;
                    o.* = off;
                }
                if (out.kind == .wavetable) out.offsets[2] = @intCast(@max(1, asInt(disp.off2)));
            },
            else => {},
        }
        const offset_count: usize = switch (out.kind) {
            .rotor, .rc_env => 4,
            .jp_env => 3,
            .waveform, .segments => if (asInt(disp.off1) > 0) 2 else 0,
            .cb_env, .fm_env => 2,
            .heads, .kit, .pitch, .amp => 1,
            .drums => 7,
            else => 0,
        };
        if (offset_count > 0) {
            const raw = [_]Fy.Value{ disp.off0, disp.off1, disp.off2, disp.off3, disp.off4, disp.off5, disp.off6 };
            for (out.offsets[0..offset_count], raw[0..offset_count]) |*o, v| {
                const off = asInt(v);
                if (off < 0 or @as(usize, @intCast(off)) + 8 > d.state_size) return error.InvalidMachineDesc;
                o.* = @intCast(off);
            }
        }
        if (out.kind == .amp) {
            for ([_]Fy.Value{ disp.off1, disp.off2 }, [_]usize{ 7, 23 }, 1..) |value, count, i| {
                const off = asInt(value);
                if (off < 0 or @as(usize, @intCast(off)) + count * 8 > d.params_size or @mod(off, 8) != 0) return error.InvalidMachineDesc;
                out.offsets[i] = @intCast(off);
            }
        }
        if (out.kind == .graphic) {
            const off: usize = @intCast(asInt(disp.off0));
            if (off + 8 > d.state_size) return error.InvalidMachineDesc;
            out.offsets[0] = off;
        }
        if (out.kind == .meter) {
            const raw = [_]Fy.Value{ disp.off0, disp.off1, disp.off2, disp.off3, disp.off4, disp.off5, disp.off6 };
            for (&out.offsets, raw) |*o, v| {
                const off: usize = @intCast(asInt(v));
                if (off + 8 > d.state_size) return error.InvalidMachineDesc;
                o.* = off;
            }
        }
        d.display_count += 1;
    }

    d.note_pitch = asInt(md.note_pitch) != 0;
    d.stereo = asInt(md.stereo) != 0;
    d.sidechain = asInt(md.sidechain) != 0;
    var nl_it = rawPtr(NoteLabelRaw, md.note_labels);
    while (nl_it) |nl| : (nl_it = rawPtr(NoteLabelRaw, nl.next)) {
        if (d.note_label_count >= MAX_NOTE_LABELS) return error.TooManyNoteLabels;
        const out = &d.note_labels[d.note_label_count];
        out.* = .{};
        out.pitch = @intCast(std.math.clamp(asInt(nl.pitch), 0, 127));
        const text = cstrSlice(nl.label);
        if (text.len > machine.NOTE_LABEL_TEXT) return error.MachineDescStringTooLong;
        @memcpy(out.label[0..text.len], text);
        out.label_len = @intCast(text.len);
        d.note_label_count += 1;
    }

    var buf_it = rawPtr(BufferRaw, md.buffers);
    while (buf_it) |b| : (buf_it = rawPtr(BufferRaw, b.next)) {
        if (d.buffer_count >= MAX_BUFFERS) return error.TooManyBuffers;
        const out = &d.buffers[d.buffer_count];
        out.* = .{};
        out.name_len = try copyText(&out.name, cstrSlice(b.name));
        out.ptr_offset = @intCast(asInt(b.ptr_offset));
        out.len_offset = @intCast(asInt(b.len_offset));
        out.seconds = asF64(b.seconds);
        if (out.seconds <= 0 or out.ptr_offset == out.len_offset) return error.InvalidMachineDesc;
        if (out.ptr_offset + 8 > d.state_size or out.len_offset + 8 > d.state_size) return error.InvalidMachineDesc;
        d.buffer_count += 1;
    }

    const voices = asInt(md.voices);
    if (voices > 0) d.voices = @intCast(voices);
    if (d.voices > 1 and d.mode != .voice_sample) return error.InvalidMachineDesc;

    var asset_it = rawPtr(AssetRaw, md.assets);
    while (asset_it) |as| : (asset_it = rawPtr(AssetRaw, as.next)) {
        if (d.asset_count >= MAX_ASSETS) return error.TooManyAssets;
        const out = &d.assets[d.asset_count];
        out.* = .{};
        out.name_len = try copyText(&out.name, cstrSlice(as.name));
        out.ptr_offset = @intCast(asInt(as.ptr_offset));
        out.len_offset = @intCast(asInt(as.len_offset));
        out.sr_offset = @intCast(asInt(as.sr_offset));
        out.keymap = asInt(as.kind) == 1;
        out.wavetable = asInt(as.kind) == 2;
        out.convolver = asInt(as.kind) == 3;
        if (out.keymap) {
            out.window = @intCast(@max(0, asInt(as.window)));
            out.edits_offset = @intCast(asInt(as.edits_offset));
            if (out.edits_offset + 8 > d.params_size) return error.InvalidMachineDesc;
            if (as.aa_control != 0 and asInt(as.aa_control) != 0) {
                out.aa_control_len = try copyText(&out.aa_control, cstrSlice(as.aa_control));
                out.aa_ratio = asF64(as.aa_ratio);
                out.aa_cap = @intCast(@max(0, asInt(as.aa_cap)));
            }
        }
        const file = cstrSlice(as.file);
        if (file.len == 0 or file.len >= MAX_PATH) return error.InvalidMachineDesc;
        @memcpy(out.file[0..file.len], file);
        out.file_len = file.len;
        if (out.ptr_offset + 8 > d.params_size or out.len_offset + 8 > d.params_size or out.sr_offset + 8 > d.params_size) {
            return error.InvalidMachineDesc;
        }
        d.asset_count += 1;
    }

    var mod_it = rawPtr(ModRaw, md.mods);
    while (mod_it) |m| : (mod_it = rawPtr(ModRaw, m.next)) {
        if (d.mod_count >= MAX_MODS) return error.InvalidMachineDesc;
        const out = &d.mods[d.mod_count];
        out.* = .{};
        out.kind = switch (asInt(m.kind)) {
            0 => .source,
            1 => .dest,
            2 => .fixed,
            else => return error.InvalidMachineDesc,
        };
        out.name_len = try copyText(&out.name, cstrSlice(m.name));
        out.index = @intCast(@max(0, asInt(m.index)));
        if (out.kind == .fixed) {
            out.dst = @intCast(@max(0, asInt(m.offset)));
        } else {
            out.offset = @intCast(@max(0, asInt(m.offset)));
            if (out.offset + 8 > d.state_size) return error.InvalidMachineDesc;
        }
        out.bipolar = asInt(m.flag) != 0;
        if (out.kind != .source) {
            out.control = for (d.controls[0..d.control_count], 0..) |*ctl, i| {
                if (std.mem.eql(u8, ctl.idSlice(), out.nameSlice())) break i;
            } else return error.InvalidMachineDesc;
        }
        d.mod_count += 1;
    }
    if (md.matrix != 0 and asInt(md.matrix) != 0) {
        d.matrix_len = try copyText(&d.matrix, cstrSlice(md.matrix));
        d.matrix_slots = @intCast(@max(0, asInt(md.matrix_slots)));
    }

    d.row_count = try parseRows(&d, rawPtr(RowRaw, md.rows), &d.rows);

    // Pages (tabbed panel): each carries its own row tree. Mixing top-level
    // rows with pages is rejected so the renderer has one source of truth.
    var page_it = rawPtr(PageRaw, md.pages);
    while (page_it) |pg| : (page_it = rawPtr(PageRaw, pg.next)) {
        if (d.page_count >= MAX_PAGES) return error.TooManyPages;
        const out = &d.pages[d.page_count];
        out.* = .{};
        out.name_len = try copyText(&out.name, cstrSlice(pg.name));
        if (out.name_len == 0) return error.InvalidMachineDesc;
        out.row_count = try parseRows(&d, rawPtr(RowRaw, pg.rows), &out.rows);
        d.page_count += 1;
    }
    if (d.page_count > 0 and d.row_count > 0) return error.InvalidMachineDesc;

    return d;
}

/// Walk a RowDesc chain into `out`, resolving each item to a strip or display
/// index. Returns the number of rows written. Shared by the top-level panel
/// and every page.
fn parseRows(d: *const Desc, head: ?*const RowRaw, out: []LayoutRow) !usize {
    var count: usize = 0;
    var row_it = head;
    while (row_it) |row| : (row_it = rawPtr(RowRaw, row.next)) {
        if (count >= out.len) return error.TooManyRows;
        const out_row = &out[count];
        out_row.* = .{};
        out_row.weight = @floatCast(asF64(row.weight));
        var cell_it = rawPtr(CellRaw, row.cells);
        while (cell_it) |cell| : (cell_it = rawPtr(CellRaw, cell.next)) {
            if (out_row.cell_count >= MAX_ROW_CELLS) return error.TooManyCells;
            const out_cell = &out_row.cells[out_row.cell_count];
            out_cell.* = .{};
            out_cell.weight = @floatCast(asF64(cell.weight));
            var item_it = rawPtr(ItemRaw, cell.items);
            while (item_it) |item| : (item_it = rawPtr(ItemRaw, item.next)) {
                if (out_cell.item_count >= MAX_CELL_ITEMS) return error.TooManyItems;
                const name = cstrSlice(item.name);
                var out_item = LayoutItem{ .weight = @floatCast(asF64(item.weight)) };
                if (d.stripIndexByModule(name)) |si| {
                    out_item.index = si;
                } else if (d.displayIndexByName(name)) |di| {
                    out_item.is_display = true;
                    out_item.index = di;
                } else return error.UnknownLayoutItem;
                out_cell.items[out_cell.item_count] = out_item;
                out_cell.item_count += 1;
            }
            out_row.cell_count += 1;
        }
        count += 1;
    }
    return count;
}

const testing = std.testing;

/// The compiled machine the fy_raw_machine tests share (test_hosts).
fn testHost(path: []const u8) !*FyHost {
    const raw = @import("machines/fy_raw_machine.zig");
    return raw.test_hosts.get(path, raw.dsp_versioning);
}

test "descriptor walker reads the FM-86 manifest (8 tabs, 147 controls)" {
    const d = try read(try testHost("machines/fm86/fm86.fy"));

    try testing.expectEqualStrings("FM-7.11", d.nameSlice());
    try testing.expectEqual(Mode.voice_sample, d.mode);
    try testing.expectEqualStrings("k-fm86-voice-sample-dx", d.renderWord());
    try testing.expectEqualStrings("k-fm86-voice-sample", d.renderLiteWord().?); // ENGINE MODERN
    try testing.expectEqualStrings("k-fm86-voice-control", d.controlWord().?);
    try testing.expectEqual(@as(usize, 64), d.control_period);
    try testing.expect(d.prepareWord() == null);
    try testing.expect(d.blockPrepareWord() == null); // note-on and derive do the work
    try testing.expectEqual(@as(usize, 8), d.voices); // polyphonic
    // Routing lives in fy: a derive word + a machine-built data table.
    try testing.expectEqualStrings("fm86-derive", d.deriveWord().?);
    try testing.expect(d.derive_data != 0);
    // The DX7's parameters: 5 global + 6 operators * 21 + LFO 7 + pitch EG 8;
    // VOICE, one page per operator, MOD.
    try testing.expectEqual(@as(usize, 147), d.control_count);
    try testing.expectEqual(@as(usize, 8), d.page_count);
    try testing.expectEqual(@as(usize, 0), d.row_count);
    try testing.expectEqualStrings("VOICE", d.pages[0].nameSlice());
    try testing.expectEqualStrings("OP 6", d.pages[6].nameSlice());
    try testing.expectEqualStrings("MOD", d.pages[7].nameSlice());
    try testing.expectEqual(@as(usize, 0), d.const_count);

    // The ALGO control is an int_range selector over the 32 algorithms; its
    // offset is the Fm86Params.algo field the host's routing hook reads.
    var found_algo = false;
    for (d.controls[0..d.control_count]) |*ctl| {
        if (std.mem.eql(u8, ctl.idSlice(), "algo")) {
            try testing.expectEqual(ParamKind.int_range, ctl.kind);
            try testing.expectEqual(@as(f64, 1), ctl.min);
            try testing.expectEqual(@as(f64, 32), ctl.max);
            try testing.expectEqual(Widget.display, ctl.widgetFor());
            try testing.expect(ctl.offset + 8 <= d.params_size);
            found_algo = true;
        }
    }
    try testing.expect(found_algo);
}

test "descriptor walker reads a tabbed (paged) panel" {
    const d = try read(try testHost("machines/raw_fixtures/pages.fy"));

    try testing.expectEqualStrings("raw-pages", d.nameSlice());
    // Pages replace the top-level rows.
    try testing.expectEqual(@as(usize, 0), d.row_count);
    try testing.expectEqual(@as(usize, 2), d.page_count);
    try testing.expectEqualStrings("PAGE A", d.pages[0].nameSlice());
    try testing.expectEqualStrings("PAGE B", d.pages[1].nameSlice());
    // Each page carries its own one-row layout pointing at its strip.
    try testing.expectEqual(@as(usize, 1), d.pages[0].row_count);
    try testing.expectEqual(@as(usize, 1), d.pages[0].rows[0].cell_count);
    const item_a = d.pages[0].rows[0].cells[0].items[0];
    try testing.expect(!item_a.is_display);
    try testing.expectEqualStrings("AONE", d.strips[item_a.index].moduleSlice());
    const item_b = d.pages[1].rows[0].cells[0].items[0];
    try testing.expectEqualStrings("BTWO", d.strips[item_b.index].moduleSlice());
}

test "descriptor walker reads panel widgets (Ju-Know)" {
    const d = try read(try testHost("machines/juno2/juno2.fy"));

    const Case = struct { id: []const u8, widget: Widget };
    const cases = [_]Case{
        .{ .id = "jn-range", .widget = .vradio }, // declared
        .{ .id = "jn-cutoff", .widget = .fader }, // declared
        .{ .id = "jn-saw", .widget = .button }, // OFF/ON pair
        .{ .id = "jn-vca-mode", .widget = .lever }, // other pair
        .{ .id = "jn-pwmod", .widget = .list }, // declared
    };
    for (cases) |cs| {
        const ctl = for (d.controls[0..d.control_count]) |*ctl| {
            if (std.mem.eql(u8, ctl.idSlice(), cs.id)) break ctl;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(cs.widget, ctl.widgetFor());
    }
    // A centred range draws bipolar.
    for (d.controls[0..d.control_count]) |*ctl| {
        if (std.mem.eql(u8, ctl.idSlice(), "jn-env")) try testing.expect(ctl.bipolar());
    }
}

test "descriptor walker reads the drum2 note map" {
    const d = try read(try testHost("machines/drum2/drum2.fy"));

    try testing.expectEqualStrings("DS-404 Drums", d.nameSlice());
    try testing.expect(d.note_pitch);
    try testing.expectEqual(@as(usize, 6), d.note_label_count);
    try testing.expectEqual(@as(u8, 36), d.note_labels[0].pitch);
    try testing.expectEqualStrings("KICK", d.note_labels[0].labelSlice());
    try testing.expectEqual(@as(u8, 42), d.note_labels[3].pitch);
    try testing.expectEqualStrings("CH", d.note_labels[3].labelSlice());
    try testing.expectEqual(@as(u8, 46), d.note_labels[5].pitch);
    try testing.expectEqualStrings("OH", d.note_labels[5].labelSlice());
    try testing.expectEqual(@as(usize, 39), d.control_count);
    try testing.expectEqual(@as(usize, 7), d.strip_count);
    try testing.expectEqual(@as(usize, 1), d.const_count);
    try testing.expectEqual(@as(usize, 2), d.row_count);
    try testing.expectEqual(DisplayKind.drums, d.displays[0].kind);

    // Snare controls land past the kick params region (offset computed in
    // fy as KickParams.size + SnareParams.field).
    var found = false;
    for (d.controls[0..d.control_count]) |*ctl| {
        if (std.mem.eql(u8, ctl.idSlice(), "snare-tune")) {
            try testing.expectEqual(@as(usize, 128 + 0), ctl.offset);
            found = true;
        }
    }
    try testing.expect(found);
}

test "descriptor walker reads the MS-20 manifest from fy" {
    const d = try read(try testHost("machines/ms20/ms20.fy"));

    try testing.expectEqualStrings("SM-24 Mono", d.nameSlice());
    try testing.expectEqual(Mode.voice_sample, d.mode);
    try testing.expectEqualStrings("k-ms20-voice-sample", d.renderWord());
    try testing.expect(d.prepareWord() == null);
    try testing.expectEqualStrings("ms20-block-prepare", d.blockPrepareWord().?);
    try testing.expectEqual(@as(usize, 928), d.state_size);
    try testing.expectEqual(@as(usize, 824), d.params_size);
    try testing.expectEqual(@as(f32, 940.0), d.panel_w);
    try testing.expectEqual(@as(usize, 47), d.control_count);
    try testing.expectEqual(@as(usize, 14), d.strip_count);
    try testing.expectEqual(@as(usize, 5), d.display_count);
    try testing.expectEqual(DisplayKind.rc_env, d.displays[3].kind);
    try testing.expectEqualStrings("FLT ENV", d.displays[3].sourceSlice());
    try testing.expectEqual(DisplayKind.rc_env, d.displays[4].kind);
    try testing.expectEqualStrings("AMP ENV", d.displays[4].sourceSlice());
    try testing.expectEqual(@as(usize, 0), d.row_count);
    try testing.expectEqual(@as(usize, 2), d.page_count);
    try testing.expectEqualStrings("PANEL", d.pages[0].nameSlice());
    try testing.expectEqualStrings("PATCH", d.pages[1].nameSlice());
    try testing.expectEqual(@as(usize, 0), d.const_count);

    // First control: VCO1 WAVE switch at the introspected vco1-wave offset.
    const c0 = &d.controls[0];
    try testing.expectEqualStrings("VCO1", c0.moduleSlice());
    try testing.expectEqual(ParamKind.switch_sel, c0.kind);
    try testing.expectEqual(@as(usize, 184), c0.offset); // Ms20VoiceParams.vco1-wave
    try testing.expectEqual(@as(usize, 4), c0.option_count);
    try testing.expectApproxEqAbs(@as(f64, 1.0), c0.option_values[1], 1e-12);

    // An exp knob: LPF CUT at the cutoff offset.
    var found = false;
    for (d.controls[0..d.control_count]) |*ctl| {
        if (std.mem.eql(u8, ctl.idSlice(), "cutoff")) {
            try testing.expectEqual(@as(usize, 32), ctl.offset);
            try testing.expectEqual(ParamCurve.exp, ctl.curve);
            try testing.expectApproxEqAbs(@as(f64, 1200.0), ctl.default, 1e-12);
            found = true;
        }
    }
    try testing.expect(found);
}

test "latency! names the params f64 holding a machine's latency (limiter2, sat2)" {
    inline for (.{ "machines/limiter2/limiter2.fy", "machines/sat2/sat2.fy" }) |path| {
        const d = try read(try testHost(path));
        try testing.expect(d.latency_sel > 0);
        try testing.expect(d.latency_sel - 1 + 8 <= d.params_size);
    }
}
