//! miniaudio device wrapper. f32 stereo interleaved at 48 kHz, 256-frame
//! target block. The data callback dispatches to a Zig render function
//! with a user context pointer. No allocation on the audio thread.

const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const c = @import("c.zig");
const handoff = @import("handoff.zig");

pub const SAMPLE_RATE: u32 = 48_000;
pub const CHANNELS: u32 = 2;
pub const BLOCK_FRAMES: u32 = 256;

/// Audio-thread render callback. `out` is interleaved stereo L R L R…,
/// length = frames * 2. Called from the miniaudio thread.
pub const RenderFn = *const fn (ctx: *anyopaque, out: [*]f32, frames: u32) void;

/// Audio-thread capture callback. `in` is `frames` f32 input frames of
/// `channels` interleaved channels, the device's own count (null when the
/// device has no capture half). `backlog` is how many frames, from the
/// first of these on, were already waiting between the input and output
/// callbacks: what the input is late by on top of the hardware's
/// latency (Audio.inputLatencyFrames). Called before render, so the
/// transport still reads the block-start position. Must not allocate.
pub const CaptureFn = *const fn (ctx: *anyopaque, in: ?[*]const f32, frames: u32, channels: u32, backlog: u32) void;

/// Input channels the capture side opens at most (an interface's first 32).
pub const MAX_INPUT_CHANNELS = 32;

/// One enumerated capture device — opaque id (passed back to select it) plus
/// a display name, copied out of context-owned memory immediately.
pub const MA_NAME_CAP = 255;
pub const MAX_INPUT_DEVICES = 32;
pub const InputDevice = struct {
    id: c.ma.ma_device_id,
    name: [MA_NAME_CAP:0]u8 = @splat(0),
};

const AudioObjectPropertyAddress = extern struct { selector: u32, scope: u32, element: u32 };
extern "c" fn AudioObjectGetPropertyData(id: u32, addr: *const AudioObjectPropertyAddress, qual_size: u32, qual: ?*const anyopaque, size: *u32, data: *anyopaque) i32;
const PropertyListener = *const fn (id: u32, n: u32, addrs: [*]const AudioObjectPropertyAddress, ctx: ?*anyopaque) callconv(.c) i32;
extern "c" fn AudioObjectAddPropertyListener(id: u32, addr: *const AudioObjectPropertyAddress, proc: PropertyListener, ctx: ?*anyopaque) i32;
extern "c" fn AudioObjectRemovePropertyListener(id: u32, addr: *const AudioObjectPropertyAddress, proc: PropertyListener, ctx: ?*anyopaque) i32;
const SYSTEM_OBJECT: u32 = 1;

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

const REOPEN_FRAMES = 60;

/// The buffer sizes offered, frames at 48 kHz.
pub const BLOCK_CHOICES = [_]u32{ 64, 128, 256, 512, 1024 };

/// The length of a `frames` block at the engine's rate, before a device
/// says what it really runs (Audio.periodNs).
pub fn blockPeriodNs(frames: u32) u64 {
    return @as(u64, frames) * std.time.ns_per_s / SAMPLE_RATE;
}

const Callbacks = struct {
    render_ctx: ?*anyopaque = null,
    render_fn: ?RenderFn = null,
    capture_ctx: ?*anyopaque = null,
    capture_fn: ?CaptureFn = null,
    generation: u64 = 0,
};

