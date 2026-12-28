//! Track: one audio path hosting an instrument and a bounded insert chain.
//! UI prepares and publishes complete chains; audio owns its adopted chain
//! until the next adoption. Volume/mute/solo use independent atomic targets.

const std = @import("std");
const c = @import("c.zig");
const machine = @import("machine.zig");
const clip_mod = @import("clip.zig");
const snap_mod = @import("snapshot.zig");
const groove_mod = @import("groove.zig");
const warp_mod = @import("warp.zig");
const stretch_mod = @import("stretch.zig");
const audio_pool_mod = @import("audio_pool.zig");
const automation = @import("automation.zig");
const recorder_mod = @import("recorder.zig");
const routing = @import("routing.zig");
const handoff = @import("handoff.zig");
const chain_mod = @import("chain.zig");
const arp_mod = @import("arp.zig");
const note_ledger = @import("note_ledger.zig");

pub const MAX_NAME = 32;

pub const Effect = chain_mod.Effect;
pub const MAX_EFFECTS = chain_mod.MAX_EFFECTS;
pub const DRY_LINES = chain_mod.DRY_LINES;
pub const DRY_LEN = chain_mod.DRY_LEN;
pub const DryLine = chain_mod.DryLine;
/// A chain switch while playing: the old chain renders one chunk fading
/// out (`out`, then `out_done` once rendered), the new one one fading in.
pub const Swap = enum { none, out, out_done, in };

/// What role a Track plays in the signal graph (docs/23). Audio tracks
/// have an instrument + clips. A `bus` has neither: its input is the sum of
/// the outputs and sends routed to it (a group or a return, by use). The
/// `master` is the final bus and lives outside the track list.
pub const Kind = enum(u8) { audio, bus, master };

/// A track's stem in an export (docs/27 §Export): whether it's written,
/// where its signal is taken and its channels. Saved with the project.
pub const Freeze = struct {
    /// The rendered audio in the pool, from the song's start.
    source: u32,
    /// The fingerprint of what it was rendered from (`freeze.zig`).
    hash: u64 = 0,
    /// The project changed under it: a refreeze would sound different.
    stale: bool = false,
};

pub const StemPlan = struct {
    /// null: the default rule (a track that plays, not a bus).
    on: ?bool = null,
    /// 0: the export's default; else 1 + export_settings.Signal.
    signal: u8 = 0,
    /// 0: the export's default; else 1 + exporter.Channels.
    channels: u8 = 0,

    pub fn isDefault(p: StemPlan) bool {
        return p.on == null and p.signal == 0 and p.channels == 0;
    }
};

/// A copy of the track's signal into a bus (docs/23 §Model). The target and
/// tap are routing (published through `routing.Routing`); the level is an
/// UI-owned atomic target copied with its routing slot on publication.
pub const Send = struct {
    bus: u8,
    pre: bool = false,
    /// Linear gain 0..2 (1 = 0 dB), bit-cast for atomic.
    level_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 1.0))),

    pub fn level(self: *const Send) f32 {
        return @bitCast(self.level_bits.load(.monotonic));
    }

    pub fn setLevel(self: *Send, v: f32) void {
        self.level_bits.store(@bitCast(std.math.clamp(v, 0.0, 2.0)), .monotonic);
    }
};

