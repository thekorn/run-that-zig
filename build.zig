const std = @import("std");
const zlinter = @import("zlinter");

const version = "0.1.0";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // src/lib: rtz's core, which both entrypoints import as "lib".
    const lib = b.createModule(.{
        .root_source_file = b.path("src/lib/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const exe = b.addExecutable(.{
        .name = "rtz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "lib", .module = lib }},
        }),
    });
    // Coverage with zig-cov (https://github.com/ericsssan/zcov), which passes
    // these options; see README. The unit tests share these modules, so both
    // rtz and the tests get instrumented.
    const coverage = b.option(bool, "coverage", "Instrument rtz and its tests for zig-cov") orelse false;
    const coverage_rt = b.option([]const u8, "coverage-rt", "Path to zig-cov-rt.o");
    if (coverage) {
        exe.use_llvm = true;
        exe.root_module.fuzz = true;
        lib.fuzz = true;
        lib.addCSourceFile(.{ .file = b.path("tests/coverage_stubs.c") });
        if (coverage_rt) |p| lib.addObjectFile(.{ .cwd_relative = p });
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run rtz").dependOn(&run_cmd.step);

    // Lists each test with its time; see the header of test_runner.zig.
    const test_runner: std.Build.Step.Compile.TestRunner = .{ .path = b.path("test_runner.zig"), .mode = .simple };
    const test_step = b.step("test", "Run unit tests");
    for ([_]*std.Build.Module{ lib, exe.root_module }) |m| {
        const unit_tests = b.addTest(.{ .root_module = m, .test_runner = test_runner });
        unit_tests.use_llvm = exe.use_llvm;
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    // End-to-end tests drive the installed binary against a real daemon in a
    // throwaway RTZ_HOME.
    const e2e = b.addSystemCommand(&.{ "bash", "tests/e2e.sh" });
    e2e.addArtifactArg(exe);
    e2e.has_side_effects = true;
    b.step("e2e", "Run end-to-end daemon tests").dependOn(&e2e.step);

    desktop(b, target, optimize, lib, exe, test_step, test_runner);

    // The rule set zlinter's README recommends; see RULES.md in zlinter for more.
    // Short names such as `a` for an allocator are idiomatic here, so the
    // minimum name length checks are off.
    const lint_step = b.step("lint", "Lint source code with zlinter");
    lint_step.dependOn(step: {
        var builder = zlinter.builder(b, .{});
        builder.addRule(.{ .builtin = .field_naming }, .{
            .error_field_min_len = .off,
            .enum_field_min_len = .off,
            .struct_field_min_len = .off,
            .union_field_min_len = .off,
        });
        builder.addRule(.{ .builtin = .declaration_naming }, .{ .decl_name_min_len = .off });
        builder.addRule(.{ .builtin = .function_naming }, .{});
        builder.addRule(.{ .builtin = .file_naming }, .{});
        builder.addRule(.{ .builtin = .switch_case_ordering }, .{});
        builder.addRule(.{ .builtin = .no_unused }, .{});
        builder.addRule(.{ .builtin = .no_deprecated }, .{});
        builder.addRule(.{ .builtin = .no_orelse_unreachable }, .{});
        break :step builder.build();
    });
}

/// src/desktop: the Mac app, drawn with nanoui (https://github.com/justrach/nanoui).
///
///   zig build app        zig-out/RTZ.app (rtz bundled as Contents/MacOS/rtz),
///                        plus zig-out/bin/rtz-desktop
///   zig build run-app    opens the window
///   zig build test       also renders the view offscreen with ui.Tester
fn desktop(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    lib: *std.Build.Module,
    cli: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    test_runner: std.Build.Step.Compile.TestRunner,
) void {
    const app_step = b.step("app", "Build the Mac app, zig-out/RTZ.app");
    const run_step = b.step("run-app", "Open the Mac app's window");
    if (target.result.os.tag != .macos) {
        const fail = b.addFail("the rtz app is a macOS app: build it on a Mac");
        app_step.dependOn(&fail.step);
        run_step.dependOn(&fail.step);
        return;
    }

    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize }).module("nanoui");
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "nanoui", .module = nanoui },
        .{ .name = "lib", .module = lib },
    };
    const exe = b.addExecutable(.{ .name = "rtz-desktop", .root_module = b.createModule(.{
        .root_source_file = b.path("src/desktop/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    app_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    app_step.dependOn(&b.addInstallArtifact(cli, .{}).step);

    const bundle = b.addWriteFiles();
    _ = bundle.add("Contents/Info.plist", info_plist);
    _ = bundle.addCopyFile(exe.getEmittedBin(), "Contents/MacOS/rtz-desktop");
    _ = bundle.addCopyFile(cli.getEmittedBin(), "Contents/MacOS/rtz");
    _ = bundle.addCopyFile(b.path("assets/RTZ.icns"), "Contents/Resources/RTZ.icns");
    app_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = bundle.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "RTZ.app",
    }).step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(app_step);
    run.addPassthruArgs();
    run_step.dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/desktop/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }), .test_runner = test_runner });
    // Instrumented for zig-cov like lib and the CLI; nanoui stays uninstrumented.
    // Zig's own test runner would clash with lib's coverage stubs.
    tests.use_llvm = cli.use_llvm;
    tests.root_module.fuzz = lib.fuzz;
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

const info_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>CFBundleName</key><string>rtz</string>
    \\  <key>CFBundleDisplayName</key><string>rtz</string>
    \\  <key>CFBundleIdentifier</key><string>com.github.thekorn.rtz</string>
    \\  <key>CFBundleExecutable</key><string>rtz-desktop</string>
    \\  <key>CFBundleIconFile</key><string>RTZ</string>
    \\  <key>CFBundlePackageType</key><string>APPL</string>
    \\  <key>CFBundleShortVersionString</key><string>
++ version ++
    \\</string>
    \\  <key>CFBundleVersion</key><string>
++ version ++
    \\</string>
    \\  <key>LSMinimumSystemVersion</key><string>13.0</string>
    \\  <key>NSHighResolutionCapable</key><true/>
    \\  <key>NSPrincipalClass</key><string>NSApplication</string>
    \\</dict>
    \\</plist>
    \\
;