pub const Audio = struct {
    device: c.ma.ma_device,
    context: c.ma.ma_context = undefined,
    has_context: bool = false,
    initialized: bool = false,
    /// True when the device opened in duplex mode (capture is available).
    capture_available: bool = false,
    /// Whether the mic is wanted (a track is armed or a take is recording).
    /// The device is playback-only otherwise: opening the mic switches
    /// Bluetooth headsets (AirPods) into their call profile, whose narrow
    /// band and noise suppression wreck the output.
    want_capture: bool = false,
    /// Explicit capture device chosen by the user (else system default).
    capture_id: c.ma.ma_device_id = undefined,
    has_capture_id: bool = false,
    /// Bumped each time a device starts: its I/O workgroup is new.
    device_gen: u32 = 0,
    /// UI frames until a failed open is tried again.
    reopen_wait: u32 = 0,
    /// The buffer asked of the device (settings.json buffer_frames, or
    /// $SLAB_AUDIO_BLOCK_FRAMES over it).
    block_frames: u32 = BLOCK_FRAMES,
    /// Hardware latency each way at the engine's rate (device + safety
    /// offset + stream + buffer), read from the HAL at open. UI thread.
    in_latency: u32 = 0,
    out_latency: u32 = 0,
    /// Set by CoreAudio's notification threads: a device died, coreaudiod
    /// restarted, a rate changed under us, or miniaudio rerouted. The UI
    /// loop reopens the device (takeDeviceEvent).
    device_event: std.atomic.Value(bool) = .init(false),
    /// The device objects the listeners are on (0: none).
    listen_out: u32 = 0,
    listen_in: u32 = 0,
    callbacks_ui: Callbacks = .{},
    callbacks: handoff.Latest(Callbacks) = .init(.{}),
    callback_ack: std.atomic.Value(u64) = .init(0),
    timebase: @import("platform.zig").Timebase = .{ .numer = 1, .denom = 1 },
    /// DSP load: render time over the callback's budget, smoothed, in
    /// permille (the UI's CPU readout); `load_peak` holds the worst since
    /// the UI last took it.
    load: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    load_peak: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    load_avg: f32 = 0,

    fn noteLoad(self: *Audio, ticks: u64, frames: u32) void {
        noteLoadImpl(self, ticks, frames);
    }

    /// UI thread: the smoothed load and the peak since the last call, 0..1+.
    pub fn takeLoad(self: *Audio) struct { avg: f32, peak: f32 } {
        return .{
            .avg = @as(f32, @floatFromInt(self.load.load(.monotonic))) / 1000,
            .peak = @as(f32, @floatFromInt(self.load_peak.swap(0, .monotonic))) / 1000,
        };
    }

    pub fn init(self: *Audio, block_frames: u32) !void {
        self.* = .{ .device = undefined, .block_frames = requestedBlockFrames(block_frames) };
        self.timebase = @import("platform.zig").timebase();
        // A persistent context backs both device init and enumeration.
        const silent = @import("builtin").os.tag == .windows and std.c.getenv("SLAB_NULL_AUDIO") != null;
        const backend: c.ma.ma_backend = c.ma.ma_backend_null;
        if (c.ma.ma_context_init(if (silent) &backend else null, @intFromBool(silent), null, &self.context) != c.ma.MA_SUCCESS)
            return error.AudioInitFailed;
        self.has_context = true;
        errdefer {
            _ = c.ma.ma_context_uninit(&self.context);
            self.has_context = false;
        }
        if (!mac and !silent and self.context.backend == c.ma.ma_backend_null) return error.NoAudioBackend;
        std.log.info("audio backend: {s}", .{c.ma.ma_get_backend_name(self.context.backend)});
        try self.openDevice();
    }

    /// Open (or re-open) the device: duplex (playback + mono capture from the
    /// `capture_id` selection) when capture is wanted, else playback-only.
    /// Assumes no device is initialized. A duplex device that won't open
    /// falls back to playback-only so the app runs.
    fn openDevice(self: *Audio) !void {
        self.capture_available = false;
        if (!self.want_capture) return self.openPlayback();

        var duplex = c.ma.ma_device_config_init(c.ma.ma_device_type_duplex);
        duplex.playback.format = c.ma.ma_format_f32;
        duplex.playback.channels = CHANNELS;
        duplex.capture.format = c.ma.ma_format_f32;
        // The device's own channel count: a track records the channel or
        // pair it picks, never a mix of them all.
        duplex.capture.channels = 0;
        if (self.has_capture_id) duplex.capture.pDeviceID = &self.capture_id;
        duplex.sampleRate = SAMPLE_RATE;
        duplex.periodSizeInFrames = self.block_frames;
        if (mac) duplex.coreaudio.allowNominalSampleRateChange = c.ma.MA_TRUE;
        // Variable-size callbacks: the engine chunks any count itself. The
        // fixed-size mode renders into an intermediary buffer a block ahead,
        // a whole block (5.3 ms at 256) of output latency for nothing.
        duplex.noFixedSizedCallback = c.ma.MA_TRUE;
        duplex.dataCallback = audioCallback;
        duplex.notificationCallback = notificationCallback;
        duplex.pUserData = self;

        if (c.ma.ma_device_init(&self.context, &duplex, &self.device) != c.ma.MA_SUCCESS) {
            // A chosen device that won't open shouldn't strand the app —
            // drop the selection and fall back to playback-only.
            self.has_capture_id = false;
            std.log.warn("audio: capture unavailable; recording disabled (playback-only device)", .{});
            return self.openPlayback();
        }
        if (self.device.capture.channels > MAX_INPUT_CHANNELS) {
            // More than the hook takes: reopen at the first 32.
            c.ma.ma_device_uninit(&self.device);
            duplex.capture.channels = MAX_INPUT_CHANNELS;
            if (c.ma.ma_device_init(&self.context, &duplex, &self.device) != c.ma.MA_SUCCESS) {
                self.has_capture_id = false;
                return self.openPlayback();
            }
        }
        self.capture_available = true;
        try self.startDevice();
        self.warnIfResampling();
    }

    /// The period the device actually runs, ns: its buffer at its own
    /// rate, which may not be what was asked (a device's minimum, a
    /// Bluetooth output's fixed size). The render workers' real-time
    /// period and the watchdog's budget come from it.
    pub fn periodNs(self: *const Audio) u64 {
        if (!self.initialized) return blockPeriodNs(self.block_frames);
        const frames: u64 = self.device.playback.internalPeriodSizeInFrames;
        const rate: u64 = @max(self.device.playback.internalSampleRate, 1);
        if (frames == 0) return blockPeriodNs(self.block_frames);
        return frames * std.time.ns_per_s / rate;
    }

    /// The buffer the device runs, frames at the engine's rate.
    pub fn periodFrames(self: *const Audio) u32 {
        return @intCast(self.periodNs() * SAMPLE_RATE / std.time.ns_per_s);
    }

    /// UI thread: ask for a `frames` buffer and reopen the device with it.
    pub fn setBlockFrames(self: *Audio, frames: u32) !void {
        if (frames == self.block_frames) return;
        self.block_frames = frames;
        if (self.initialized) try self.reopen();
    }

    /// Input channels the open device delivers (0 without capture).
    pub fn inputChannels(self: *const Audio) u32 {
        if (!self.initialized or !self.capture_available) return 0;
        return self.device.capture.channels;
    }

    /// The engine renders at 48 kHz. A device left at another rate (MacBook
    /// speakers default to 44.1 kHz) makes miniaudio resample, with a
    /// linear interpolator, and callbacks then vary in length around the
    /// requested block. Devices are asked to switch to 48 kHz at open
    /// (allowNominalSampleRateChange); this says when one won't.
    fn warnIfResampling(self: *Audio) void {
        const rate = self.device.playback.internalSampleRate;
        if (rate != SAMPLE_RATE)
            std.log.warn("audio: output device runs at {} Hz, resampling from {} Hz; heavy projects may drag", .{ rate, SAMPLE_RATE });
    }

    fn openPlayback(self: *Audio) !void {
        var play = c.ma.ma_device_config_init(c.ma.ma_device_type_playback);
        play.playback.format = c.ma.ma_format_f32;
        play.playback.channels = CHANNELS;
        play.sampleRate = SAMPLE_RATE;
        play.periodSizeInFrames = self.block_frames;
        if (mac) play.coreaudio.allowNominalSampleRateChange = c.ma.MA_TRUE;
        // Variable-size callbacks: the engine chunks any count itself. The
        // fixed-size mode renders into an intermediary buffer a block ahead,
        // a whole block (5.3 ms at 256) of output latency for nothing.
        play.noFixedSizedCallback = c.ma.MA_TRUE;
        play.dataCallback = audioCallback;
        play.notificationCallback = notificationCallback;
        play.pUserData = self;
        if (c.ma.ma_device_init(&self.context, &play, &self.device) != c.ma.MA_SUCCESS)
            return error.AudioInitFailed;
        try self.startDevice();
        self.warnIfResampling();
    }

    fn startDevice(self: *Audio) !void {
        if (c.ma.ma_device_start(&self.device) != c.ma.MA_SUCCESS) {
            c.ma.ma_device_uninit(&self.device);
            return error.AudioStartFailed;
        }
        self.initialized = true;
        self.device_gen +%= 1;
        self.readLatencies();
        self.listen();
    }

    /// The HAL's latency each way, converted to the engine's rate.
    fn readLatencies(self: *Audio) void {
        if (!mac) {
            // miniaudio exposes the negotiated buffer depth, not the
            // downstream sound server or hardware delay.
            const play = &self.device.playback;
            const cap = &self.device.capture;
            self.out_latency = scaleFrames(@as(u64, play.internalPeriodSizeInFrames) * play.internalPeriods, @floatFromInt(play.internalSampleRate));
            self.in_latency = if (self.capture_available) scaleFrames(@as(u64, cap.internalPeriodSizeInFrames) * cap.internalPeriods, @floatFromInt(cap.internalSampleRate)) else 0;
            return;
        }
        const ca = &self.device.unnamed_0.coreaudio;
        self.out_latency = halLatency(ca.deviceObjectIDPlayback, fourcc("outp"));
        self.in_latency = if (self.capture_available) halLatency(ca.deviceObjectIDCapture, fourcc("inpt")) else 0;
    }

    const listened = [_]AudioObjectPropertyAddress{
        .{ .selector = fourcc("livn"), .scope = fourcc("glob"), .element = 0 }, // DeviceIsAlive
        .{ .selector = fourcc("nsrt"), .scope = fourcc("glob"), .element = 0 }, // NominalSampleRate
    };
    const service_restarted = AudioObjectPropertyAddress{ .selector = fourcc("srst"), .scope = fourcc("glob"), .element = 0 };

    /// Listen for what miniaudio doesn't handle: the open devices dying or
    /// changing rate, and coreaudiod restarting. UI thread.
    fn listen(self: *Audio) void {
        if (!mac) return;
        self.unlisten();
        const ca = &self.device.unnamed_0.coreaudio;
        self.listen_out = ca.deviceObjectIDPlayback;
        self.listen_in = if (self.capture_available) ca.deviceObjectIDCapture else 0;
        for ([_]u32{ self.listen_out, self.listen_in }) |id| {
            if (id == 0) continue;
            for (&listened) |*a| _ = AudioObjectAddPropertyListener(id, a, onProperty, self);
        }
        _ = AudioObjectAddPropertyListener(SYSTEM_OBJECT, &service_restarted, onProperty, self);
    }

    fn unlisten(self: *Audio) void {
        if (!mac) return;
        if (self.listen_out == 0) return;
        for ([_]u32{ self.listen_out, self.listen_in }) |id| {
            if (id == 0) continue;
            for (&listened) |*a| _ = AudioObjectRemovePropertyListener(id, a, onProperty, self);
        }
        _ = AudioObjectRemovePropertyListener(SYSTEM_OBJECT, &service_restarted, onProperty, self);
        self.listen_out = 0;
        self.listen_in = 0;
    }

    fn onProperty(id: u32, n: u32, addrs: [*]const AudioObjectPropertyAddress, ctx: ?*anyopaque) callconv(.c) i32 {
        const self: *Audio = @ptrCast(@alignCast(ctx orelse return 0));
        for (addrs[0..n]) |a| {
            // Our own open asks for 48 kHz: a rate that ends up where the
            // device runs is that, not a change under us.
            if (a.selector == fourcc("nsrt") and nominalRate(id) == self.openRate(id)) continue;
            self.device_event.store(true, .release);
        }
        return 0;
    }

    /// The rate the device opened at, per side (0 if `id` isn't open).
    fn openRate(self: *const Audio, id: u32) f64 {
        if (id == self.listen_out) return @floatFromInt(self.device.playback.internalSampleRate);
        if (id == self.listen_in) return @floatFromInt(self.device.capture.internalSampleRate);
        return 0;
    }

    /// UI thread: whether a device event asked for a reopen since the last
    /// call; reopens the device if so (the workers rejoin on device_gen).
    pub fn takeDeviceEvent(self: *Audio) !bool {
        if (!self.device_event.swap(false, .acq_rel)) return false;
        try self.reopen();
        return true;
    }

    /// The running device's I/O workgroup (os_workgroup_t, retained: the
    /// caller releases it), for render workers to join (docs/07 §Parallel
    /// rendering); null if there is none.
    pub fn workgroup(self: *Audio) ?*anyopaque {
        if (!mac) return null;
        if (!self.initialized) return null;
        const addr: AudioObjectPropertyAddress = .{
            .selector = fourcc("oswg"),
            .scope = fourcc("glob"),
            .element = 0,
        };
        var wg: ?*anyopaque = null;
        var size: u32 = @sizeOf(?*anyopaque);
        const id = self.device.unnamed_0.coreaudio.deviceObjectIDPlayback;
        if (AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&wg)) != 0) return null;
        return wg;
    }

    fn reopen(self: *Audio) !void {
        self.unlisten();
        if (self.initialized) {
            _ = c.ma.ma_device_stop(&self.device);
            c.ma.ma_device_uninit(&self.device);
            self.initialized = false;
        }
        try self.openDevice();
    }

    /// Open the mic (duplex) or release it (playback-only). Re-opens the
    /// device only on a change; the render/capture hooks persist.
    /// Called every UI frame: a device that failed to open is retried
    /// about once a second instead of staying silent until the next arm.
    pub fn setWantCapture(self: *Audio, want: bool) !void {
        if (want == self.want_capture and self.initialized) return;
        if (!self.initialized and want == self.want_capture) {
            if (self.reopen_wait > 0) {
                self.reopen_wait -= 1;
                return;
            }
        }
        self.want_capture = want;
        self.reopen() catch |err| {
            self.reopen_wait = REOPEN_FRAMES;
            return err;
        };
    }

    /// Enumerate capture (input) devices into `out`; returns the count
    /// written. Names/ids are copied so they outlive the context call.
    pub fn listInputDevices(self: *Audio, out: []InputDevice) usize {
        if (!self.has_context) return 0;
        var infos: [*c]c.ma.ma_device_info = undefined;
        var count: c.ma.ma_uint32 = 0;
        if (c.ma.ma_context_get_devices(&self.context, null, null, &infos, &count) != c.ma.MA_SUCCESS)
            return 0;
        const n = @min(out.len, @as(usize, count));
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out[i].id = infos[i].id;
            const src = std.mem.sliceTo(&infos[i].name, 0);
            const m = @min(src.len, MA_NAME_CAP);
            @memcpy(out[i].name[0..m], src[0..m]);
            out[i].name[m] = 0;
        }
        return n;
    }

    /// Switch the capture device (null = system default). Stops, re-opens, and
    /// restarts; the render/capture hooks persist across the swap.
    pub fn useInputDevice(self: *Audio, id: ?*const c.ma.ma_device_id) !void {
        if (id) |p| {
            self.capture_id = p.*;
            self.has_capture_id = true;
        } else {
            self.has_capture_id = false;
        }
        // Takes effect now if the mic is open, else when it next opens.
        if (self.want_capture) try self.reopen();
    }

    /// Name of the active capture device (empty when capture is unavailable).
    pub fn currentInputName(self: *const Audio) []const u8 {
        if (!self.capture_available) return "";
        return std.mem.sliceTo(&self.device.capture.name, 0);
    }

    /// Round-trip hardware latency (input + output) in frames at the
    /// engine's rate, from the HAL. A take is also late by the capture
    /// hook's `backlog`, measured per take. Valid after init.
    pub fn roundTripLatencyFrames(self: *const Audio) u32 {
        if (!self.initialized) return 0;
        return self.in_latency + self.out_latency;
    }

    /// Install the input-capture hook (audio thread reads it each block).
    /// The old context must outlive callback_ack reaching the published
    /// generation, or a synchronous device stop. Publication is not retirement.
    pub fn setCapture(self: *Audio, ctx: ?*anyopaque, func: ?CaptureFn) void {
        std.debug.assert(func == null or ctx != null);
        self.callbacks_ui.capture_ctx = ctx;
        self.callbacks_ui.capture_fn = func;
        self.publishCallbacks();
    }

    fn publishCallbacks(self: *Audio) void {
        self.callbacks_ui.generation += 1;
        self.callbacks.write().* = self.callbacks_ui;
        self.callbacks.publish();
    }

    pub fn deinit(self: *Audio) void {
        self.unlisten();
        if (self.initialized) {
            c.ma.ma_device_uninit(&self.device);
            self.initialized = false;
        }
        if (self.has_context) {
            _ = c.ma.ma_context_uninit(&self.context);
            self.has_context = false;
        }
    }

    pub fn isRunning(self: *Audio) bool {
        return self.initialized and c.ma.ma_device_is_started(&self.device) == c.ma.MA_TRUE;
    }

    pub fn stop(self: *Audio) void {
        if (!self.initialized) return;
        _ = c.ma.ma_device_stop(&self.device);
    }

    pub fn start(self: *Audio) !void {
        if (!self.initialized) return;
        if (c.ma.ma_device_start(&self.device) != c.ma.MA_SUCCESS)
            return error.AudioStartFailed;
    }

    /// UI thread: publish the render hook and context as one version. Keep
    /// the replaced context alive until callback_ack reaches this generation
    /// or the device has synchronously stopped, as with setCapture.
    pub fn setRender(self: *Audio, ctx: ?*anyopaque, func: ?RenderFn) void {
        std.debug.assert(func == null or ctx != null);
        self.callbacks_ui.render_ctx = ctx;
        self.callbacks_ui.render_fn = func;
        self.publishCallbacks();
    }

    fn process(self: *Audio, out: [*]f32, input: ?[*]const f32, frames: u32, channels: u32, backlog: u32) void {
        if (self.callbacks.adopt()) self.callback_ack.store(self.callbacks.current().generation, .release);
        const hooks = self.callbacks.current();
        // One coherent set for the entire callback. Capture stamps the
        // block-start transport position before render advances it.
        if (hooks.capture_fn) |capture| capture(hooks.capture_ctx.?, input, frames, channels, backlog);
        if (hooks.render_fn) |render| {
            const tick0 = @import("platform.zig").ticks();
            render(hooks.render_ctx.?, out, frames);
            self.noteLoad(@import("platform.zig").ticks() - tick0, frames);
        } else @memset(out[0 .. @as(usize, frames) * CHANNELS], 0);
    }
};