pub const Track = struct {
    name_buf: [MAX_NAME]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .audio,
    /// Where the post-fader signal goes: a bus's track index, or
    /// routing.NONE for the master (docs/23).
    output: u8 = routing.NONE,
    sends: [routing.MAX_SENDS]Send = undefined,
    send_count: u8 = 0,
    color: c.rl.Color,
    machine: machine.Machine,
    /// The chain's publication, retirement and audio copy (chain.zig).
    chain: *chain_mod.State,
    /// The note slot ahead of the instrument (docs/45); `present` says
    /// whether the track has it.
    note_fx: *arp_mod.Arp,
    /// Audio only: the clip notes sounding, with the ids they started with
    /// (note_ledger.zig).
    notes_on: *note_ledger.Ledger,

    /// Registry index for persistence. Null means the silent placeholder.
    machine_idx: ?u8 = null,
    /// Editable insert chain: UI-owned, at most MAX_EFFECTS. Audio reads
    /// a separate adopted chain, so UI allocation/reordering cannot race it.
    effects: std.ArrayList(Effect) = .empty,
    /// Audio thread: samples the instrument has been silent with no note
    /// near, saturating (docs/04 §Idle skipping).
    inst_quiet: u32 = 0,

    /// Clip list — UI-thread-owned. Audio thread reads via snapshot only.
    clips: std.ArrayList(clip_mod.Clip) = .empty,

    /// Track automation lanes (docs/22) — UI-thread-owned, published to the
    /// audio thread through the snapshot.
    lanes: std.ArrayList(automation.Lane) = .empty,
    /// Arrangement: lanes shown under the track row.
    lanes_shown: bool = false,
    /// A group's members are hidden in the arrangement and mixer (UI only).
    folded: bool = false,
    /// In the arrangement's header multi-selection (UI only; it counts
    /// while the selected track is in it, ui/arrangement.zig inSet).
    multi_sel: bool = false,
    /// While a bounce renders (docs/27 §What plays): publish only the
    /// selected clips. Transient, UI-owned.
    play_selected: bool = false,
    /// With play_selected: muted selected clips play too (a re-bounce of
    /// muted originals).
    play_muted: bool = false,
    /// While it freezes again: its machines play, not its frozen audio.
    /// Transient, UI-owned.
    play_live: bool = false,
    /// Export (docs/27 §Export): this track's stem.
    stem: StemPlan = .{},
    /// Its groove, AMOUNT and SHIFT (docs/28 §Groove), applied as the
    /// notes publish.
    groove: groove_mod.TrackGroove = .{},
    /// Its own meter and tempo ratio (docs/28 §Polymeter and polytempo).
    time: snap_mod.TrackTime = .{},
    /// Frozen (docs/28 §Freeze): the audio that plays instead of its
    /// instrument, audio clips and inserts.
    freeze: ?Freeze = null,
    /// The audio thread's view: no instrument or insert latency.
    frozen: std.atomic.Value(bool) = .init(false),
    /// Its stretchers (docs/29 §On the audio thread), made when a warped
    /// clip first needs them, freed with the track.
    stretch: ?*stretch_mod.Bank = null,
    /// Audio-thread-owned per-lane segment cursors (automation.evalCursor).
    auto_cursors: [snap_mod.MAX_LANES_PER_TRACK]u32 = @splat(0),
    /// Manual overrides of automated volume/pan (docs/22 §Manual changes):
    /// 0 none, 1 held (touch), 2 sticky until the transport starts.
    vol_override: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    pan_override: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// UI thread: the header's volume/pan slider is held this frame
    /// (automation recording reads and clears these).
    touch_vol: bool = false,
    touch_pan: bool = false,

    /// Three explicitly owned snapshots. Only the consumer adopts; UI
    /// never writes the slot held by a render worker.
    snap: [3]*snap_mod.TrackSnapshot,
    snap_slots: handoff.Slots = .{},
    /// Producer only. Published payloads are immutable until the producer
    /// reclaims them. The last one cannot be the current writer slot.
    last_published: ?*const snap_mod.TrackSnapshot = null,
    published_with_context: bool = false,

    /// 0..1 linear gain, bit-cast for atomic.
    volume_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 0.8))),
    /// -1 (hard left) .. +1 (hard right), 0 center. Bit-cast for atomic.
    pan_bits: std.atomic.Value(u32) = std.atomic.Value(u32).init(@bitCast(@as(f32, 0.0))),
    mute: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    solo: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Record-arm. UI-owned; the recorder records into the armed audio
    /// track. Not persisted (a transient performance state).
    armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// A take recorded here becomes notes when it stops (docs/30 §Audio
    /// to notes: hum to notes). UI-only, not persisted, like `armed`.
    rec_notes: bool = false,
    /// What a take records from: an input channel or pair (docs/19
    /// `input`). Saved with the project; the default is input 1, mono.
    rec_input: recorder_mod.Input = .{},
    /// The MIDI source (by its device name) this track plays and records
    /// whatever is selected (docs/44 §Sources); empty = only while
    /// selected, as before. Saved as `midi_in`.
    midi_source_buf: [48]u8 = undefined,
    midi_source_len: u8 = 0,
    /// The pitches live MIDI from `midi_source` holds in the engine now.
    /// UI-owned, not saved.
    midi_live: u128 = 0,
    /// The recording pass's take for `midi_source` (a slot of main's
    /// source takes). UI-owned, not saved; it moves with the track.
    midi_take: ?u8 = null,
    /// Audio thread: the keys the editors and live input hold on this
    /// track (engine `drainHeld`). Kept here so they move with the track
    /// when tracks are deleted, moved or inserted.
    keys_held: [2]u64 = .{ 0, 0 },
    /// Master only: the subsonic filter [engine.Subsonic] on the master's
    /// input. UI-owned, read by the audio thread; saved with the project.
    subsonic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Meter levels written by engine, read by UI. Peak per channel,
    /// decaying toward zero each UI frame.
    /// Blocks this track's signal went NaN/inf and was silenced, its
    /// machines reset (engine `contain`). Audio counts, UI reads.
    faults: std.atomic.Value(u32) = .init(0),
    /// Audio only: the track was skipped (muted, soloed out, disabled)
    /// and must reset and chase when it renders again.
    audio_parked: bool = false,
    /// Audio only: the instrument rendered last chunk (a switch fades over
    /// one chunk), and it was switched off long enough to miss note-offs.
    audio_inst_on: bool = true,
    audio_inst_parked: bool = false,
    /// Audio only: a new instrument came in this chunk; chase.
    audio_inst_new: bool = false,
    /// Audio only: a chain switch in progress (adoptMachines).
    swap: Swap = .none,
    meter_l: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    meter_r: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// Instrument enable. When false the engine skips the instrument
    /// render and feeds silence into the effect chain. UI-owned, read by
    /// the audio thread — a plain atomic flip, no chain mutation.
    enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    /// Bumped by the engine on any block that dispatches a note-on to the
    /// instrument. The UI reads the sequence to drive the note-activity
    /// LED — no timestamps on the audio thread.
    note_pulse: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// The pitches sounding now (see `noteSounding`).
    sounding: [2]std.atomic.Value(u64) = .{ std.atomic.Value(u64).init(0), std.atomic.Value(u64).init(0) },

    pub fn init(alloc: std.mem.Allocator, track_name: []const u8, color: c.rl.Color, mach: machine.Machine) !Track {
        const s0 = try alloc.create(snap_mod.TrackSnapshot);
        errdefer alloc.destroy(s0);
        const s1 = try alloc.create(snap_mod.TrackSnapshot);
        errdefer alloc.destroy(s1);
        const s2 = try alloc.create(snap_mod.TrackSnapshot);
        errdefer alloc.destroy(s2);
        const chain = try chain_mod.State.create(alloc, mach);
        errdefer chain.destroy(alloc);
        const note_fx = try alloc.create(arp_mod.Arp);
        errdefer alloc.destroy(note_fx);
        note_fx.* = .{};
        const notes_on = try alloc.create(note_ledger.Ledger);
        notes_on.* = .{};
        s0.* = .{};
        s1.* = .{};
        s2.* = .{};

        var t = Track{
            .color = color,
            .machine = mach,
            .chain = chain,
            .note_fx = note_fx,
            .notes_on = notes_on,
            .snap = .{ s0, s1, s2 },
        };
        const n = @min(track_name.len, MAX_NAME);
        @memcpy(t.name_buf[0..n], track_name[0..n]);
        t.name_len = @intCast(n);
        return t;
    }

    // Scratch for `grooved` (UI thread only: publishing).
    var groove_brk: [snap_mod.MAX_WARP_POINTS_PER_TRACK]f64 = undefined;
    var groove_out: [snap_mod.MAX_WARP_POINTS_PER_TRACK]warp_mod.Marker = undefined;

    /// A warped clip's markers with the track's groove composed in: at
    /// every groove step and every marker (the breakpoints of both maps,
    /// which are linear between them), the source second its written beat
    /// reads, on the content beat its played beat falls on. The markers as
    /// they are when no groove plays or it doesn't fit.
    fn grooved(clip: *const clip_mod.Clip, tg: groove_mod.TrackGroove, rate: f64, wm: []const warp_mod.Marker) []const warp_mod.Marker {
        const cx = groove_mod.active orelse return wm;
        if (!groove_mod.anyFor(cx, tg)) return wm;
        const map = warp_mod.Map.init(wm);
        const o = clip.audio.offset_beats;
        const start = clip.start_beat;
        const lo = start - groove_mod.MAX_MOVE_BEATS;
        const hi = start + clip.length_beats / rate + groove_mod.MAX_MOVE_BEATS;
        const cap = groove_brk.len;
        var n: usize = 0;
        var b = lo;
        while (b < hi) {
            if (groove_mod.resolve(cx, tg, b)) |g| {
                const a = groove_mod.anchorsAt(g, b, cx.meter, groove_brk[n..]);
                for (groove_brk[n..][0..a.n]) |w| if (w >= lo and w <= hi) {
                    groove_brk[n] = w;
                    n += 1;
                };
                b = a.next;
            } else b = @floor(b) + 1;
            if (n + 64 >= cap) return wm;
        }
        for (wm) |mk| {
            const w = start + (mk.beat - o) / rate;
            if (w <= lo or w >= hi) continue;
            if (n == cap) return wm;
            groove_brk[n] = w;
            n += 1;
        }
        groove_brk[n] = lo;
        groove_brk[n + 1] = hi;
        n += 2;
        std.mem.sort(f64, groove_brk[0..n], {}, std.sort.asc(f64));
        var m: usize = 0;
        for (groove_brk[0..n]) |w| {
            const p = if (groove_mod.resolve(cx, tg, w)) |g| groove_mod.warp(g, tg.amount, w, cx.meter) else w;
            const mk = warp_mod.Marker{ .sec = map.secAt((w - start) * rate + o), .beat = (p - start) * rate + o };
            if (m > 0 and (mk.beat <= groove_out[m - 1].beat + 1e-9 or mk.sec <= groove_out[m - 1].sec + 1e-12)) continue;
            groove_out[m] = mk;
            m += 1;
        }
        return if (m >= 2) groove_out[0..m] else wm;
    }

    pub fn deinit(self: *Track, alloc: std.mem.Allocator) void {
        if (self.machine.deinit) |deinit_fn| {
            deinit_fn(self.machine.state, alloc);
        }
        for (self.effects.items) |*fx| {
            if (fx.mach.deinit) |deinit_fn| deinit_fn(fx.mach.state, alloc);
            if (fx.shared_io) |io| alloc.destroy(io);
        }
        self.effects.deinit(alloc);
        for (self.clips.items) |*clip| clip.deinit(alloc);
        self.clips.deinit(alloc);
        for (self.lanes.items) |*lane| lane.deinit(alloc);
        self.lanes.deinit(alloc);
        for (self.snap) |s| alloc.destroy(s);
        self.chain.destroy(alloc);
        alloc.destroy(self.note_fx);
        alloc.destroy(self.notes_on);
        if (self.stretch) |b| {
            b.deinit();
            std.heap.page_allocator.destroy(b);
        }
    }

    pub fn collectMachines(self: *Track, alloc: std.mem.Allocator) void {
        self.chain.collect(alloc);
    }

    pub fn publishMachines(self: *Track) void {
        self.chain.publish(self.machine, self.effects.items);
    }

    /// Audio only, before latency calculation or any render worker runs.
    /// `fade`: playing, so a change of instrument or inserts fades the old
    /// chain out over one chunk and the new one in over the next (docs/07
    /// §Declicking). The old machines stay unacknowledged, so alive, until
    /// the switch. A bypass alone crossfades in the chain (Effect.wet).
    pub fn adoptMachines(self: *Track, fade: bool) void {
        switch (self.swap) {
            // The old chain's last chunk is still to render; stopped, it
            // never will: switch now.
            .out => if (fade) return else {
                self.applyChain();
                self.swap = .none;
                return;
            },
            .out_done => {
                self.applyChain();
                self.swap = if (fade) .in else .none;
                return;
            },
            .in => if (!fade) {
                self.swap = .none;
            },
            .none => {},
        }
        if (!self.chain.adopt()) return;
        if (fade and self.chain.changes()) {
            self.swap = .out;
            return;
        }
        self.applyChain();
    }

    fn applyChain(self: *Track) void {
        if (self.chain.apply()) {
            self.inst_quiet = 0;
            self.clearSounding();
            // A new instrument hears none of the notes already held.
            self.audio_inst_new = true;
        }
    }

    pub fn audioEffects(self: *Track) []Effect {
        return self.chain.audioEffects();
    }
    pub fn audioEffectBypassed(self: *const Track, i: usize) bool {
        return self.chain.audio_effects[i].bypass.load(.monotonic);
    }

    pub fn replaceMachine(self: *Track, alloc: std.mem.Allocator, mach: machine.Machine) !void {
        try self.chain.replaceInstrument(alloc, &self.machine, self.effects.items, mach);
    }

    pub fn addEffect(self: *Track, alloc: std.mem.Allocator, mach: machine.Machine, idx: u8) !void {
        try self.chain.addEffect(alloc, self.machine, &self.effects, mach, idx);
    }

    pub fn effectByUid(self: *const Track, uid: u16) ?*Effect {
        for (self.effects.items) |*fx| if (fx.uid == uid) return fx;
        return null;
    }

    /// The lane driving `target`, if the track has one.
    pub fn findLane(self: *Track, target: automation.Target) ?*automation.Lane {
        for (self.lanes.items) |*l| if (l.target.eql(target)) return l;
        return null;
    }

    /// The lane driving `target`, created empty if missing.
    pub fn laneFor(self: *Track, alloc: std.mem.Allocator, target: automation.Target, stepped: bool) !*automation.Lane {
        if (self.findLane(target)) |l| return l;
        try self.lanes.append(alloc, .{ .target = target, .stepped = stepped });
        return &self.lanes.items[self.lanes.items.len - 1];
    }

    pub fn removeLane(self: *Track, alloc: std.mem.Allocator, i: usize) void {
        if (i >= self.lanes.items.len) return;
        self.lanes.items[i].deinit(alloc);
        _ = self.lanes.orderedRemove(i);
    }

    /// The machine a control target lives on, if it still exists.
    pub fn targetMachine(self: *const Track, target: automation.Target) ?*const machine.Machine {
        const m: *const machine.Machine = switch (target.kind) {
            .volume, .pan => return null,
            .inst => &self.machine,
            .fx => if (self.effectByUid(target.fx_uid)) |fx| &fx.mach else return null,
        };
        return m.inner(target.path);
    }

    /// UI edits the chain; audio keeps the previous version until adoption.
    pub fn removeEffect(self: *Track, alloc: std.mem.Allocator, i: usize) !void {
        try self.chain.removeEffect(alloc, self.machine, &self.effects, i);
    }

    pub fn moveEffect(self: *Track, from: usize, to: usize) void {
        self.chain.moveEffect(self.machine, &self.effects, from, to);
    }

    pub fn replaceEffect(self: *Track, alloc: std.mem.Allocator, i: usize, mach: machine.Machine, idx: u8) !void {
        try self.chain.replaceEffect(alloc, self.machine, self.effects.items, i, mach, idx);
    }

    pub fn isBus(self: *const Track) bool {
        return self.kind == .bus;
    }

    /// The MIDI source this track listens to, or "" for only while selected.
    pub fn midiSource(self: *const Track) []const u8 {
        return self.midi_source_buf[0..self.midi_source_len];
    }

    /// Listen to the source named `src` ("" for only while selected); a
    /// longer name is cut to the buffer, as CoreMIDI's are.
    pub fn setMidiSource(self: *Track, src: []const u8) void {
        const n = @min(src.len, self.midi_source_buf.len);
        @memcpy(self.midi_source_buf[0..n], src[0..n]);
        self.midi_source_len = @intCast(n);
    }

    pub fn sendSlots(self: *Track) []Send {
        return self.sends[0..self.send_count];
    }

    /// Add a send to `bus`. Routing edit: republish the engine's routing.
    pub fn addSend(self: *Track, bus: u8, pre: bool, level: f32) error{TooManySends}!void {
        if (self.send_count >= routing.MAX_SENDS) return error.TooManySends;
        self.sends[self.send_count] = .{ .bus = bus, .pre = pre };
        self.sends[self.send_count].setLevel(level);
        self.send_count += 1;
    }

    pub fn removeSend(self: *Track, i: usize) void {
        if (i >= self.send_count) return;
        var k = i;
        while (k + 1 < self.send_count) : (k += 1) {
            self.sends[k].bus = self.sends[k + 1].bus;
            self.sends[k].pre = self.sends[k + 1].pre;
            self.sends[k].setLevel(self.sends[k + 1].level());
        }
        self.send_count -= 1;
    }

    /// The send slot into `bus`, if any.
    pub fn sendTo(self: *Track, bus: u8) ?*Send {
        for (self.sendSlots()) |*s| if (s.bus == bus) return s;
        return null;
    }

    /// Track `gone` was deleted and every track above it moved down one:
    /// drop this track's output, sends and keys into it and renumber the
    /// rest. An output into it falls back to the master.
    pub fn forgetTrack(self: *Track, gone: u8) void {
        if (self.output == gone) self.output = routing.NONE else if (self.output != routing.NONE and self.output > gone) self.output -= 1;
        var i: usize = 0;
        while (i < self.send_count) {
            const b = self.sends[i].bus;
            if (b == gone) {
                self.removeSend(i);
                continue;
            }
            if (b > gone) self.sends[i].bus = b - 1;
            i += 1;
        }
        for (self.effects.items) |*fx| {
            if (fx.key == gone) fx.key = routing.NONE else if (fx.key != routing.NONE and fx.key > gone) fx.key -= 1;
        }
    }

    /// The tracks were renumbered, old index i to `map[i]`: renumber this
    /// track's output, sends and keys.
    pub fn remapTracks(self: *Track, map: *const [routing.MAX_TRACKS]u8) void {
        if (self.output != routing.NONE) self.output = map[self.output];
        for (self.sendSlots()) |*snd| snd.bus = map[snd.bus];
        for (self.effects.items) |*fx| {
            if (fx.key != routing.NONE) fx.key = map[fx.key];
        }
    }

    /// A track is being inserted at `pos` and every track from there on
    /// moves up one: renumber this track's output, sends and keys.
    pub fn makeRoomAt(self: *Track, pos: u8) void {
        if (self.output != routing.NONE and self.output >= pos) self.output += 1;
        for (self.sendSlots()) |*snd| {
            if (snd.bus >= pos) snd.bus += 1;
        }
        for (self.effects.items) |*fx| {
            if (fx.key != routing.NONE and fx.key >= pos) fx.key += 1;
        }
    }

    /// This track as the routing graph sees it.
    pub fn routingNode(self: *const Track) routing.Node {
        var nd = routing.Node{ .is_bus = self.isBus(), .output = self.output };
        for (self.sends[0..self.send_count]) |s| {
            nd.sends[nd.send_count] = .{ .bus = s.bus, .pre = s.pre, .level = s.level() };
            nd.send_count += 1;
        }
        for (self.effects.items) |fx| {
            if (fx.key == routing.NONE or nd.key_count >= routing.MAX_KEYS) continue;
            nd.keys[nd.key_count] = .{ .fx_uid = fx.uid, .src = fx.key };
            nd.key_count += 1;
        }
        return nd;
    }

    pub fn isArmed(self: *const Track) bool {
        return self.armed.load(.monotonic);
    }

    pub fn setArmed(self: *Track, on: bool) void {
        self.armed.store(on, .monotonic);
    }

    pub fn toggleArmed(self: *Track) void {
        self.armed.store(!self.armed.load(.monotonic), .monotonic);
    }

    pub fn isEnabled(self: *const Track) bool {
        return self.enabled.load(.monotonic);
    }

    pub fn setEnabled(self: *Track, on: bool) void {
        self.enabled.store(on, .monotonic);
    }

    pub fn toggleEnabled(self: *Track) void {
        self.enabled.store(!self.enabled.load(.monotonic), .monotonic);
    }

    pub fn effectCount(self: *const Track) usize {
        return self.effects.items.len;
    }

    pub fn effectBypassed(self: *const Track, i: usize) bool {
        if (i >= self.effects.items.len) return false;
        return self.effects.items[i].bypass.load(.monotonic);
    }

    pub fn setEffectBypassed(self: *Track, i: usize, bypass: bool) void {
        if (i >= self.effects.items.len) return;
        self.effects.items[i].bypass.store(bypass, .monotonic);
        self.publishMachines();
    }

    pub fn toggleEffectBypass(self: *Track, i: usize) void {
        self.setEffectBypassed(i, !self.effectBypassed(i));
    }

    /// Audio thread: signal that a note-on hit the instrument this block.
    /// Which pitches sound on this track right now: the audio thread sets
    /// them from the note events it plays, the UI lights the keys
    /// (docs/31 §Note editing).
    pub fn noteSounding(self: *Track, events: []const machine.NoteEvent) void {
        if (events.len == 0) return;
        var bits = [2]u64{ self.sounding[0].load(.monotonic), self.sounding[1].load(.monotonic) };
        for (events) |ev| {
            if (ev.pitch < 0 or ev.pitch > 127) continue;
            const pi: u7 = @intFromFloat(@round(ev.pitch));
            const bit = @as(u64, 1) << @intCast(pi % 64);
            switch (ev.kind) {
                .note_on => bits[pi / 64] |= bit,
                .note_off => bits[pi / 64] &= ~bit,
                else => {},
            }
        }
        self.sounding[0].store(bits[0], .monotonic);
        self.sounding[1].store(bits[1], .monotonic);
    }

    /// Light exactly the pitches in `bits` (keys held through a stop).
    pub fn setSounding(self: *Track, bits: [2]u64) void {
        self.sounding[0].store(bits[0], .monotonic);
        self.sounding[1].store(bits[1], .monotonic);
    }

    pub fn clearSounding(self: *Track) void {
        self.sounding[0].store(0, .monotonic);
        self.sounding[1].store(0, .monotonic);
    }

    /// The pitches sounding, for the UI.
    pub fn sounding128(self: *const Track) u128 {
        return @as(u128, self.sounding[1].load(.monotonic)) << 64 | self.sounding[0].load(.monotonic);
    }

    pub fn pulseNote(self: *Track) void {
        _ = self.note_pulse.fetchAdd(1, .release);
    }

    pub fn noteSeq(self: *const Track) u32 {
        return self.note_pulse.load(.acquire);
    }

    pub fn addClip(self: *Track, alloc: std.mem.Allocator, clip: clip_mod.Clip) !void {
        try self.clips.append(alloc, clip);
    }

    pub fn name(self: *const Track) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn setName(self: *Track, track_name: []const u8) void {
        @memset(&self.name_buf, 0);
        const n = @min(track_name.len, MAX_NAME);
        @memcpy(self.name_buf[0..n], track_name[0..n]);
        self.name_len = @intCast(n);
    }

    pub fn volume(self: *const Track) f32 {
        return @bitCast(self.volume_bits.load(.monotonic));
    }

    pub fn setVolume(self: *Track, v: f32) void {
        const clamped = std.math.clamp(v, 0.0, 1.25);
        self.volume_bits.store(@bitCast(clamped), .monotonic);
    }

    pub fn pan(self: *const Track) f32 {
        return @bitCast(self.pan_bits.load(.monotonic));
    }

    pub fn setPan(self: *Track, p: f32) void {
        const clamped = std.math.clamp(p, -1.0, 1.0);
        self.pan_bits.store(@bitCast(clamped), .monotonic);
    }

    /// Equal-power pan gains (gl, gr) for the current pan position. Center
    /// (0) is −3 dB on each side; hard left/right is unity on one side, zero
    /// on the other.
    pub fn panGains(self: *const Track) struct { l: f32, r: f32 } {
        const angle = (self.pan() + 1.0) * (std.math.pi / 4.0); // 0..π/2
        return .{ .l = @cos(angle), .r = @sin(angle) };
    }

    /// Balance law for the master bus: unity at centre, turning one side
    /// down linearly. (The equal-power pan law above is -3 dB at centre,
    /// right for placing a mono source, wrong for a stereo master.)
    pub fn balanceGains(self: *const Track) struct { l: f32, r: f32 } {
        const p = self.pan();
        return .{ .l = @min(1.0, 1.0 - p), .r = @min(1.0, 1.0 + p) };
    }

    pub fn setMeter(self: *Track, l: f32, r: f32) void {
        self.meter_l.store(@bitCast(l), .monotonic);
        self.meter_r.store(@bitCast(r), .monotonic);
    }

    pub fn meter(self: *const Track) struct { l: f32, r: f32 } {
        return .{
            .l = @bitCast(self.meter_l.load(.monotonic)),
            .r = @bitCast(self.meter_r.load(.monotonic)),
        };
    }

    /// The track's stretchers, made the first time a clip needs one.
    fn ensureBank(self: *Track, dst: *snap_mod.TrackSnapshot) void {
        if (self.stretch != null) return;
        if (std.heap.page_allocator.create(stretch_mod.Bank)) |b| {
            // Touch every page here: the FFT scratch is `undefined`, and a
            // fresh page first written on the audio thread is a zero-fill fault.
            @memset(std.mem.asBytes(b), 0);
            b.* = .{};
            self.stretch = b;
            dst.stretch = b;
        } else |_| {}
    }

    /// Called by the UI thread once per frame (after all mutations) to
    /// publish changed playback data for the audio thread. Intermediate
    /// versions coalesce; the audio-owned slot is never overwritten.
    pub fn publishSnapshot(self: *Track, pool: *const audio_pool_mod.AudioPool) void {
        self.collectMachines(pool.alloc);
        self.publishMachines();
        const dst = self.snap[self.snap_slots.writer];

        dst.frozen = null;
        if (!self.play_live) if (self.freeze) |f| if (pool.get(f.source)) |src| if (src.sample.data.len > 0) {
            dst.frozen = .{
                .data = src.sample.data.ptr,
                .data_r = if (src.sample.isStereo()) src.sample.right.ptr else null,
                .len = @intCast(src.sample.data.len),
                .step = src.sample.sample_rate / 48_000.0,
            };
        };
        dst.time = self.time;
        const time_rate = self.time.rate();
        dst.clip_count = 0;
        dst.note_count = 0;
        dst.audio_clip_count = 0;
        dst.expr_point_count = 0;
        dst.warp_point_count = 0;
        dst.tune_edit_count = 0;
        dst.stretch = self.stretch;
        self.publishLanes(dst);
        // Changes to the groove pool, section picks, tempo or meter may
        // change every played note without an edit to the clips.
        const straight = if (groove_mod.active) |cx|
            self.groove.shift_ms == 0 and self.groove.amount > 0 and !groove_mod.anyFor(cx, self.groove)
        else
            true;
        if (straight and self.published_with_context == (groove_mod.active != null)) if (self.last_published) |prev| {
            std.debug.assert(prev != dst);
            if (self.matchesNotes(prev, dst)) return;
        };

        for (self.clips.items) |*clip| {
            if (!self.plays(clip)) continue;
            if (clip.isAudio()) {
                if (dst.audio_clip_count >= snap_mod.MAX_AUDIO_CLIPS_PER_TRACK) {
                    std.debug.assert(false); // bump MAX_AUDIO_CLIPS_PER_TRACK
                    continue;
                }
                var snap = snap_mod.AudioClipSnap{
                    // Audio moves only by SHIFT (no stretching onto a groove).
                    .start_beat = clip.start_beat + if (groove_mod.active) |cx| groove_mod.shiftBeats(cx, self.groove, clip.start_beat) else 0,
                    .length_beats = clip.length_beats,
                    .gain = clip.audio.gain,
                    .reversed = clip.audio.reversed,
                };
                if (pool.get(clip.audio.source)) |src| {
                    const rate = src.sample.sample_rate;
                    snap.data = src.sample.data.ptr;
                    if (src.sample.isStereo()) snap.data_r = src.sample.right.ptr;
                    snap.len = @intCast(src.sample.data.len);
                    snap.source_rate = rate;
                    snap.start_sample = clip.audio.start_sec * rate;
                    snap.dur_samples = clip.audio.dur_sec * rate;
                    snap.fade_in_samples = clip.audio.fade_in_sec * rate;
                    snap.fade_out_samples = clip.audio.fade_out_sec * rate;
                    if (clip.audio.level.on) if (src.tuning()) |tn| {
                        snap.levels = tn.levels;
                        snap.level = clip.audio.level;
                    };
                    // Tuned (docs/30 §Tune): its grains need a stretcher.
                    if (clip.audio.tune.on and !clip.audio.reversed) if (src.tuning()) |tn| if (tn.midi.len > 0) {
                        snap.tuning = tn;
                        const edits = clip.tune_edits.items;
                        const count = @min(edits.len, dst.tune_edits.len - dst.tune_edit_count);
                        snap.edit_start = dst.tune_edit_count;
                        snap.edit_count = @intCast(count);
                        @memcpy(dst.tune_edits[snap.edit_start..][0..count], edits[0..count]);
                        dst.tune_edit_count += snap.edit_count;
                        snap.tune = clip.audio.tune;
                        snap.uid = clip.uid;
                        self.ensureBank(dst);
                    };
                }
                // Warped (docs/29): its markers ride along; a clip whose map
                // doesn't fit or isn't valid plays as a window.
                const wm0 = clip.warp_markers.items;
                // On a groove (docs/29 §Audio on the time axis): the groove's
                // map composed with the markers, as markers.
                const wm = if (clip.audio.warp and warp_mod.valid(wm0)) grooved(clip, self.groove, time_rate, wm0) else wm0;
                if (clip.audio.warp and warp_mod.valid(wm) and dst.warp_point_count + wm.len <= snap_mod.MAX_WARP_POINTS_PER_TRACK) {
                    snap.warped = true;
                    snap.mode = clip.audio.mode;
                    snap.offset_beats = clip.audio.offset_beats;
                    snap.rate = time_rate;
                    snap.warp_start = dst.warp_point_count;
                    snap.warp_count = @intCast(wm.len);
                    snap.preserve = clip.audio.preserve;
                    snap.gap = clip.audio.gap;
                    snap.decay = @as(f32, @floatFromInt(@min(clip.audio.decay, 100))) / 100;
                    snap.pitch = clip.audio.pitch();
                    snap.uid = clip.uid;
                    snap.grain_ms = clip.audio.grain_ms;
                    snap.smear_size = clip.audio.smear_size;
                    if (warp_mod.stretches(clip.audio.mode)) self.ensureBank(dst);
                    if (clip.audio.mode == .smear) if (self.stretch) |b| b.needSmear();
                    if (pool.get(clip.audio.source)) |src| if (src.onsets()) |on| {
                        snap.onsets = on.ptr;
                        snap.onset_count = @intCast(on.len);
                    };
                    @memcpy(dst.warp_points[dst.warp_point_count..][0..wm.len], wm);
                    dst.warp_point_count += @intCast(wm.len);
                }
                dst.audio_clips[dst.audio_clip_count] = snap;
                dst.audio_clip_count += 1;
                continue;
            }
            if (dst.clip_count >= snap_mod.MAX_CLIPS_PER_TRACK) {
                std.debug.assert(false); // bump MAX_CLIPS_PER_TRACK
                break;
            }
            const notes_start = dst.note_count;
            var notes_added: u32 = 0;
            for (clip.notes()) |note| {
                if (dst.note_count >= snap_mod.MAX_NOTES_PER_TRACK) {
                    std.debug.assert(false); // bump MAX_NOTES_PER_TRACK
                    break;
                }
                dst.notes[dst.note_count] = .{
                    .start_beat = note.start_beat,
                    .length_beats = note.length_beats,
                    .pitch = note.pitch,
                    .velocity = note.velocity,
                    .chance = note.chance,
                    .chance_link = note.chance_link,
                };
                // A tempo ratio: the clip's content, in the track's beats from
                // its start, plays at p/q (docs/28 §Polymeter and polytempo).
                if (time_rate != 1) {
                    dst.notes[dst.note_count].start_beat = note.start_beat / time_rate;
                    dst.notes[dst.note_count].length_beats = note.length_beats / time_rate;
                }
                // Then where the groove puts it (it may land a little before
                // the clip; the engine looks that far).
                if (groove_mod.active) |cx| {
                    const ns0 = dst.notes[dst.note_count];
                    const on = clip.start_beat + ns0.start_beat;
                    const p = groove_mod.play(cx, self.groove, on, on + ns0.length_beats, note.pitch, note.velocity);
                    const ns = &dst.notes[dst.note_count];
                    ns.start_beat = p.on - clip.start_beat;
                    ns.length_beats = p.off - p.on;
                    ns.velocity = p.velocity;
                }
                const expr_from = dst.expr_point_count;
                if (note.bend_n > 0 and dst.expr_point_count + note.bend_n <= snap_mod.MAX_EXPR_POINTS_PER_TRACK) {
                    dst.notes[dst.note_count].expr_start = dst.expr_point_count;
                    dst.notes[dst.note_count].expr_count = note.bend_n;
                    @memcpy(dst.expr_points[dst.expr_point_count..][0..note.bend_n], note.bendPoints());
                    dst.expr_point_count += note.bend_n;
                }
                var dim_total: u32 = 0;
                for (note.dims) |cv| dim_total += cv.n;
                if (dim_total > 0 and dst.expr_point_count + dim_total <= snap_mod.MAX_EXPR_POINTS_PER_TRACK) {
                    const ns = &dst.notes[dst.note_count];
                    ns.dim_start = dst.expr_point_count;
                    for (&note.dims, 0..) |*cv, d| {
                        ns.dim_count[d] = cv.n;
                        @memcpy(dst.expr_points[dst.expr_point_count..][0..cv.n], cv.points());
                        dst.expr_point_count += cv.n;
                    }
                }
                if (time_rate != 1) for (dst.expr_points[expr_from..dst.expr_point_count]) |*pt| {
                    pt.beat /= time_rate;
                };
                dst.note_count += 1;
                notes_added += 1;
            }
            dst.clips[dst.clip_count] = .{
                .start_beat = clip.start_beat,
                .length_beats = clip.length_beats,
                .notes_start = notes_start,
                .notes_count = notes_added,
                .revision = clip.note_revision,
            };
            dst.clip_count += 1;
        }

        self.last_published = if (straight) dst else null;
        self.published_with_context = groove_mod.active != null;
        self.snap_slots.publish();
    }

    /// Compare playable clip headers and note revisions, never the note
    /// arrays. Mixed audio tracks still need fresh analysis/asset pointers.
    /// Lanes are already resolved in next, including rack control indices.
    fn matchesNotes(self: *const Track, prev: *const snap_mod.TrackSnapshot, next: *const snap_mod.TrackSnapshot) bool {
        if (prev.audio_clip_count != 0 or prev.frozen != null or next.frozen != null or
            prev.stretch != next.stretch or !prev.time.eql(next.time) or next.time.rate() != 1) return false;
        if (prev.lane_count != next.lane_count or prev.auto_point_count != next.auto_point_count) return false;
        for (prev.lanes[0..prev.lane_count], next.lanes[0..next.lane_count]) |a, b| {
            if (!std.meta.eql(a, b)) return false;
        }
        if (!samePoints(prev.auto_points[0..prev.auto_point_count], next.auto_points[0..next.auto_point_count])) return false;

        var ci: usize = 0;
        for (self.clips.items) |*clip| {
            if (!self.plays(clip)) continue;
            if (clip.isAudio() or ci >= prev.clip_count) return false;
            const header = prev.clips[ci];
            ci += 1;
            if (header.start_beat != clip.start_beat or header.length_beats != clip.length_beats or
                header.notes_count != clip.notes().len) return false;
            if (header.revision != clip.note_revision) return false;
        }
        return ci == prev.clip_count;
    }

    fn samePoints(a: []const automation.Point, b: []const automation.Point) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (x.beat != y.beat or x.value != y.value or x.shape != y.shape or x.tension != y.tension) return false;
        }
        return true;
    }

    /// Whether `clip` reaches the audio thread: not muted, and selected
    /// while a bounce renders.
    fn plays(self: *const Track, clip: *const clip_mod.Clip) bool {
        if (!self.play_selected) return !clip.muted;
        return clip.selected and (!clip.muted or self.play_muted);
    }

    /// Resolve lanes to (slot, control index) and copy their points: track
    /// lanes, then clip lanes ordered by clip start, so the audio thread's
    /// "last lane that applies wins" is the precedence of docs/22. Lanes
    /// that are empty or whose control no longer exists are left out.
    fn publishLanes(self: *const Track, dst: *snap_mod.TrackSnapshot) void {
        dst.lane_count = 0;
        dst.auto_point_count = 0;
        for (self.lanes.items) |*lane| self.publishLane(dst, lane, null);
        // Note clips holding lanes, by start (stable: equal starts keep
        // their list order).
        var order: [snap_mod.MAX_CLIPS_PER_TRACK]u16 = undefined;
        var n: usize = 0;
        for (self.clips.items, 0..) |*clip, ci| {
            if (clip.isAudio() or !self.plays(clip) or clip.lanes.items.len == 0 or n >= order.len) continue;
            order[n] = @intCast(ci);
            n += 1;
        }
        std.sort.insertion(u16, order[0..n], self, struct {
            fn lt(t: *const Track, a: u16, b: u16) bool {
                return t.clips.items[a].start_beat < t.clips.items[b].start_beat;
            }
        }.lt);
        for (order[0..n]) |ci| {
            const clip = &self.clips.items[ci];
            for (clip.lanes.items) |*lane| self.publishLane(dst, lane, clip);
        }
    }

    fn publishLane(self: *const Track, dst: *snap_mod.TrackSnapshot, lane: *const automation.Lane, clip: ?*const clip_mod.Clip) void {
        const pts = lane.points.items;
        if (pts.len == 0) return;
        if (dst.lane_count >= snap_mod.MAX_LANES_PER_TRACK) return;
        if (dst.auto_point_count + pts.len > snap_mod.MAX_AUTO_POINTS_PER_TRACK) return;
        var ls = snap_mod.LaneSnap{
            .kind = lane.target.kind,
            .fx_uid = lane.target.fx_uid,
            .path = lane.target.path,
            .points_start = dst.auto_point_count,
            .points_count = @intCast(pts.len),
        };
        if (clip) |cl| {
            ls.clip_start = cl.start_beat;
            ls.clip_len = cl.length_beats;
            ls.rate = self.time.rate();
        }
        if (self.targetMachine(lane.target)) |m| {
            const ci = m.controlIndex(lane.target.param()) orelse return;
            ls.control = @intCast(ci);
        } else if (lane.target.kind == .inst or lane.target.kind == .fx) return;
        @memcpy(dst.auto_points[dst.auto_point_count..][0..pts.len], pts);
        dst.auto_point_count += @intCast(pts.len);
        dst.lanes[dst.lane_count] = ls;
        dst.lane_count += 1;
    }

    /// The automated value (knob space) of `target` at song beat `beat`,
    /// by the audio thread's precedence: a clip lane while its clip plays
    /// (the later-starting clip on overlap), else the track lane. Null
    /// when no lane speaks there.
    pub fn autoValue(self: *Track, target: automation.Target, beat: f64) ?f32 {
        var best: ?f32 = null;
        var best_start: f64 = -std.math.inf(f64);
        for (self.clips.items) |*clip| {
            if (clip.isAudio() or clip.lanes.items.len == 0) continue;
            if (beat < clip.start_beat or beat >= clip.endBeat()) continue;
            if (clip.start_beat < best_start) continue;
            const l = clip.findLane(target) orelse continue;
            const v = l.value(beat - clip.start_beat) orelse continue;
            best = v;
            best_start = clip.start_beat;
        }
        if (best) |v| return v;
        if (self.findLane(target)) |l| return l.value(beat);
        return null;
    }

    /// Whether any lane (track or clip) with points drives `target`.
    pub fn isAutomated(self: *Track, target: automation.Target) bool {
        if (self.findLane(target)) |l| if (l.points.items.len > 0) return true;
        for (self.clips.items) |*clip| {
            if (clip.findLane(target)) |l| if (l.points.items.len > 0) return true;
        }
        return false;
    }

    /// Volume in effect at `beat` for the UI (the audio thread ramps the
    /// same lane per block): the lane unless overridden, else the fader.
    pub fn volumeAt(self: *Track, beat: f64) f32 {
        if (self.vol_override.load(.monotonic) == 0) {
            if (self.autoValue(automation.Target.volume(), beat)) |k| return k * 1.25;
        }
        return self.volume();
    }

    pub fn panAt(self: *Track, beat: f64) f32 {
        if (self.pan_override.load(.monotonic) == 0) {
            if (self.autoValue(automation.Target.pan(), beat)) |k| return k * 2 - 1;
        }
        return self.pan();
    }

    /// Read-only view of the consumer-owned snapshot; this does not adopt.
    /// The rendering thread adopts before workers start and holds the slot
    /// until all readers finish the chunk. Workers never adopt independently.
    pub fn audioSnapshot(self: *const Track) *const snap_mod.TrackSnapshot {
        return self.snap[self.snap_slots.reader];
    }

    /// Rendering thread only: adopt after all readers of the previous
    /// version have finished. UI must never call this during rendering.
    pub fn currentSnapshot(self: *Track) *const snap_mod.TrackSnapshot {
        if (self.snap_slots.adopt()) self.frozen.store(self.snap[self.snap_slots.reader].frozen != null, .release);
        return self.audioSnapshot();
    }
};

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "publishSnapshot round-trip" {
    const alloc = testing.allocator;
    const machine_mod = @import("machine.zig");
    var t = try Track.init(alloc, "test", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, machine_mod.Machine{
        .name = "test",
        .state = undefined,
        .render = struct {
            fn f(_: *anyopaque, _: *const machine_mod.MachineCtx, _: []f32, _: []f32) void {}
        }.f,
        .draw_panel = struct {
            fn f(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/geom.zig").Rect) void {}
        }.f,
        .reset = struct {
            fn f(_: *anyopaque) void {}
        }.f,
    });
    defer t.deinit(alloc);

    var clip = clip_mod.Clip.init("A", 2.0, 4.0);
    try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 0.5, .length_beats = 1.0, .velocity = 80 });
    try t.addClip(alloc, clip);
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    t.publishSnapshot(&pool);

    const s = t.currentSnapshot();
    try testing.expectEqual(@as(u32, 1), s.clip_count);
    try testing.expectEqual(@as(f64, 2.0), s.clips[0].start_beat);
    try testing.expectEqual(@as(f64, 4.0), s.clips[0].length_beats);
    try testing.expectEqual(@as(u32, 1), s.clips[0].notes_count);
    try testing.expectEqual(@as(u32, 1), s.note_count);
    try testing.expectEqual(@as(u8, 60), s.notes[0].pitch);
    try testing.expectEqual(@as(u8, 80), s.notes[0].velocity);
    try testing.expectApproxEqAbs(@as(f64, 0.5), s.notes[0].start_beat, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 1.0), s.notes[0].length_beats, 1e-12);
}

