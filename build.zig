const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const linux_raylib = b.option([]const u8, "linux-raylib", "Linux desktop: directory containing raylib.h, libraylib.a and libX11.so.6");
    if (linux_raylib != null and target.result.os.tag != .linux) @panic("-Dlinux-raylib requires a Linux target");
    const windows_raylib = b.option([]const u8, "windows-raylib", "Windows desktop: directory containing raylib.h and libraylib.a");
    if (windows_raylib != null and target.result.os.tag != .windows) @panic("-Dwindows-raylib requires a Windows target");
    const fy_dep = if (target.result.os.tag == .linux or target.result.os.tag == .windows)
        b.dependency("fy", .{ .target = target, .optimize = optimize })
    else
        b.dependency("fy", .{ .target = target });
    const fy_mod = fy_dep.module("fy");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("fy", fy_mod);
    exe_mod.addImport("tamzen", b.createModule(.{ .root_source_file = b.path("vendor/tamzen/tamzen.zig") }));
    // The version About shows, from build.zig.zon.
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "desktop", target.result.os.tag == .macos or linux_raylib != null or windows_raylib != null);
    exe_mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "slab",
        .root_module = exe_mod,
    });

    configureNativeDeps(b, exe_mod, target, optimize, linux_raylib orelse windows_raylib);

    const kernel_probe_mod = b.createModule(.{
        .root_source_file = b.path("src/kernel_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    kernel_probe_mod.addImport("fy", fy_mod);
    kernel_probe_mod.link_libc = true;

    const kernel_probe = b.addExecutable(.{
        .name = "kernel-probe",
        .root_module = kernel_probe_mod,
    });

    const probe_install = b.step("kernel-probe-build", "Install the standalone DSP probe without running it");
    probe_install.dependOn(&b.addInstallArtifact(kernel_probe, .{}).step);
    const kernel_probe_cmd = b.addRunArtifact(kernel_probe);
    kernel_probe_cmd.addPassthruArgs();
    const kernel_probe_step = b.step("kernel-probe", "Run a testable Fy DSP kernel fixture");
    kernel_probe_step.dependOn(&kernel_probe_cmd.step);

    // Headless machine workbench (docs/17 Track C): same adapter as the DAW.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("fy", fy_mod);
    configureNativeDeps(b, bench_mod, target, optimize, null);
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_mod,
    });
    if (target.result.os.tag == .windows) {
        inline for (.{ exe_mod, bench_mod, kernel_probe_mod }) |mod|
            mod.addCSourceFile(.{ .file = b.path("src/native_windows.c") });
        exe.stack_size = 64 * 1024 * 1024;
        bench.stack_size = 64 * 1024 * 1024;
        kernel_probe.stack_size = 64 * 1024 * 1024;
    }
    const bench_cmd = b.addRunArtifact(bench);
    bench_cmd.addPassthruArgs();
    const bench_step = b.step("bench", "Render machines headless: sheets, reports, goldens");
    bench_step.dependOn(&bench_cmd.step);

    const headless = b.step("headless", "Install the machine bench and song renderer");
    headless.dependOn(&b.addInstallArtifact(bench, .{}).step);

    const install = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install.step);
    headless.dependOn(&install.step);

    // macOS ad-hoc codesign with JIT entitlements so fy's MAP_JIT pages
    // execute. Signs the installed binary in place, gated on install.
    if (target.result.os.tag == .macos) {
        const codesign = b.addSystemCommand(&[_][]const u8{
            "codesign", "-s", "-", "--force", "--entitlements", "entitlements.plist", "--options", "runtime",
        });
        codesign.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = exe.out_filename } });
        codesign.step.dependOn(&install.step);
        b.getInstallStep().dependOn(&codesign.step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run Slab");
    run_step.dependOn(&run_cmd.step);

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const tests = b.addTest(.{
        .root_module = exe_mod,
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    const bench_tests = b.addTest(.{ .root_module = bench_mod });
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
}

fn configureNativeDeps(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, desktop_raylib: ?[]const u8) void {
    // C headers become modules src/c.zig imports (zig 0.17 has no @cImport).
    const ma_c = b.addTranslateC(.{ .root_source_file = b.path("src/c_miniaudio.h"), .target = target, .optimize = optimize });
    ma_c.addIncludePath(b.path("vendor"));
    mod.addImport("miniaudio_c", ma_c.createModule());

    // miniaudio — vendored single-header, single-TU.
    mod.addCSourceFile(.{
        .file = b.path("vendor/miniaudio.c"),
        .flags = &.{"-fno-sanitize=undefined"},
    });
    mod.link_libc = true;
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const dir = desktop_raylib orelse return;
        const rl = b.addTranslateC(.{ .root_source_file = b.path("src/c_raylib.h"), .target = target, .optimize = optimize });
        rl.addIncludePath(.{ .cwd_relative = dir });
        mod.addImport("raylib_c", rl.createModule());
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "libraylib.a" }) });
        if (target.result.os.tag == .windows) {
            for ([_][]const u8{ "winmm", "gdi32", "opengl32", "user32", "shell32", "comdlg32", "ole32" }) |lib| mod.linkSystemLibrary(lib, .{});
            mod.addCSourceFile(.{ .file = b.path("src/dialog_windows.c") });
            return;
        }
        mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ dir, "libX11.so.6" }) });
        mod.addCSourceFile(.{ .file = b.path("src/native_linux.c") });
        return;
    }

    const rl_c = b.addTranslateC(.{ .root_source_file = b.path("src/c_raylib.h"), .target = target, .optimize = optimize });
    rl_c.addIncludePath(.{ .cwd_relative = "/opt/homebrew/include" });
    mod.addImport("raylib_c", rl_c.createModule());
    // raylib via homebrew.
    mod.addIncludePath(.{ .cwd_relative = "/opt/homebrew/include" });
    mod.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    mod.linkSystemLibrary("raylib", .{});
    // LAME for MP3 export, static: the installed app needs no Homebrew.
    // LAME 4.x's decoder needs libmpg123; link it static too.
    mod.addObjectFile(.{ .cwd_relative = "/opt/homebrew/lib/libmp3lame.a" });
    mod.addObjectFile(.{ .cwd_relative = "/opt/homebrew/lib/libmpg123.a" });

    // Recent Homebrew LAME archives delegate decoding to mpg123.
    const mpg123 = "/opt/homebrew/lib/libmpg123.a";
    if (std.Io.Dir.accessAbsolute(b.graph.io, mpg123, .{})) {
        mod.addObjectFile(.{ .cwd_relative = mpg123 });
    } else |_| {}

    mod.addCSourceFile(.{
        .file = b.path("src/native_dialog.m"),
        .flags = &.{"-fobjc-arc"},
    });
    mod.addCSourceFile(.{
        .file = b.path("src/native_app.m"),
        .flags = &.{"-fobjc-arc"},
    });
    mod.addCSourceFile(.{
        .file = b.path("src/native_ml.m"),
        .flags = &.{"-fobjc-arc"},
    });
    mod.addCSourceFile(.{ .file = b.path("src/native_audio.c") });
    mod.addCSourceFile(.{ .file = b.path("src/native_midi.c") });
    mod.addCSourceFile(.{ .file = b.path("src/native_diag.c") });
    mod.addIncludePath(b.path("vendor"));

    // macOS frameworks needed by raylib + miniaudio.
    mod.linkFramework("CoreAudio", .{});
    mod.linkFramework("CoreMIDI", .{});
    mod.linkFramework("AudioToolbox", .{});
    mod.linkFramework("CoreFoundation", .{});
    mod.linkFramework("Cocoa", .{});
    mod.linkFramework("IOKit", .{});
    mod.linkFramework("OpenGL", .{});
    // The extractors' models (docs/30 §Stems).
    mod.linkFramework("CoreML", .{});
}
