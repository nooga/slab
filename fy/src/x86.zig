//! Linux and Windows x86-64 lowering for fy's fixed-width instruction stream.
//! Every entry has a host ABI adapter, then the private fy body at body.
//! Internal calls share a register file in the adapter's stack frame.
//! The original words follow the native code for inlining and analysis.
//! No decoder, heap allocation or dispatch loop runs during playback.
const std = @import("std");
// ROUNDPD requires SSE4.1. Fused DSP operations also require FMA3
// and OS support for saving XMM/YMM state.
pub fn supported() bool {
    const features = asm volatile ("cpuid"
        : [_] "={ecx}" (-> u32),
        : [_] "{eax}" (@as(u32, 1)),
        : .{ .ebx = true, .edx = true });
    const required = (1 << 19) | (1 << 12) | (1 << 27) | (1 << 28);
    if (features & required != required) return false;
    const state = asm volatile ("xgetbv"
        : [_] "={eax}" (-> u32),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    return state & 6 == 6;
}

const windows = @import("builtin").os.tag == .windows;
pub const body = if (windows) 256 else 192;
const E = struct {
    out: []u8,
    pos: usize = 0,
    fp_cmp: bool = false,
    committed: usize = 0,

    fn put(e: *E, bytes: []const u8) void {
        if (bytes.len > e.out.len - e.pos) @panic("fy image exhausted");
        if (windows and e.pos + bytes.len > e.committed) {
            // Reserve a stable image address but charge Windows commit only
            // for emitted pages, even with many simultaneous fy instances.
            const end = @min(e.out.len, e.pos + bytes.len + 4096);
            @import("windows.zig").commit(e.out.ptr + e.committed, end - e.committed);
            e.committed = end;
        }
        @memcpy(e.out[e.pos..][0..bytes.len], bytes);
        e.pos += bytes.len;
    }
    fn byte(e: *E, b: u8) void {
        e.put(&.{b});
    }
    fn num(e: *E, value: i32) void {
        e.put(std.mem.asBytes(&value));
    }
    fn imm(e: *E, value: u64) void {
        e.put(std.mem.asBytes(&value));
    }
    fn patch(e: *E, end: usize, to: usize) void {
        std.mem.writeInt(i32, e.out[end - 4 ..][0..4], @as(i32, @intCast(to)) - @as(i32, @intCast(end)), .little);
    }
    fn x(r: u32) i32 {
        return -8 - 8 * @as(i32, @intCast(r));
    }
    fn v(r: u32) i32 {
        return -272 - 16 * @as(i32, @intCast(r));
    }
    // Integer scratch registers rax, rcx, rdx. RSP is the actual fy frame stack.
    fn get(e: *E, r: u32, to: u8) void {
        if (r == 31) return e.put(&.{ 0x48, 0x89, 0xe0 + to });
        e.put(&.{ 0x48, 0x8b, 0x85 + to * 8 });
        e.num(x(r));
    }
    fn set(e: *E, r: u32, from: u8) void {
        if (r == 31) return e.put(&.{ 0x48, 0x89, 0xc4 + from * 8 });
        e.put(&.{ 0x48, 0x89, 0x85 + from * 8 });
        e.num(x(r));
    }
    fn vec(e: *E, r: u32, to: u8) void {
        e.put(&.{ 0x66, 0x0f, 0x28, 0x85 + to * 8 });
        e.num(v(r));
    }
    fn save(e: *E, r: u32) void {
        e.put(&.{ 0x66, 0x0f, 0x29, 0x85 });
        e.num(v(r));
    }
    fn adapter(e: *E, arity: usize) void {
        e.put(&.{ 0xeb, 6 });
        e.num(0);
        e.put(&.{ 0x90, 0x90 });
        // push rbp; mov rbp,rsp; sub rsp,776
        e.put(&.{ 0x55, 0x48, 0x89, 0xe5, 0x48, 0x81, 0xec });
        e.num(776);
        if (windows) {
            // Win64 assigns RCX/RDX/R8/R9 or XMM0..3 by argument position.
            for ([_]u8{ 1, 2, 0, 1 }, 0..) |reg, i| {
                e.put(&.{ if (i < 2) @as(u8, 0x48) else 0x4c, 0x89, 0x85 + reg * 8 });
                e.num(x(@intCast(i)));
            }
            // Five-argument adapters and callbacks see slot 4 at rbp+48.
            var i: u32 = 4;
            while (i < arity) : (i += 1) {
                e.put(&.{ 0x48, 0x8b, 0x45, @intCast(16 + i * 8) });
                e.set(i, 0);
                e.put(&.{ 0x48, 0x89, 0x85 });
                e.num(v(i));
            }
        } else {
            for ([_]u8{ 7, 6, 2, 1, 0, 1 }, 0..) |reg, i| {
                e.put(&.{ if (i < 4) @as(u8, 0x48) else 0x4c, 0x89, 0x85 + reg * 8 });
                e.num(x(@intCast(i)));
            }
        }
        for (0..if (windows) 4 else 8) |i| {
            e.put(&.{ 0x66, 0x0f, 0x29, @intCast(0x85 + i * 8) });
            e.num(v(@intCast(i)));
        }
        e.byte(0xe8);
        e.num(body - @as(i32, @intCast(e.pos)) - 4);
        e.get(0, 0);
        e.get(1, 2);
        e.vec(0, 0);
        e.put(&.{ 0xc9, 0xc3 });
        while (e.pos < body) e.byte(0xcc);
        std.debug.assert(e.pos == body);
    }
    fn indirect(e: *E, n: u32, base: usize, len: usize) void {
        e.get(n, 0);
        // Internal raw composition calls keep the fy register frame.
        e.put(&.{ 0x48, 0xb9 });
        e.imm(base);
        e.put(&.{ 0x48, 0x89, 0xc2, 0x48, 0x29, 0xca, 0x48, 0x81, 0xfa });
        e.num(@intCast(len));
        e.put(&.{ 0x0f, 0x83 });
        e.num(0);
        const host = e.pos;
        e.put(&.{ 0x48, 0x05 });
        e.num(body);
        e.put(&.{ 0x48, 0x83, 0xec, 8, 0xff, 0xd0, 0x48, 0x83, 0xc4, 8, 0xe9 });
        e.num(0);
        const done = e.pos;
        e.patch(host, e.pos);
        if (windows) {
            // Save target in volatile R11. Four stack arguments and 32
            // bytes of shadow space keep RSP aligned at the call site.
            e.put(&.{ 0x49, 0x89, 0xc3 });
            for ([_]u32{ 7, 6, 5, 4 }) |i| {
                e.get(i, 0);
                e.byte(0x50);
            }
            for ([_]u8{ 1, 2, 0, 1 }, 0..) |reg, i| {
                e.put(&.{ if (i < 2) @as(u8, 0x48) else 0x4c, 0x8b, 0x85 + reg * 8 });
                e.num(x(@intCast(i)));
                e.vec(@intCast(i), @intCast(i));
            }
            e.put(&.{ 0x48, 0x83, 0xec, 32, 0x41, 0xff, 0xd3, 0x48, 0x83, 0xc4, 64 });
        } else {
            // System V host calls. Extra integer args are passed on the stack.
            e.put(&.{ 0x49, 0x89, 0xc3 });
            e.get(7, 0);
            e.byte(0x50);
            e.get(6, 0);
            e.byte(0x50);
            for ([_]u8{ 7, 6, 2, 1, 0, 1 }, 0..) |reg, i| {
                e.put(&.{ if (i < 4) @as(u8, 0x48) else 0x4c, 0x8b, 0x85 + reg * 8 });
                e.num(x(@intCast(i)));
            }
            for (0..8) |i| e.vec(@intCast(i), @intCast(i));
            e.put(&.{ 0xb8, 8, 0, 0, 0, 0x41, 0xff, 0xd3, 0x48, 0x83, 0xc4, 16 });
        }
        e.set(0, 0);
        e.set(1, 2);
        e.save(0);
        e.patch(done, e.pos);
    }
    fn cc(e: *E, c: u32) u8 {
        if (e.fp_cmp) return switch (c & 15) {
            0 => 4,
            1 => 5,
            4, 11 => 2,
            5, 10 => 3,
            12 => 7,
            9, 13 => 6,
            else => @panic("fy float condition"),
        };
        return switch (c & 15) {
            0 => 4,
            1 => 5,
            2 => 3,
            3 => 2,
            4 => 8,
            5 => 9,
            8 => 7,
            9 => 6,
            10 => 13,
            11 => 12,
            12 => 15,
            13 => 14,
            else => @panic("fy condition"),
        };
    }
    fn local(e: *E, w: u32, d: u32) bool {
        if (w >> 26 == 5) {
            e.byte(0xe9);
        } else if (w >> 25 == 0x5a) {
            e.get(d, 0);
            e.put(&.{ 0x48, 0x85, 0xc0, 0x0f, @as(u8, 0x84) + @as(u8, @intCast(w >> 24 & 1)) });
        } else if (w >> 24 == 0x54) {
            e.put(&.{ 0x0f, 0x80 + e.cc(w) });
        } else return false;
        e.num(0);
        return true;
    }
    fn stack(e: *E, w: u32, d: u32, n: u32) bool {
        const pair = w >> 22 == 0x2a6 or w >> 22 == 0x2a3;
        const single = w & 0xffe00c00 == 0xf8000c00 or w & 0xffe00c00 == 0xf8400400;
        if (!pair and !single) return false;
        const second = w >> 10 & 31;
        const amount: u8 = if (n == 31 or pair) 16 else 8;
        e.get(n, 0);
        if (w >> 22 & 1 == 0) {
            e.put(&.{ 0x48, 0x83, 0xe8, amount });
            e.set(n, 0);
            e.get(d, 1);
            e.put(&.{ 0x48, 0x89, 8 });
            if (pair) {
                e.get(second, 1);
                e.put(&.{ 0x48, 0x89, 0x48, 8 });
            }
        } else {
            e.put(&.{ 0x48, 0x8b, 8 });
            e.set(d, 1);
            if (pair) {
                e.put(&.{ 0x48, 0x8b, 0x48, 8 });
                e.set(second, 1);
            }
            e.put(&.{ 0x48, 0x83, 0xc0, amount });
            e.set(n, 0);
        }
        return true;
    }
    fn memory(e: *E, w: u32, d: u32, n: u32) bool {
        if (w & 0x3b000000 != 0x39000000) return false;
        const size: u5 = if (w >> 23 & 1 != 0) 4 else @intCast(w >> 30);
        const load = w >> 22 & 1 != 0;
        const fp = w >> 26 & 1 != 0;
        e.get(n, 0);
        if (fp) {
            if (!load) e.vec(d, 0);
            if (size == 3) e.byte(0xf2);
            if (size == 2) e.byte(0xf3);
            e.put(&.{ 0x0f, if (load) @as(u8, 0x10) else 0x11, 0x80 });
        } else if (load) {
            switch (size) {
                0 => e.put(&.{ 0x0f, 0xb6, 0x88 }),
                1 => e.put(&.{ 0x0f, 0xb7, 0x88 }),
                2 => e.put(&.{ 0x8b, 0x88 }),
                3 => e.put(&.{ 0x48, 0x8b, 0x88 }),
                else => unreachable,
            }
        } else {
            e.get(d, 1);
            switch (size) {
                0 => e.put(&.{ 0x88, 0x88 }),
                1 => e.put(&.{ 0x66, 0x89, 0x88 }),
                2 => e.put(&.{ 0x89, 0x88 }),
                3 => e.put(&.{ 0x48, 0x89, 0x88 }),
                else => unreachable,
            }
        }
        e.num(@intCast((w >> 10 & 4095) << size));
        if (load) {
            if (fp) e.save(d) else e.set(d, 1);
        }
        return true;
    }
    fn integer(e: *E, w: u32, d: u32, n: u32, m: u32) bool {
        const op = w & 0xffe0fc00;
        if (w & 0xff800000 == 0xd2800000 or w & 0xff800000 == 0xf2800000) {
            const shift: u6 = @intCast((w >> 21 & 3) * 16);
            const val: u64 = w >> 5 & 65535;
            if (w >> 29 == 7) {
                e.put(&.{ 0x66, 0xc7, 0x85 });
                e.num(x(d) + shift / 8);
                e.put(&.{ @truncate(val), @truncate(val >> 8) });
            } else {
                e.put(&.{ 0x48, 0xb8 });
                e.imm(val << shift);
                e.set(d, 0);
            }
            return true;
        }
        if (w & 0x9f800000 == 0x91000000) {
            e.get(n, 0);
            const sub = w >> 30 & 1 != 0;
            e.put(&.{ 0x48, if (sub) @as(u8, 0x2d) else 5 });
            e.num(@intCast((w >> 10 & 4095) << (if (w >> 22 & 1 != 0) @as(u5, 12) else 0)));
            if (w >> 29 & 1 != 0) e.fp_cmp = false;
            if (d != 31 or w >> 29 & 1 == 0) e.set(d, 0);
            return true;
        }
        if (w & 0xfffffc00 == 0x92402800 or w & 0xfffffc00 == 0x9240cc00 or w & 0xfffffc00 == 0xb24c2400) {
            e.get(n, 0);
            e.put(&.{ 0x48, 0xb9 });
            e.imm(switch (w & 0xfffffc00) {
                0x92402800 => 0x7ff,
                0x9240cc00 => 0xfffffffffffff,
                else => 0x3ff0000000000000,
            });
            e.put(&.{ 0x48, if (w >> 28 == 11) @as(u8, 9) else 0x21, 0xc8 });
            e.set(d, 0);
            return true;
        }
        if (w >> 22 == 0xd3400000 >> 22 or w >> 22 == 0x93400000 >> 22) {
            const cnt: u8 = @intCast(w >> 16 & 63);
            e.get(n, 0);
            e.put(&.{ 0x48, 0xc1 });
            if (w >> 10 & 63 != 63) e.put(&.{ 0xe0, 64 - cnt }) else e.put(&.{ if (w >> 30 == 2) @as(u8, 0xf8) else 0xe8, cnt });
            e.set(d, 0);
            return true;
        }
        if (w & 0xffff0fe0 == 0x9a9f07e0) {
            e.put(&.{ 0x0f, 0x90 + e.cc((w >> 12) ^ 1), 0xc0, 0x0f, 0xb6, 0xc0 });
            if (e.fp_cmp and (w >> 12 & 15) == 1) {
                // Equality must be ordered. SETcc and MOVZX preserve PF.
                e.put(&.{ 0x7b, 2, 0x31, 0xc0 });
            }
            e.set(d, 0);
            return true;
        }
        if (op & 0xffff0fff == 0x9a800000) {
            e.get(m, 0);
            e.get(n, 1);
            e.put(&.{ 0x48, 0x0f, 0x40 + e.cc(w >> 12), 0xc1 });
            e.set(d, 0);
            return true;
        }
        if (op == 0xaa000000 and n == 31) {
            e.get(m, 0);
            e.set(d, 0);
            return true;
        }
        if (w == 0xf8607aa0) {
            e.get(n, 0);
            e.get(m, 1);
            e.put(&.{ 0x48, 0x8b, 4, 0xc8 });
            e.set(d, 0);
            return true;
        }
        switch (op) {
            0x8b000000, 0x8b000c00, 0xcb000000, 0xeb000000, 0x8a000000, 0xaa000000, 0xca000000, 0x9b007c00, 0x9ac00c00, 0x9ac02000, 0x9ac02400 => {},
            else => return false,
        }
        e.get(n, 0);
        e.get(m, 1);
        switch (op) {
            0x8b000000 => e.put(&.{ 0x48, 1, 0xc8 }),
            0x8b000c00 => e.put(&.{ 0x48, 0x8d, 4, 0xc8 }),
            0xcb000000 => e.put(&.{ 0x48, 0x29, 0xc8 }),
            0xeb000000 => {
                e.put(&.{ 0x48, 0x39, 0xc8 });
                e.fp_cmp = false;
                return true;
            },
            0x8a000000 => e.put(&.{ 0x48, 0x21, 0xc8 }),
            0xaa000000 => e.put(&.{ 0x48, 9, 0xc8 }),
            0xca000000 => e.put(&.{ 0x48, 0x31, 0xc8 }),
            0x9b007c00 => e.put(&.{ 0x48, 0x0f, 0xaf, 0xc1 }),
            0x9ac00c00 => {
                // SDIV returns zero on divide by zero and wraps min / -1.
                e.put(&.{ 0x48, 0x85, 0xc9, 0x75, 4, 0x31, 0xc0, 0xeb, 16, 0x48, 0x83, 0xf9, 0xff, 0x75, 5, 0x48, 0xf7, 0xd8, 0xeb, 5, 0x48, 0x99, 0x48, 0xf7, 0xf9 });
            },
            0x9ac02000 => e.put(&.{ 0x48, 0xd3, 0xe0 }),
            0x9ac02400 => e.put(&.{ 0x48, 0xd3, 0xe8 }),
            else => unreachable,
        }
        e.set(d, 0);
        return true;
    }
    fn floating(e: *E, w: u32, d: u32, n: u32, m: u32) bool {
        const op = w & 0xffe0fc00;
        const unary = w & 0xfffffc00;
        if (w & 0xffe01fe0 == 0x1e601000) {
            const a: u64 = w >> 13 & 255;
            const exp: u64 = (if (a & 64 != 0) @as(u64, 1020) else 1024) + (a >> 4 & 3);
            e.put(&.{ 0x48, 0xb8 });
            e.imm((a >> 7 << 63) | (exp << 52) | ((a & 15) << 48));
            e.put(&.{ 0x48, 0x89, 0x85 });
            e.num(v(d));
            return true;
        }
        if (unary == 0x4d408400 or unary == 0x4d008400 or unary == 0x4d40cc00) {
            e.get(n, 0);
            if (unary == 0x4d008400) {
                e.vec(d, 0);
                e.put(&.{ 0x66, 0x0f, 0x17, 0 });
                return true;
            }
            if (unary == 0x4d408400) {
                e.vec(d, 0);
                e.put(&.{ 0x66, 0x0f, 0x16, 0 });
            } else e.put(&.{ 0xf2, 0x0f, 0x12, 0 });
            e.save(d);
            return true;
        }
        if (unary == 0x9e670000 or unary == 0x1e270000 or unary == 0x4e080c00 or unary == 0x9e620000) {
            // These encodings read XZR, unlike stack memory operands.
            if (n == 31) e.put(&.{ 0x31, 0xc0 }) else e.get(n, 0);
            if (unary == 0x9e620000) e.put(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0xc0 }) else {
                if (unary == 0x1e270000) e.put(&.{ 0x89, 0xc0 });
                e.put(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc0 });
                if (unary == 0x4e080c00) e.put(&.{ 0x66, 0x0f, 0x14, 0xc0 });
            }
            e.save(d);
            return true;
        }
        e.vec(n, 0);
        switch (unary) {
            0x9e660000, 0x1e260000, 0x9e700000, 0x9e780000 => {
                if (unary == 0x9e700000) e.put(&.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 1 });
                if (unary == 0x9e700000 or unary == 0x9e780000) e.put(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0 }) else {
                    e.put(&.{ 0x66, 0x48, 0x0f, 0x7e, 0xc0 });
                    if (unary == 0x1e260000) e.put(&.{ 0x89, 0xc0 });
                }
                e.set(d, 0);
                return true;
            },
            0x1e604000 => {},
            0x1e624000 => e.put(&.{ 0xf2, 0x0f, 0x5a, 0xc0 }),
            0x1e22c000 => e.put(&.{ 0xf3, 0x0f, 0x5a, 0xc0 }),
            0x1e61c000 => e.put(&.{ 0xf2, 0x0f, 0x51, 0xc0 }),
            0x6ee1f800 => e.put(&.{ 0x66, 0x0f, 0x51, 0xc0 }),
            0x1e654000, 0x4e619800 => e.put(&.{ 0x66, 0x0f, 0x3a, if (unary == 0x1e654000) @as(u8, 11) else 9, 0xc0, 1 }),
            0x4e080400 => e.put(&.{ 0x66, 0x0f, 0x14, 0xc0 }),
            0x5e180400 => e.put(&.{ 0x66, 0x0f, 0x15, 0xc0 }),
            0x6e180400 => {
                e.vec(d, 1);
                e.put(&.{ 0x66, 0x0f, 0xc6, 0xc1, 0, 0x66, 0x0f, 0xc6, 0xc0, 1 });
            },
            0x4f745400, 0x6f4c0400 => e.put(&.{ 0x66, 0x0f, 0x73, if (unary == 0x4f745400) @as(u8, 0xf0) else 0xd0, 52 }),
            0x4e61b800, 0x4e61d800 => {
                if (unary == 0x4e61b800) e.put(&.{ 0x66, 0x0f, 0x3a, 9, 0xc0, 1 });
                for (0..2) |i| {
                    if (unary == 0x4e61b800) {
                        e.put(&.{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0, 0x48, 0x89, 0x85 });
                        e.num(v(d) + @as(i32, @intCast(i * 8)));
                        e.put(&.{ 0x66, 0x0f, 0x15, 0xc0 });
                    } else {
                        e.put(&.{ 0xf2, 0x48, 0x0f, 0x2a, 0x85 });
                        e.num(v(n) + @as(i32, @intCast(i * 8)));
                        e.put(&.{ 0xf2, 0x0f, 0x11, 0x85 });
                        e.num(v(d) + @as(i32, @intCast(i * 8)));
                    }
                }
                return true;
            },
            0x1e60c000, 0x4ee0f800, 0x1e614000, 0x6ee0f800, 0x2e205800, 0x6e205800 => {
                e.put(&.{ 0x66, 0x0f, 0x76, 0xc9 });
                if (unary == 0x1e60c000 or unary == 0x4ee0f800) e.put(&.{ 0x66, 0x0f, 0x73, 0xd1, 1, 0x66, 0x0f, 0x54, 0xc1 }) else {
                    if (unary == 0x1e614000 or unary == 0x6ee0f800) e.put(&.{ 0x66, 0x0f, 0x73, 0xf1, 63 });
                    e.put(&.{ 0x66, 0x0f, 0x57, 0xc1 });
                }
            },
            else => {
                e.vec(m, 1);
                const scalar = op >> 24 == 0x1e;
                if (op == 0x1e602000) {
                    e.put(&.{ 0x66, 0x0f, 0x2e, 0xc1 });
                    e.fp_cmp = true;
                    return true;
                }
                if (op & 0xffff0fff == 0x1e600c00) {
                    // UCOMISD also sets ZF and CF for unordered inputs.
                    // ARM EQ, MI and LS must select the false arm for NaNs.
                    switch (w >> 12 & 15) {
                        0, 4, 9 => e.put(&.{ 0x7a, 2 }), // jp false
                        else => {},
                    }
                    e.put(&.{ 0x70 + e.cc(w >> 12), 4, 0x66, 0x0f, 0x28, 0xc1 });
                } else if (op & 0xffff8000 == 0x1f400000 or op == 0x4e60cc00) {
                    e.vec(if (op != 0x4e60cc00) w >> 10 & 31 else d, 2);
                    // VFMADD213SD / PD
                    e.put(&.{ 0xc4, 0xe2, 0xf1, if (op == 0x4e60cc00) @as(u8, 0xa8) else 0xa9, 0xc2 });
                } else switch (op) {
                    0x2e601c00, 0x6e601c00 => {
                        e.vec(d, 2);
                        e.put(&.{ 0x66, 0x0f, 0x54, 0xc2, 0x66, 0x0f, 0x55, 0xd1, 0x66, 0x0f, 0x56, 0xc2 });
                    },
                    0x7ee0e400, 0x6ee0e400, 0x7e60e400, 0x6e60e400, 0x5e60e400, 0x4e60e400 => {
                        const eq = op >> 28 == 4 or op >> 28 == 5;
                        e.put(&.{ 0x66, 0x0f, 0xc2, 0xc8, if (eq) @as(u8, 0) else if (op >> 23 & 1 != 0) @as(u8, 1) else 2, 0x66, 0x0f, 0x28, 0xc1 });
                    },
                    else => {
                        const opcode: u8 = switch (op) {
                            0x1e602800, 0x4e60d400 => 0x58,
                            0x1e603800, 0x4ee0d400 => 0x5c,
                            0x1e600800, 0x6e60dc00 => 0x59,
                            0x1e601800, 0x6e60fc00 => 0x5e,
                            0x1e605800, 0x4ee0f400 => 0x5d,
                            0x1e604800, 0x4e60f400 => 0x5f,
                            0x0e201c00, 0x4e201c00 => 0x54,
                            0x0ea01c00, 0x4ea01c00 => 0x56,
                            0x4ee08400 => 0xd4,
                            0x6ee08400 => 0xfb,
                            else => return false,
                        };
                        e.put(&.{ if (scalar) @as(u8, 0xf2) else 0x66, 0x0f, opcode, 0xc1 });
                    },
                }
            },
        }
        e.save(d);
        return true;
    }
};