pub fn testMachine() machine.Machine {
    return machine.Machine{
        .name = "fx",
        .state = undefined,
        .render = struct {
            fn f(_: *anyopaque, _: *const machine.MachineCtx, _: []f32, _: []f32) void {}
        }.f,
        .draw_panel = struct {
            fn f(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/geom.zig").Rect) void {}
        }.f,
        .reset = struct {
            fn f(_: *anyopaque) void {}
        }.f,
    };
}

test "a muted clip publishes nothing: no notes, no audio, no lanes" {
    const alloc = testing.allocator;
    var t = try Track.init(alloc, "test", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, testMachine());
    defer t.deinit(alloc);

    var clip = clip_mod.Clip.init("A", 0, 4.0);
    try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 0, .length_beats = 1.0, .velocity = 80 });
    clip.muted = true;
    try t.addClip(alloc, clip);
    var live = clip_mod.Clip.init("B", 4.0, 4.0);
    try live.addNote(alloc, .{ .pitch = 62, .start_beat = 0, .length_beats = 1.0, .velocity = 80 });
    try t.addClip(alloc, live);
    var aclip = clip_mod.Clip.initAudio("C", 0, 4.0, 0);
    aclip.muted = true;
    try t.addClip(alloc, aclip);
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    t.publishSnapshot(&pool);

    const s = t.currentSnapshot();
    try testing.expectEqual(@as(u32, 1), s.clip_count);
    try testing.expectEqual(@as(f64, 4.0), s.clips[0].start_beat);
    try testing.expectEqual(@as(u32, 1), s.note_count);
    try testing.expectEqual(@as(u8, 62), s.notes[0].pitch);
    try testing.expectEqual(@as(u32, 0), s.audio_clip_count);
}

