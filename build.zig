const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Pure IR core library (zero platform deps) ---
    const ir_mod = b.addModule("ir", .{
        .root_source_file = b.path("src/ir/ir.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- Tests for the pure core ---
    const tests = b.addTest(.{
        .root_module = ir_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the pure-IR core tests");
    test_step.dependOn(&run_tests.step);

    // --- Canvas app target (raylib) ---
    const app_mod = b.addModule("app", .{
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    app_mod.addImport("ir", ir_mod);
    const canvas = b.addExecutable(.{
        .name = "valoric",
        .root_module = app_mod,
    });

    // raylib via C header import (linking is on the module in Zig 0.16)
    app_mod.link_libc = true;
    app_mod.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    app_mod.addIncludePath(.{ .cwd_relative = "/opt/homebrew/include" });
    app_mod.linkSystemLibrary("raylib", .{});

    // macOS frameworks raylib needs
    if (target.result.os.tag == .macos) {
        app_mod.linkFramework("CoreGraphics", .{});
        app_mod.linkFramework("CoreVideo", .{});
        app_mod.linkFramework("IOKit", .{});
        app_mod.linkFramework("Cocoa", .{});
        app_mod.linkFramework("OpenGL", .{});
        app_mod.linkFramework("AudioToolbox", .{});
        app_mod.linkFramework("AVFoundation", .{});
        app_mod.linkFramework("Foundation", .{});
    }

    b.installArtifact(canvas);
    const run_canvas = b.addRunArtifact(canvas);
    run_canvas.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the canvas app");
    run_step.dependOn(&run_canvas.step);
}
