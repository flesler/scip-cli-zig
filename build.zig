const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Create C translation module for all C headers
    const c_module = b.addTranslateC(.{
        .root_source_file = b.path("third_party/scip_cli_c.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();

    // Create module for exe
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    exe_mod.link_libc = true;
    exe_mod.addImport("c", c_module);

    const exe = b.addExecutable(.{
        .name = "scip-cli",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run scip-cli");
    run_step.dependOn(&run_cmd.step);

    // Unit tests
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    test_mod.linkSystemLibrary("m", .{});
    test_mod.link_libc = true;
    test_mod.addImport("c", c_module);

    const exclude_test_mod = b.createModule(.{
        .root_source_file = b.path("src/exclude.zig"),
        .target = target,
        .optimize = optimize,
    });
    exclude_test_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    exclude_test_mod.link_libc = true;
    exclude_test_mod.addImport("c", c_module);

    const metadata_test_mod = b.createModule(.{
        .root_source_file = b.path("src/metadata.zig"),
        .target = target,
        .optimize = optimize,
    });
    metadata_test_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    metadata_test_mod.link_libc = true;
    metadata_test_mod.addImport("c", c_module);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const exclude_tests = b.addTest(.{
        .root_module = exclude_test_mod,
    });
    const metadata_tests = b.addTest(.{
        .root_module = metadata_test_mod,
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);
    const run_exclude_tests = b.addRunArtifact(exclude_tests);
    const run_metadata_tests = b.addRunArtifact(metadata_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_exclude_tests.step);
    test_step.dependOn(&run_metadata_tests.step);

    // Cross-comparison integration tests (compare Zig vs Python CLI output).
    // ReleaseFast avoids SafeAllocator leak dumps filling stderr pipes (deadlock in Debug).
    const cross_optimize: std.builtin.OptimizeMode = .ReleaseFast;

    const cross_c_module = b.addTranslateC(.{
        .root_source_file = b.path("third_party/scip_cli_c.h"),
        .target = target,
        .optimize = cross_optimize,
    }).createModule();

    const cross_exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = cross_optimize,
    });
    cross_exe_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    cross_exe_mod.link_libc = true;
    cross_exe_mod.addImport("c", cross_c_module);

    const cross_exe = b.addExecutable(.{
        .name = "scip-cli",
        .root_module = cross_exe_mod,
    });
    const cross_install = b.addInstallArtifact(cross_exe, .{});

    const version_mod = b.createModule(.{
        .root_source_file = b.path("src/version.zig"),
        .target = target,
        .optimize = cross_optimize,
    });

    const cross_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/cross_test.zig"),
        .target = target,
        .optimize = cross_optimize,
    });
    cross_test_mod.addImport("version", version_mod);
    cross_test_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    cross_test_mod.linkSystemLibrary("m", .{});
    cross_test_mod.link_libc = true;
    cross_test_mod.addImport("c", cross_c_module);

    const cross_tests = b.addTest(.{
        .root_module = cross_test_mod,
    });
    cross_tests.step.dependOn(&cross_install.step);

    const run_cross_tests = b.addRunArtifact(cross_tests);
    // Run test binary directly (no --listen IPC); inherit stdio to avoid pipe deadlocks.
    run_cross_tests.stdio = .inherit;
    run_cross_tests.has_side_effects = true;
    run_cross_tests.test_runner_mode = false;

    const cross_test_step = b.step("test-cross", "Run cross-comparison tests (requires Python scip-cli)");
    cross_test_step.dependOn(&run_cross_tests.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_runner.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_mod.addCSourceFile(.{
        .file = b.path("third_party/sqlite3.c"),
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_DQS=0" },
    });
    bench_mod.link_libc = true;
    bench_mod.addImport("c", c_module);

    const bench_exe = b.addExecutable(.{
        .name = "bench-runner",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run SQL/analyze benchmarks (not part of default test)");
    bench_step.dependOn(&run_bench.step);
}