pub fn source(addr: usize) usize {
    if (@import("builtin").cpu.arch != .x86_64) return addr;
    const offset: *align(1) const u32 = @ptrFromInt(addr + 2);
    return addr + offset.*;
}
fn delta(w: u32) i32 {
    return @as(i26, @bitCast(@as(u26, @truncate(w))));
}
// A trampoline is itself a callable entry. Patch its private jump only.
pub fn patch(out: []u8, w: u32) void {
    std.debug.assert(w >> 26 == 5 and out[body] == 0xe9);
    std.mem.writeInt(i32, out[body + 1 ..][0..4], delta(w) * 4 - 5, .little);
    const original: *u32 = @ptrFromInt(source(@intFromPtr(out.ptr)));
    original.* = w;
}
pub fn lower(image: []u8, start: usize, words: []const u32, arity: usize) usize {
    var e = E{ .out = image[start..] };
    e.adapter(arity);
    const offsets = std.heap.c_allocator.alloc(usize, words.len + 1) catch @panic("fy branch map");
    defer std.heap.c_allocator.free(offsets);
    for (words, 0..) |w, i| {
        offsets[i] = e.pos;
        const d = w & 31;
        const n = w >> 5 & 31;
        const m = w >> 16 & 31;
        if (w == 0xd65f03c0) {
            e.byte(0xc3);
            continue;
        }
        if (w >> 26 == 0x25) {
            // BL relocations use the entry base plus the original word PC.
            e.put(&.{ 0x48, 0x83, 0xec, 8, 0xe8 });
            e.num((@as(i32, @intCast(i)) + delta(w)) * 4 + body - @as(i32, @intCast(e.pos)) - 4);
            e.put(&.{ 0x48, 0x83, 0xc4, 8 });
            continue;
        }
        if (w & 0xfffffc1f == 0xd63f0000) {
            e.indirect(n, @intFromPtr(image.ptr), image.len);
            continue;
        }
        if (e.local(w, d) or e.stack(w, d, n) or e.memory(w, d, n) or e.integer(w, d, n, m) or e.floating(w, d, n, m)) continue;
        std.debug.panic("fy x86: unsupported instruction {x:0>8} at {d}/{d}", .{ w, i, words.len });
    }
    offsets[words.len] = e.pos;
    for (words, 0..) |w, i| {
        // Benchmark wrappers append a private scalar body after their RET.
        // Resolve forward calls to that body through the byte offset map.
        if (w >> 26 == 0x25 and delta(w) > 0) {
            const target = i + @as(usize, @intCast(delta(w)));
            if (target >= words.len) @panic("fy x86: invalid forward call");
            e.patch(offsets[i + 1] - 4, offsets[target]);
            continue;
        }
        if (w >> 26 == 5 and words.len == 1) {
            std.mem.writeInt(i32, e.out[body + 1 ..][0..4], delta(w) * 4 - 5, .little);
            continue;
        }
        const distance: i32 = if (w >> 26 == 5) delta(w) else if (w >> 25 == 0x5a or w >> 24 == 0x54) @as(i19, @bitCast(@as(u19, @truncate(w >> 5)))) else continue;
        const target = @as(i64, @intCast(i)) + distance;
        if (target < 0 or target > words.len) @panic("fy x86: invalid local branch");
        e.patch(offsets[i + 1], offsets[@intCast(target)]);
    }
    e.put(&.{ 0x0f, 0x0b });
    while (e.pos % 4 != 0) e.byte(0xcc);
    std.mem.writeInt(u32, e.out[2..6], @intCast(e.pos), .little);
    e.put(std.mem.sliceAsBytes(words));
    while (e.pos % 16 != 0) e.byte(0xcc);
    return e.pos;
}