test "forgetTrack drops references to the deleted track and renumbers the rest" {
    const machine_mod = @import("machine.zig");
    var t = try Track.init(std.testing.allocator, "T", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, machine_mod.Machine{
        .name = "test",
        .state = undefined,
        .render = struct {
            fn f(_: *anyopaque, _: *const machine_mod.MachineCtx, _: []f32, _: []f32) void {}
        }.f,
        .draw_panel = struct {
            fn f(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/geom.zig").Rect) void {}
        }.f,
        .reset = struct {
            fn f(_: *anyopaque) void {}
        }.f,
    });
    defer t.deinit(std.testing.allocator);
    t.output = 3;
    try t.addSend(2, false, 0.5);
    try t.addSend(4, true, 0.25);
    try t.addSend(1, false, 1.0);
    t.forgetTrack(2);
    try std.testing.expectEqual(@as(u8, 2), t.output);
    try std.testing.expectEqual(@as(u8, 2), t.send_count);
    try std.testing.expectEqual(@as(u8, 3), t.sends[0].bus);
    try std.testing.expect(t.sends[0].pre);
    try std.testing.expectEqual(@as(f32, 0.25), t.sends[0].level());
    try std.testing.expectEqual(@as(u8, 1), t.sends[1].bus);
    t.forgetTrack(2);
    try std.testing.expectEqual(routing.NONE, t.output);
    t.makeRoomAt(2); // sends are 2, 1 after the second forget
    try std.testing.expectEqual(routing.NONE, t.output);
    try std.testing.expectEqual(@as(u8, 3), t.sends[0].bus);
    try std.testing.expectEqual(@as(u8, 1), t.sends[1].bus);
}

test "removeEffect shifts chain and bypass travels with the slot" {
    const alloc = testing.allocator;
    var t = try Track.init(alloc, "t", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, testMachine());
    defer t.deinit(alloc);

    // Build an unbounded chain past the old fixed 16-slot cap.
    var i: u8 = 0;
    while (i < 20) : (i += 1) try t.addEffect(alloc, testMachine(), i);
    try testing.expectEqual(@as(usize, 20), t.effectCount());

    // Bypass a few effects, including one past the old 16-bit mask range.
    t.toggleEffectBypass(0);
    t.toggleEffectBypass(5);
    t.toggleEffectBypass(18);
    try testing.expect(t.effectBypassed(0));
    try testing.expect(t.effectBypassed(5));
    try testing.expect(t.effectBypassed(18));

    // Removing the last effect is fine; nothing shifts into the freed slot.
    try t.removeEffect(alloc, 19);
    try testing.expectEqual(@as(usize, 19), t.effectCount());
    try testing.expect(t.effectBypassed(18));

    // Removing a middle effect shifts higher bypass flags down by one.
    try t.removeEffect(alloc, 0); // bypass at 5 moves to index 4
    try testing.expect(!t.effectBypassed(0));
    try testing.expect(t.effectBypassed(4));
    try testing.expectEqual(@as(usize, 18), t.effectCount());

    // Out-of-range removal is a no-op.
    const before = t.effectCount();
    try t.removeEffect(alloc, 999);
    try testing.expectEqual(before, t.effectCount());
}

test "moveEffect reorders and bypass follows the moved slot" {
    const alloc = testing.allocator;
    var t = try Track.init(alloc, "t", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, testMachine());
    defer t.deinit(alloc);

    var i: u8 = 0;
    while (i < 4) : (i += 1) try t.addEffect(alloc, testMachine(), i);
    t.toggleEffectBypass(0); // bypass the head effect

    // Move the bypassed head to the tail; its bypass flag travels with it.
    t.moveEffect(0, 3);
    try testing.expectEqual(@as(?u8, 1), t.effects.items[0].idx);
    try testing.expectEqual(@as(?u8, 0), t.effects.items[3].idx);
    try testing.expect(!t.effectBypassed(0));
    try testing.expect(t.effectBypassed(3));
}

test "clip lanes override the track lane while their clip plays, later start wins" {
    const alloc = testing.allocator;
    var t = try Track.init(alloc, "t", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, testMachine());
    defer t.deinit(alloc);
    const vol = automation.Target.volume();
    const tl = try t.laneFor(alloc, vol, false);
    _ = try tl.insert(alloc, .{ .beat = 0, .value = 0.1 });

    // Clip A [4, 12) holds 0.5; clip B [8, 16) ramps 0.2 → 0.6 over its span.
    var a = clip_mod.Clip.init("A", 4, 8);
    _ = try (try a.laneFor(alloc, vol, false)).insert(alloc, .{ .beat = 0, .value = 0.5 });
    var b = clip_mod.Clip.init("B", 8, 8);
    const bl = try b.laneFor(alloc, vol, false);
    _ = try bl.insert(alloc, .{ .beat = 0, .value = 0.2 });
    _ = try bl.insert(alloc, .{ .beat = 8, .value = 0.6 });
    // Listed B first: precedence goes by start, not list order.
    try t.addClip(alloc, b);
    try t.addClip(alloc, a);

    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    t.publishSnapshot(&pool);
    const snap = t.currentSnapshot();
    try testing.expectEqual(@as(u32, 3), snap.lane_count);

    const cases = [_]struct { beat: f64, want: f32 }{
        .{ .beat = 2, .want = 0.1 }, // track lane
        .{ .beat = 6, .want = 0.5 }, // clip A
        .{ .beat = 10, .want = 0.3 }, // B started later: it wins
        .{ .beat = 14, .want = 0.5 },
        .{ .beat = 20, .want = 0.1 }, // back to the track
    };
    for (cases) |cs| {
        const audio_v = snap.faderValue(.volume, cs.beat, &t.auto_cursors).?;
        try testing.expectApproxEqAbs(cs.want, audio_v, 1e-6);
        try testing.expectApproxEqAbs(cs.want, t.autoValue(vol, cs.beat).?, 1e-6);
    }
    try testing.expect(t.isAutomated(automation.Target.pan()) == false);
}

test "splitting a clip's lanes keeps both halves playing the same curve" {
    const alloc = testing.allocator;
    var left = clip_mod.Clip.init("A", 0, 8);
    defer left.deinit(alloc);
    const l = try left.laneFor(alloc, automation.Target.volume(), false);
    _ = try l.insert(alloc, .{ .beat = 0, .value = 0 });
    _ = try l.insert(alloc, .{ .beat = 8, .value = 0.8 });
    var right = clip_mod.Clip.init("A", 3, 5);
    defer right.deinit(alloc);
    try left.splitLanes(alloc, &right, 3);
    const lv = left.lanes.items[0].value(2.5).?;
    try testing.expectApproxEqAbs(@as(f32, 0.25), lv, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), left.lanes.items[0].value(3).?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.3), right.lanes.items[0].value(0).?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), right.lanes.items[0].value(2).?, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.8), right.lanes.items[0].value(5).?, 1e-6);
}

