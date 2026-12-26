const std = @import("std");

pub fn nowNs() u64 {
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

pub const output_flags: c_int = @bitCast(std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });

pub const FileInfo = struct {
    mode: u32,
    size: i64,
    sec: i64,
    nsec: i64,
};

extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

pub fn fileInfo(path: [*:0]const u8) ?FileInfo {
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
