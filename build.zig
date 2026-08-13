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
        .root_source_file = b.path("src/ir/ir.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the pure-IR core tests");
    test_step.dependOn(&run_tests.step);

    // --- Canvas app target (raylib) ---
    const canvas = b.addExecutable(.{
        .name = "valoric",
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    canvas.root_module.addImport("ir", ir_mod);

    // raylib via C header import
    canvas.linkLibC();
    canvas.addLibraryPath("/opt/homebrew/lib");
    canvas.addIncludePath("/opt/homebrew/include");
    canvas.linkSystemLibrary("raylib");

    // macOS frameworks raylib needs
    if (target.result.os.tag == .macos) {
        canvas.linkFramework("CoreGraphics");
        canvas.linkFramework("CoreVideo");
        canvas.linkFramework("IOKit");
        canvas.linkFramework("Cocoa");
        canvas.linkFramework("OpenGL");
        canvas.linkFramework("AudioToolbox");
        canvas.linkFramework("AVFoundation");
        canvas.linkFramework("Foundation");
    }

    b.installArtifact(canvas);
    const run_canvas = b.addRunArtifact(canvas);
    run_canvas.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the canvas app");
    run_step.dependOn(&run_canvas.step);
}