fn audioCallback(
    dev: ?*c.ma.ma_device,
    out_raw: ?*anyopaque,
    in_raw: ?*const anyopaque,
    frames: c.ma.ma_uint32,
) callconv(.c) void {
    const self: *Audio = @ptrCast(@alignCast(dev.?.pUserData));
    const out_ptr = out_raw orelse return;
    const out_f32: [*]f32 = @ptrCast(@alignCast(out_ptr));

    const input: ?[*]const f32 = if (in_raw) |p| @ptrCast(@alignCast(p)) else null;
    // Duplex on CoreAudio: the input reaches this (output) callback through
    // miniaudio's ring. What's in it from these frames on, they waited.
    var backlog: u32 = 0;
    var channels: u32 = 0;
    if (input != null and dev.?.type == c.ma.ma_device_type_duplex) {
        backlog = @intCast(@max(0, c.ma.ma_pcm_rb_pointer_distance(&dev.?.duplexRB.rb)));
        channels = dev.?.capture.channels;
    }
    self.process(out_f32, input, @intCast(frames), channels, backlog);
}

fn notificationCallback(n: [*c]const c.ma.ma_device_notification) callconv(.c) void {
    const note = n orelse return;
    // miniaudio rerouted in place (a new default device): reopen ours so
    // the engine's rate is asked for again and the workers rejoin.
    if (note.*.type != c.ma.ma_device_notification_type_rerouted) return;
    const self: *Audio = @ptrCast(@alignCast(note.*.pDevice.*.pUserData));
    self.device_event.store(true, .release);
}

