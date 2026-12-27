//! Win64 virtual memory for fy images and guarded stacks.
const std = @import("std");
const reserve_pages = 0x2000;
const commit_pages = 0x1000;
const release_pages = 0x8000;
const no_access = 1;
const read_write = 4;
const execute_read = 0x20;

extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) ?*anyopaque;
extern "kernel32" fn VirtualProtect(*anyopaque, usize, u32, *u32) i32;
extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) i32;
extern "kernel32" fn GetCurrentProcess() *anyopaque;
extern "kernel32" fn FlushInstructionCache(*anyopaque, *const anyopaque, usize) i32;
pub extern "kernel32" fn LoadLibraryA([*:0]const u8) ?*anyopaque;
pub extern "kernel32" fn GetProcAddress(?*anyopaque, [*:0]const u8) ?*anyopaque;
pub extern "kernel32" fn FreeLibrary(?*anyopaque) i32;

pub fn reserve(len: usize) ![*]align(std.heap.page_size_min) u8 {
    return @ptrCast(@alignCast(VirtualAlloc(null, len, reserve_pages, no_access) orelse return error.OutOfMemory));
}
pub fn commit(ptr: [*]u8, len: usize) void {
    _ = VirtualAlloc(ptr, len, commit_pages, read_write) orelse @panic("fy VirtualAlloc failed");
}
pub fn release(ptr: [*]u8) void {
    if (VirtualFree(ptr, 0, release_pages) == 0) @panic("fy VirtualFree failed");
}
pub fn protect(ptr: [*]u8, len: usize, executable: bool) !void {
    var old: u32 = undefined;
    if (VirtualProtect(ptr, len, if (executable) execute_read else read_write, &old) == 0) return error.ProtectionFailed;
}
pub fn publish(start: usize, end: usize) void {
    if (FlushInstructionCache(GetCurrentProcess(), @ptrFromInt(start), end - start) == 0) @panic("fy FlushInstructionCache failed");
}