test "handoff: repeated UI snapshots cannot recycle an active track block" {
    const T = struct {
        fn render(_: *anyopaque, _: *const machine.MachineCtx, l: []f32, rr: []f32) void {
            @memset(l, 0);
            @memset(rr, 0);
        }
        fn reset(_: *anyopaque) void {}
        fn panel(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/core.zig").Rect) void {}
    };
    var dummy: u8 = 0;
    var t = try Track.init(std.testing.allocator, "hold", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .{ .name = "silence", .state = &dummy, .render = T.render, .reset = T.reset, .draw_panel = T.panel });
    defer t.deinit(std.testing.allocator);
    var pool = audio_pool_mod.AudioPool.init(std.testing.allocator);
    defer pool.deinit();
    t.publishSnapshot(&pool);
    const held = t.currentSnapshot();
    for (0..100) |i| {
        // Exercise actual exchanges even when unchanged notes are reused.
        t.time.num = if (i % 2 == 0) 3 else 4;
        t.publishSnapshot(&pool);
    }
    try testing.expectEqual(@as(usize, 0), held.note_count);
    try testing.expectEqual(@as(usize, 0), held.clip_count);
    try testing.expect(held != t.snap[t.snap_slots.writer]);
}

test "realtime: instrument and effect retirement happens only after audio adoption" {
    const M = struct {
        count: usize = 0,
        fn render(_: *anyopaque, _: *const machine.MachineCtx, l: []f32, rr: []f32) void {
            @memset(l, 0.1);
            @memset(rr, 0.1);
        }
        fn reset(_: *anyopaque) void {}
        fn panel(_: *anyopaque, _: *@import("ui/core.zig").Ui, _: @import("ui/core.zig").Rect) void {}
        fn destroy(st: *anyopaque, _: std.mem.Allocator) void {
            const x: *@This() = @ptrCast(@alignCast(st));
            x.count += 1;
        }
        fn interface(x: *@This()) machine.Machine {
            return .{ .name = "test", .state = x, .render = render, .reset = reset, .draw_panel = panel, .deinit = destroy };
        }
    };
    const a = std.testing.allocator;
    var old = M{};
    var new = M{};
    var fx = M{};
    var t = try Track.init(a, "versions", .{ .r = 0, .g = 0, .b = 0, .a = 255 }, old.interface());
    defer t.deinit(a);
    try t.addEffect(a, fx.interface(), 0);
    t.adoptMachines(false);
    const io = t.audioEffects()[0].shared_io.?;
    try t.replaceMachine(a, new.interface());
    try t.removeEffect(a, 0);
    t.collectMachines(a);
    try std.testing.expectEqual(@as(usize, 0), old.count);
    try std.testing.expectEqual(@as(usize, 0), fx.count);
    try std.testing.expect(@intFromPtr(t.chain.audio_machine.state) == @intFromPtr(&old));
    t.audioEffects()[0].setIo(.{ 0.2, 0.3 }, .{ 0.4, 0.5 });
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 0.2))), io[0].load(.monotonic));
    t.adoptMachines(false);
    try std.testing.expect(@intFromPtr(t.chain.audio_machine.state) == @intFromPtr(&new));
    try std.testing.expectEqual(@as(usize, 0), t.chain.audio_effect_count);
    t.collectMachines(a);
    try std.testing.expectEqual(@as(usize, 1), old.count);
    try std.testing.expectEqual(@as(usize, 1), fx.count);
}

