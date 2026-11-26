const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "rtz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // Coverage with zig-cov (https://github.com/ericsssan/zcov), which passes
    // these options; see README. The unit tests share this module, so both
    // rtz and the tests get instrumented.
    const coverage = b.option(bool, "coverage", "Instrument rtz and its tests for zig-cov") orelse false;
    const coverage_rt = b.option([]const u8, "coverage-rt", "Path to zig-cov-rt.o");
    if (coverage) {
        exe.use_llvm = true;
        exe.root_module.fuzz = true;
        exe.root_module.addCSourceFile(.{ .file = b.path("tests/coverage_stubs.c") });
        if (coverage_rt) |p| exe.root_module.addObjectFile(.{ .cwd_relative = p });
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run rtz").dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = exe.root_module,
        // Lists each test with its time; see the header of test_runner.zig.
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    unit_tests.use_llvm = exe.use_llvm;
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // End-to-end tests drive the installed binary against a real daemon in a
    // throwaway RTZ_HOME.
    const e2e = b.addSystemCommand(&.{ "bash", "tests/e2e.sh" });
    e2e.addArtifactArg(exe);
    e2e.has_side_effects = true;
    b.step("e2e", "Run end-to-end daemon tests").dependOn(&e2e.step);
}
