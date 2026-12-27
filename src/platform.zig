const std = @import("std");

pub fn nowNs() u64 {
    if (windows) {
        var ticks_now: i64 = undefined;
        var freq: i64 = undefined;
        if (Win.QueryPerformanceCounter(&ticks_now) == 0 or Win.QueryPerformanceFrequency(&freq) == 0) @panic("monotonic clock unavailable");
        return @intCast(@divTrunc(@as(i128, ticks_now) * std.time.ns_per_s, freq));
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) @panic("monotonic clock unavailable");
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

// Engine load accounting uses mach ticks on the Mac and ns on Linux.
pub const Timebase = if (@import("builtin").os.tag == .macos) std.c.mach_timebase_info_data else struct { numer: u32, denom: u32 };

pub fn timebase() Timebase {
    var info: Timebase = .{ .numer = 1, .denom = 1 };
    if (@import("builtin").os.tag == .macos) _ = std.c.mach_timebase_info(&info);
    return info;
}

pub fn ticks() u64 {
    return if (@import("builtin").os.tag == .macos) std.c.mach_absolute_time() else nowNs();
}

pub const output_flags: c_int = if (windows) 0x301 else @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });

pub const FileInfo = extern struct {
    mode: u32,
    size: i64,
    sec: i64,
    nsec: i64,
};

extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

pub fn fileInfo(path: [*:0]const u8) ?FileInfo {
    if (windows) {
        var info: FileInfo = undefined;
        return if (Win.slab_stat(path, &info) == 0) info else null;
    }
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true, .SIZE = true, .MTIME = true }, &st) != 0) return null;
        if (!st.mask.TYPE or !st.mask.SIZE or !st.mask.MTIME) return null;
        return .{ .mode = st.mode, .size = @intCast(st.size), .sec = st.mtime.sec, .nsec = st.mtime.nsec };
    }
    var st: std.c.Stat = undefined;
    if (stat(path, &st) != 0) return null;
    const t = st.mtime();
    return .{ .mode = st.mode, .size = st.size, .sec = t.sec, .nsec = t.nsec };
}

const windows = @import("builtin").os.tag == .windows;
const Posix = struct {
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
};
const Win = struct {
    extern fn slab_file_open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern fn slab_read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern fn slab_write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn _lseeki64(fd: c_int, offset: i64, whence: c_int) i64;
    extern fn slab_mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    extern fn slab_stat(path: [*:0]const u8, info: *FileInfo) c_int;
    extern "kernel32" fn QueryPerformanceCounter(value: *i64) i32;
    extern "kernel32" fn QueryPerformanceFrequency(value: *i64) i32;
};

pub const open = if (windows) Win.slab_file_open else Posix.open;
pub const read = if (windows) Win.slab_read else Posix.read;
pub const write = if (windows) Win.slab_write else Posix.write;
pub const lseek = if (windows) Win._lseeki64 else Posix.lseek;
pub const mkdir = if (windows) Win.slab_mkdir else Posix.mkdir;

pub fn readSome(fd: c_int, buf: []u8) !usize {
    if (!windows) return std.posix.read(fd, buf);
    const n = read(fd, buf.ptr, buf.len);
    if (n < 0) return error.ReadFailed;
    return @intCast(n);
}

pub const DIR = opaque {};
const Dirent = if (windows) extern struct { type: u8, name: [1024]u8 } else std.c.dirent;
const PosixDir = struct {
    extern "c" fn opendir(path: [*:0]const u8) ?*DIR;
    extern "c" fn readdir(dir: *DIR) ?*Dirent;
    extern "c" fn closedir(dir: *DIR) c_int;
};
extern fn slab_opendir(path: [*:0]const u8) ?*DIR;
extern fn slab_readdir(dir: *DIR) ?*Dirent;
extern fn slab_closedir(dir: *DIR) c_int;
pub const opendir = if (windows) slab_opendir else PosixDir.opendir;
pub const readdir = if (windows) slab_readdir else PosixDir.readdir;
pub const closedir = if (windows) slab_closedir else PosixDir.closedir;
pub extern "c" fn close(fd: c_int) c_int;

extern "kernel32" fn Sleep(ms: u32) void;

pub fn sleepMs(ms: u32) void {
    if (windows) return Sleep(ms);
    const ts = std.c.timespec{ .sec = ms / 1000, .nsec = (ms % 1000) * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, null);
}
