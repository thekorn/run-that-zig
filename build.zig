const std = @import("std");
const zlinter = @import("zlinter");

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
