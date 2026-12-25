const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const enable_tp = b.option(bool, "thread-pool", "Enable thread-pool-based parallelism") orelse true;

    // Build options module
    const build_options = b.addOptions();
    build_options.addOption(bool, "enable_tp", enable_tp);

    // Get thread_pool dependency if enabled
    const tp_mod: ?*std.Build.Module = if (enable_tp) blk: {
        const tp_dep = b.dependency("thread_pool", .{
            .target = target,
            .optimize = optimize,
        });
        break :blk tp_dep.module("thread_pool");
    } else null;

    // Parallel module
    const parallel_mod = b.addModule("parallel", .{
        .root_source_file = b.path("src/parallel.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    if (tp_mod) |tm| {
        parallel_mod.addImport("thread_pool", tm);
    }

    // Library module exposed to dependents
    _ = b.addModule("ebnf", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    // CLI executable
    const exe = b.addExecutable(.{
        .name = "zig-ebnf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addAnonymousImport("ebnfgen", .{
        .root_source_file = b.path("src/lib.zig"),
    });
    b.installArtifact(exe);

    // `zig build run -- ...`
    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run zig-ebnf").dependOn(&run_cmd.step);

    // Unit tests
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit_tests.root_module.addAnonymousImport("iso_gql_bnf", .{
        .root_source_file = b.path("testdata/ISO_IEC_39075.bnf.txt"),
    });

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    const parallel_tests = b.addTest(.{ .root_module = parallel_mod });
    test_step.dependOn(&b.addRunArtifact(parallel_tests).step);

    // The exit code of `recognize` tells scripts whether the input was accepted.
    const recognize_cases = [_]struct { input: []const u8, message: []const u8, exit_code: u8 }{
        .{ .input = "+142", .message = "ACCEPT", .exit_code = 0 },
        .{ .input = "x1", .message = "Unexpected", .exit_code = 1 },
        .{ .input = "15-", .message = "Trailing input", .exit_code = 1 },
    };
    for (recognize_cases) |case| {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ "recognize", "--start", "integer", "--input", case.input, "--grammar" });
        run.addFileArg(b.path("examples/integer.ebnf"));
        run.expectStdErrMatch(case.message);
        run.expectExitCode(case.exit_code);
        test_step.dependOn(&run.step);
    }

    const usage_cases = [_]struct { command: []const u8, exit_code: u8 }{
        .{ .command = "no-such-command", .exit_code = 1 },
        .{ .command = "--help", .exit_code = 0 },
    };
    for (usage_cases) |case| {
        const run = b.addRunArtifact(exe);
        run.addArg(case.command);
        run.expectStdErrMatch("zig-ebnf generate");
        run.expectExitCode(case.exit_code);
        test_step.dependOn(&run.step);
    }

    // The generated files compile, and the demo reports the result as `recognize` does.
    const generate = b.addRunArtifact(exe);
    generate.addArgs(&.{ "generate", "--emit-cli-demo", "--start", "number", "--module-name", "demo", "--out" });
    const generated = generate.addOutputDirectoryArg("generated");
    generate.addArg("--grammar");
    generate.addFileArg(b.path("testdata/optional_only.ebnf"));
    const demo = b.addExecutable(.{
        .name = "cli_demo",
        .root_module = b.createModule(.{
            .root_source_file = generated.path(b, "demo/cli_demo.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const demo_cases = [_]struct { input: []const u8, message: []const u8, exit_code: u8 }{
        .{ .input = "+001", .message = "ACCEPT", .exit_code = 0 },
        .{ .input = "x", .message = "REJECT unexpected", .exit_code = 1 },
        .{ .input = "1x", .message = "REJECT trailing", .exit_code = 1 },
    };
    for (demo_cases) |case| {
        const run = b.addRunArtifact(demo);
        run.addArg(case.input);
        run.expectStdErrMatch(case.message);
        run.expectExitCode(case.exit_code);
        test_step.dependOn(&run.step);
    }

    // Benchmark executable
    const benchmark = b.addExecutable(.{
        .name = "benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/benchmark.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    benchmark.root_module.addAnonymousImport("ebnfgen", .{
        .root_source_file = b.path("src/lib.zig"),
    });
    benchmark.root_module.addAnonymousImport("integer_grammar", .{
        .root_source_file = b.path("examples/integer.ebnf"),
    });
    benchmark.root_module.addAnonymousImport("integer_set_grammar", .{
        .root_source_file = b.path("examples/integer_set.ebnf"),
    });

    const bench_install = b.addInstallArtifact(benchmark, .{});
    b.step("bench", "Build benchmark executable").dependOn(&bench_install.step);

    const bench_run = b.addRunArtifact(benchmark);
    b.step("run-bench", "Run benchmark").dependOn(&bench_run.step);

    // Parallel benchmark
    const parallel_bench_step = b.step("bench-parallel", "Run parallel operations benchmark");
    const parallel_bench_exe = b.addExecutable(.{
        .name = "parallel_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/parallel_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "parallel", .module = parallel_mod },
            },
        }),
    });
    const run_parallel_bench = b.addRunArtifact(parallel_bench_exe);
    parallel_bench_step.dependOn(&run_parallel_bench.step);
    b.step("bench-parallel-check", "Compile parallel benchmark").dependOn(&parallel_bench_exe.step);
}