fn getU32(id: u32, selector: u32, scope: u32) u32 {
    const addr: AudioObjectPropertyAddress = .{ .selector = selector, .scope = scope, .element = 0 };
    var v: u32 = 0;
    var size: u32 = @sizeOf(u32);
    if (AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&v)) != 0) return 0;
    return v;
}

fn nominalRate(id: u32) f64 {
    const addr: AudioObjectPropertyAddress = .{ .selector = fourcc("nsrt"), .scope = fourcc("glob"), .element = 0 };
    var v: f64 = 0;
    var size: u32 = @sizeOf(f64);
    if (AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&v)) != 0) return 0;
    return v;
}

/// One side's latency in frames at the engine's rate: the device's own,
/// its safety offset, its first stream's, and one buffer.
fn halLatency(id: u32, scope: u32) u32 {
    if (id == 0) return 0;
    var frames: u64 = getU32(id, fourcc("ltnc"), scope);
    frames += getU32(id, fourcc("saft"), scope);
    frames += getU32(id, fourcc("fsiz"), scope);
    const addr: AudioObjectPropertyAddress = .{ .selector = fourcc("stm#"), .scope = scope, .element = 0 };
    var streams: [8]u32 = undefined;
    var size: u32 = @sizeOf(@TypeOf(streams));
    if (AudioObjectGetPropertyData(id, &addr, 0, null, &size, @ptrCast(&streams)) == 0 and size >= 4)
        frames += getU32(streams[0], fourcc("ltnc"), fourcc("glob"));
    return scaleFrames(frames, nominalRate(id));
}