test "realtime: track handles keep project load stack usage bounded" {
    // Project load and main both keep 32 handles in stack arrays. Large
    // handoff payloads must stay in their stable UI-allocated storage.
    try std.testing.expect(@sizeOf(Track) <= 16 * 1024);
}

test "snapshot reuse: unchanged pending and adopted notes, in-place expression edits and undo" {
    const alloc = testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    var t = try Track.init(alloc, "notes", .{ .r = 0, .g = 0, .b = 0 }, testMachine());
    defer t.deinit(alloc);
    try t.addClip(alloc, clip_mod.Clip.init("A", 0, 4));
    const clip = &t.clips.items[0];
    try clip.addNote(alloc, .{ .pitch = 60, .start_beat = 0, .length_beats = 1 });
    const n = &clip.editNotes()[0];
    try testing.expect(n.addBend(.{ .beat = 0, .value = 0.5 }));
    try testing.expect(n.dim(.slide).add(.{ .beat = 0, .value = 0.6 }, 0, 1));
    t.publishSnapshot(&pool);
    const writer = t.snap_slots.writer;
    clip.selected = true;
    t.publishSnapshot(&pool);
    try testing.expectEqual(writer, t.snap_slots.writer);
    const held = t.currentSnapshot();
    t.publishSnapshot(&pool);
    try testing.expect(!t.snap_slots.pending());

    clip.editNotes()[0].bend[0].value = 1;
    t.publishSnapshot(&pool);
    try testing.expect(t.snap_slots.pending());
    clip.editNotes()[0].bend[0].value = 0.5;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f32, 0.5), held.expr_points[0].value);
    const undo = t.currentSnapshot();
    try testing.expect(undo != held);
    try testing.expectEqual(@as(f32, 0.5), undo.expr_points[0].value);
    clip.editNotes()[0].dim(.slide).pts[0].value = 0.8;
    t.publishSnapshot(&pool);
    const s = t.currentSnapshot();
    try testing.expectEqual(@as(f32, 0.8), s.notes[0].dimPoints(s, 1)[0].value);
    clip.editNotes()[0].velocity = 57;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u8, 57), t.currentSnapshot().notes[0].velocity);
    clip.muted = true;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 0), t.currentSnapshot().clip_count);
}

