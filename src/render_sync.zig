//! Counting semaphores for the ready graph. Created before workers start,
//! destroyed only after they join. No allocation or control mutex in dispatch.
const std = @import("std");
const os = @import("builtin").os.tag;

pub const Semaphore = switch (os) {
    .macos => Mach,
    .linux => Posix,
    .windows => Win,
    else => @compileError("unsupported render platform"),
};

const Mach = struct {
    handle: u32,
    extern "c" var mach_task_self_: u32;
    extern "c" fn semaphore_create(task: u32, sem: *u32, policy: c_int, value: c_int) c_int;
    extern "c" fn semaphore_destroy(task: u32, sem: u32) c_int;
    extern "c" fn semaphore_signal(sem: u32) c_int;
    extern "c" fn semaphore_wait(sem: u32) c_int;

    pub fn init(s: *Mach) !void {
        if (semaphore_create(mach_task_self_, &s.handle, 0, 0) != 0) return error.SemaphoreCreate;
    }
    pub fn deinit(s: *Mach) void {
        _ = semaphore_destroy(mach_task_self_, s.handle);
    }
    pub fn post(s: *Mach) void {
        _ = semaphore_signal(s.handle);
    }
    pub fn wait(s: *Mach) void {
        _ = semaphore_wait(s.handle);
    }
};

const Posix = struct {
    handle: std.c.sem_t,
    pub fn init(s: *Posix) !void {
        if (std.c.sem_init(&s.handle, 0, 0) != 0) return error.SemaphoreCreate;
    }
    pub fn deinit(s: *Posix) void {
        _ = std.c.sem_destroy(&s.handle);
    }
    pub fn post(s: *Posix) void {
        if (std.c.sem_post(&s.handle) != 0) unreachable;
    }
    pub fn wait(s: *Posix) void {
        while (std.c.sem_wait(&s.handle) != 0) {
            if (std.c.errno(-1) != .INTR) unreachable;
        }
    }
};

const Win = struct {
    handle: *anyopaque,
    extern "kernel32" fn CreateSemaphoreW(?*anyopaque, i32, i32, ?[*:0]const u16) ?*anyopaque;
    extern "kernel32" fn CloseHandle(*anyopaque) i32;
    extern "kernel32" fn ReleaseSemaphore(*anyopaque, i32, ?*i32) i32;
    extern "kernel32" fn WaitForSingleObject(*anyopaque, u32) u32;

    pub fn init(s: *Win) !void {
        s.handle = CreateSemaphoreW(null, 0, std.math.maxInt(i32), null) orelse return error.SemaphoreCreate;
    }
    pub fn deinit(s: *Win) void {
        _ = CloseHandle(s.handle);
    }
    pub fn post(s: *Win) void {
        if (ReleaseSemaphore(s.handle, 1, null) == 0) unreachable;
    }
    pub fn wait(s: *Win) void {
        if (WaitForSingleObject(s.handle, 0xffffffff) != 0) unreachable;
    }
};

extern "avrt" fn AvSetMmThreadCharacteristicsA([*:0]const u8, *u32) ?*anyopaque;
extern "avrt" fn AvRevertMmThreadCharacteristics(*anyopaque) i32;

/// Called once on the worker, never on the device callback.
pub fn registerAudio() ?*anyopaque {
    var index: u32 = 0;
    return AvSetMmThreadCharacteristicsA("Pro Audio", &index);
}
pub fn unregisterAudio(handle: *anyopaque) void {
    _ = AvRevertMmThreadCharacteristics(handle);
}