/// `frames` at `rate` as frames at the engine's rate.
fn scaleFrames(frames: u64, rate: f64) u32 {
    if (!(rate > 0)) return @intCast(@min(frames, std.math.maxInt(u32)));
    return @intFromFloat(@round(@as(f64, @floatFromInt(frames)) * SAMPLE_RATE / rate));
}

test "buffer size: the setting, unless the environment names another choice" {
    if (std.c.getenv("SLAB_AUDIO_BLOCK_FRAMES") != null) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 128), requestedBlockFrames(128));
    try std.testing.expectEqual(@as(u32, 1024), requestedBlockFrames(1024));
    try std.testing.expectEqual(BLOCK_FRAMES, requestedBlockFrames(100));
    try std.testing.expectEqual(@as(u64, 2_666_666), blockPeriodNs(128));
}

test "HAL frames scale to the engine's rate" {
    try std.testing.expectEqual(@as(u32, 480), scaleFrames(441, 44_100));
    try std.testing.expectEqual(@as(u32, 256), scaleFrames(256, 48_000));
    try std.testing.expectEqual(@as(u32, 128), scaleFrames(256, 96_000));
    try std.testing.expectEqual(@as(u32, 300), scaleFrames(300, 0));
}

/// `pref` (settings.json), unless $SLAB_AUDIO_BLOCK_FRAMES names another
/// of BLOCK_CHOICES; anything else is BLOCK_FRAMES.
fn requestedBlockFrames(pref: u32) u32 {
    const want = if (std.c.getenv("SLAB_AUDIO_BLOCK_FRAMES")) |raw|
        std.fmt.parseInt(u32, std.mem.span(raw), 10) catch pref
    else
        pref;
    for (BLOCK_CHOICES) |b| if (b == want) return b;
    return BLOCK_FRAMES;
}