test "snapshot reuse: resolved automation and clip timing stay live" {
    const alloc = testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    var t = try Track.init(alloc, "lane", .{ .r = 0, .g = 0, .b = 0 }, testMachine());
    defer t.deinit(alloc);
    try t.addClip(alloc, clip_mod.Clip.init("C", 32, 4));
    const clip = &t.clips.items[0];
    const lane = try clip.laneFor(alloc, automation.Target.volume(), false);
    _ = try lane.insert(alloc, .{ .beat = 0, .value = 0.25 });
    t.publishSnapshot(&pool);
    _ = t.currentSnapshot();
    t.publishSnapshot(&pool);
    try testing.expect(!t.snap_slots.pending());
    lane.points.items[0].value = 0.9;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f32, 0.9), t.currentSnapshot().auto_points[0].value);
    clip.start_beat = 48;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f64, 48), t.currentSnapshot().lanes[0].clip_start);
    clip.removeLane(alloc, 0);
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 0), t.currentSnapshot().lane_count);
}

test "snapshot reuse: straight timing, section swing and track ratio" {
    const alloc = testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    var t = try Track.init(alloc, "groove", .{ .r = 0, .g = 0, .b = 0 }, testMachine());
    defer t.deinit(alloc);
    var grooves = groove_mod.Pool.init();
    var marks: @import("markers.zig").Markers = .{};
    _ = marks.addSection(0, "A");
    var cx = groove_mod.Context{ .pool = &grooves, .markers = &marks };
    const saved = groove_mod.active;
    groove_mod.active = &cx;
    defer groove_mod.active = saved;
    try t.addClip(alloc, clip_mod.Clip.init("A", 64, 4));
    try t.clips.items[0].addNote(alloc, .{ .pitch = 60, .start_beat = 0.25, .length_beats = 0.001 });
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f64, 1.0 / 64.0), t.currentSnapshot().notes[0].length_beats);
    t.publishSnapshot(&pool);
    try testing.expect(!t.snap_slots.pending());
    marks.sections[0].groove = groove_mod.PICK_POOL + 1;
    t.publishSnapshot(&pool);
    try testing.expectApproxEqAbs(@as(f64, 0.29), t.currentSnapshot().notes[0].start_beat, 1e-6);
    marks.sections[0].groove = groove_mod.PICK_NONE;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f64, 0.25), t.currentSnapshot().notes[0].start_beat);
    t.time.p = 2;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f64, 0.125), t.currentSnapshot().notes[0].start_beat);
}

