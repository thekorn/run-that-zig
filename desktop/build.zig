//! rtz's Mac app, drawn with nanoui (https://github.com/justrach/nanoui).
//!
//!   zig build          zig-out/RTZ.app, plus zig-out/bin/{rtz-desktop,rtz}
//!   zig build run      opens the window
//!   zig build test     the view rendered offscreen with ui.Tester
//!
//! It builds rtz itself from the repository root (the `run_that_zig` path
//! dependency) and bundles it as RTZ.app/Contents/MacOS/rtz.
const std = @import("std");

const version = "0.1.0";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    if (target.result.os.tag != .macos) {
        b.getInstallStep().dependOn(&b.addFail("rtz-desktop is a macOS app: build it on a Mac").step);
        return;
    }

    const nanoui = b.dependency("nanoui", .{ .target = target, .optimize = optimize }).module("nanoui");
    const rtz_dep = b.dependency("run_that_zig", .{ .target = target, .optimize = optimize });
    const sys = b.createModule(.{
        .root_source_file = rtz_dep.path("src/sys.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "nanoui", .module = nanoui },
        .{ .name = "sys", .module = sys },
    };

    const exe = b.addExecutable(.{ .name = "rtz-desktop", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    const cli = rtz_dep.artifact("rtz");
    b.installArtifact(exe);
    b.installArtifact(cli);

    const bundle = b.addWriteFiles();
    _ = bundle.add("Contents/Info.plist", info_plist);
    _ = bundle.addCopyFile(exe.getEmittedBin(), "Contents/MacOS/rtz-desktop");
    _ = bundle.addCopyFile(cli.getEmittedBin(), "Contents/MacOS/rtz");
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = bundle.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "RTZ.app",
    }).step);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Open the rtz window").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    b.step("test", "Run the view's offscreen tests").dependOn(&b.addRunArtifact(tests).step);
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