fn noteLoadImpl(self: *Audio, ticks: u64, frames: u32) void {
    const ns = @as(f64, @floatFromInt(ticks)) * @as(f64, @floatFromInt(self.timebase.numer)) / @as(f64, @floatFromInt(@max(self.timebase.denom, 1)));
    const budget_ns = @as(f64, @floatFromInt(frames)) * 1e9 / @as(f64, @floatFromInt(self.device.sampleRate));
    if (budget_ns <= 0) return;
    const x: f32 = @floatCast(ns / budget_ns);
    // A time constant of about half a second at 256-frame callbacks.
    self.load_avg += (x - self.load_avg) * 0.01;
    self.load.store(@intFromFloat(@min(self.load_avg, 4) * 1000), .monotonic);
    const p: u32 = @intFromFloat(@min(x, 4) * 1000);
    if (p > self.load_peak.load(.monotonic)) self.load_peak.store(p, .monotonic);
}

test "realtime: audio hook publication keeps functions paired with their contexts" {
    const Handler = struct {
        value: f32,
        fn one(ctx: *anyopaque, out: [*]f32, frames: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.value == 1);
            @memset(out[0 .. frames * 2], self.value);
        }
        fn two(ctx: *anyopaque, out: [*]f32, frames: u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.value == 2);
            @memset(out[0 .. frames * 2], self.value);
        }
    };
    var audio = Audio{ .device = std.mem.zeroes(c.ma.ma_device) };
    audio.device.sampleRate = SAMPLE_RATE;
    var one = Handler{ .value = 1 };
    var two = Handler{ .value = 2 };
    var out: [64]f32 = undefined;
    audio.setRender(&one, Handler.one);
    audio.process(&out, null, 32, 0, 0);
    const held = audio.callbacks.current();
    for (0..100) |_| {
        audio.setRender(&two, Handler.two);
        audio.setRender(&one, Handler.one);
    }
    try std.testing.expect(held.render_fn.? == Handler.one);
    try std.testing.expectEqual(@intFromPtr(&one), @intFromPtr(held.render_ctx.?));
    audio.setRender(&two, Handler.two);
    const generation = audio.callbacks_ui.generation;
    try std.testing.expect(audio.callback_ack.load(.acquire) < generation);
    audio.process(&out, null, 32, 0, 0);
    try std.testing.expectEqual(@as(f32, 2), out[0]);
    try std.testing.expectEqual(generation, audio.callback_ack.load(.acquire));
    audio.setRender(null, null);
    audio.process(&out, null, 32, 0, 0);
    for (out) |v| try std.testing.expectEqual(@as(f32, 0), v);
}