test "snapshot reuse: audio and selected-only bounce changes reach the engine" {
    const alloc = testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    var t = try Track.init(alloc, "mixed", .{ .r = 0, .g = 0, .b = 0 }, testMachine());
    defer t.deinit(alloc);
    try t.addClip(alloc, clip_mod.Clip.init("A", 0, 4));
    try t.addClip(alloc, clip_mod.Clip.initAudio("B", 4, 4, 0));
    t.play_selected = true;
    t.clips.items[0].selected = true;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 1), t.currentSnapshot().clip_count);
    t.clips.items[0].selected = false;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 0), t.currentSnapshot().clip_count);
    t.play_selected = false;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 1), t.currentSnapshot().audio_clip_count);
    t.clips.items[1].audio.gain = 0.375;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(f32, 0.375), t.currentSnapshot().audio_clips[0].gain);
}

test "snapshot reuse: a replacement clip with the same uid and size can have different notes" {
    const alloc = testing.allocator;
    var pool = audio_pool_mod.AudioPool.init(alloc);
    defer pool.deinit();
    var t = try Track.init(alloc, "copies", .{ .r = 0, .g = 0, .b = 0 }, testMachine());
    defer t.deinit(alloc);
    try t.addClip(alloc, clip_mod.Clip.init("A", 0, 4));
    const a = &t.clips.items[0];
    try a.addNote(alloc, .{ .pitch = 60, .start_beat = 0, .length_beats = 1 });
    var b = try a.clone(alloc);
    defer b.deinit(alloc);
    b.uid = a.uid;
    a.editNotes()[0].pitch = 64;
    b.editNotes()[0].pitch = 67;
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u8, 64), t.currentSnapshot().notes[0].pitch);
    std.mem.swap(clip_mod.Clip, a, &b);
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u8, 67), t.currentSnapshot().notes[0].pitch);
    a.truncateNotes(0);
    t.publishSnapshot(&pool);
    try testing.expectEqual(@as(u32, 0), t.currentSnapshot().note_count);
}
