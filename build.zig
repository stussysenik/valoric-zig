const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Pure document core (events, log, fold, ops, canonical) ---
    const core_mod = b.addModule("core", .{
        .root_source_file = b.path("src/core/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- Tests for the document core ---
    const core_tests = b.addTest(.{
        .root_module = core_mod,
    });
    const run_core_tests = b.addRunArtifact(core_tests);
    const core_test_step = b.step("test-core", "Run document core tests");
    core_test_step.dependOn(&run_core_tests.step);

    // --- CLI application ---
    const cli_mod = b.addModule("cli", .{
        .root_source_file = b.path("src/app/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("core", core_mod);

    const cli_exe = b.addExecutable(.{
        .name = "valoric-cli",
        .root_module = cli_mod,
    });
    b.installArtifact(cli_exe);

    const run_cli = b.addRunArtifact(cli_exe);
    run_cli.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the Valoric CLI demo");
    run_step.dependOn(&run_cli.step);

    // --- IR compiler ---
    const ir_mod = b.addModule("ir", .{
        .root_source_file = b.path("src/ir/ir.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- Tests for the IR compiler ---
    const ir_tests = b.addTest(.{
        .root_module = ir_mod,
    });
    const run_ir_tests = b.addRunArtifact(ir_tests);
    const ir_test_step = b.step("test-ir", "Run IR compiler tests");
    ir_test_step.dependOn(&run_ir_tests.step);

    // --- Canvas app (raylib, optional) ---
    const app_mod = b.addModule("app", .{
        .root_source_file = b.path("src/app/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    app_mod.addImport("ir", ir_mod);
    app_mod.addImport("core", core_mod);
    const canvas = b.addExecutable(.{
        .name = "valoric",
        .root_module = app_mod,
    });

    app_mod.link_libc = true;
    app_mod.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
    app_mod.addIncludePath(.{ .cwd_relative = "/opt/homebrew/include" });
    app_mod.linkSystemLibrary("raylib", .{});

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
    const run_canvas_step = b.step("run-canvas", "Run the canvas app");
    run_canvas_step.dependOn(&run_canvas.step);

    // --- Run all tests ---
    const test_all = b.step("test", "Run all tests");
    test_all.dependOn(&run_core_tests.step);
    test_all.dependOn(&run_ir_tests.step);

    // --- WASM module (the web kernel) ---
    // The web is just another projection surface. The kernel stays in Zig;
    // the browser renders the folded state. One document model, no export step.
    // wasm32-freestanding: no WASI runtime, functions exported directly to JS.
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });

    const wasm_mod = b.addModule("wasm_api", .{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
    });
    wasm_mod.addImport("ir", ir_mod);

    const wasm_exe = b.addExecutable(.{
        .name = "valoric",
        .root_module = wasm_mod,
    });

    b.installArtifact(wasm_exe);

    const wasm_step = b.step("build-wasm", "Build the Valoric WASM kernel");
    wasm_step.dependOn(&wasm_exe.step);
}