test "realtime device: output workgroup remains valid across stop and restart" {
    if (std.c.getenv("SLAB_AUDIO_DEVICE_TEST") == null) return;
    const Release = struct {
        extern "c" fn os_release(obj: *anyopaque) void;
    };
    var audio: Audio = undefined;
    try audio.init(BLOCK_FRAMES); // default dispatch emits silence
    defer audio.deinit();
    const running = audio.workgroup() orelse return error.WorkgroupUnavailable;
    defer Release.os_release(running);
    audio.stop();
    const stopped = audio.workgroup() orelse return error.WorkgroupUnavailable;
    defer Release.os_release(stopped);
    try audio.start();
    const restarted = audio.workgroup() orelse return error.WorkgroupUnavailable;
    defer Release.os_release(restarted);
    try std.testing.expect(running == stopped);
    try std.testing.expect(running == restarted);
}

test "realtime device: the HAL reports an output latency of at least a buffer" {
    if (std.c.getenv("SLAB_AUDIO_DEVICE_TEST") == null) return;
    var audio: Audio = undefined;
    try audio.init(BLOCK_FRAMES);
    defer audio.deinit();
    try std.testing.expect(audio.out_latency >= audio.device.playback.internalPeriodSizeInFrames * SAMPLE_RATE / audio.device.playback.internalSampleRate);
}
