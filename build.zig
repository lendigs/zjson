const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Основной публичный модуль пакета ("zjson").
    const zjson_mod = b.addModule("zjson", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Совместимый алиас ("json"), ссылающийся на тот же самый экземпляр *Module (идентичность типов).
    const alias_gop = b.modules.getOrPutValue(
        b.graph.arena,
        b.graph.dupeString("json"),
        zjson_mod,
    ) catch @panic("OOM");
    std.debug.assert(!alias_gop.found_existing);

    const require_jsontestsuite = b.option(
        bool,
        "require-jsontestsuite",
        "Fail instead of skipping when JSONTestSuite is missing (default: false)",
    ) orelse false;
    const jsontestsuite_dir = b.option(
        []const u8,
        "jsontestsuite-dir",
        "Path to JSONTestSuite test_parsing directory (default: .zig-cache/JSONTestSuite/test_parsing)",
    ) orelse ".zig-cache/JSONTestSuite/test_parsing";

    const test_options = b.addOptions();
    test_options.addOption(bool, "require_jsontestsuite", require_jsontestsuite);
    test_options.addOption([]const u8, "jsontestsuite_dir", jsontestsuite_dir);

    // Модульные тесты внутри src/.
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    // Интеграционные тесты.
    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "json", .module = zjson_mod },
                .{ .name = "zjson", .module = zjson_mod },
            },
        }),
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);

    // Расширенный набор тестов (новые API, streaming, NDJSON, RFC 6901/6902/7396, property, JSONTestSuite).
    const suite_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/suite_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "json", .module = zjson_mod },
                .{ .name = "zjson", .module = zjson_mod },
                .{ .name = "build_options", .module = test_options.createModule() },
            },
        }),
    });
    const run_suite_tests = b.addRunArtifact(suite_tests);

    const test_step = b.step("test", "Run unit, integration, property, and suite tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_integration_tests.step);
    test_step.dependOn(&run_suite_tests.step);

    // Примеры использования.
    const examples_step = b.step("examples", "Build all example programs");
    const example_names = [_][]const u8{
        "basic",
        "serialization",
        "dynamic",
        "files",
        "diagnostics",
        "streaming",
        "json_lines",
        "extraction",
        "custom_types",
        "patch",
    };
    inline for (example_names) |name| {
        const exe = b.addExecutable(.{
            .name = "example-" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/" ++ name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "json", .module = zjson_mod },
                    .{ .name = "zjson", .module = zjson_mod },
                },
            }),
        });
        const install_exe = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install_exe.step);

        const run_exe = b.addRunArtifact(exe);
        const run_step = b.step("example-" ++ name, "Run examples/" ++ name ++ ".zig");
        run_step.dependOn(&run_exe.step);
    }

    // Бенчмарки (по умолчанию в режиме fast / ReleaseFast).
    const bench_optimize = b.option(
        std.builtin.OptimizeMode,
        "bench-optimize",
        "Optimization mode for benchmarks (default: fast)",
    ) orelse .fast;

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = bench_optimize,
    });

    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/bench.zig"),
            .target = target,
            .optimize = bench_optimize,
            .imports = &.{
                .{ .name = "json", .module = bench_mod },
                .{ .name = "zjson", .module = bench_mod },
            },
        }),
    });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run benchmarks against std.json");
    bench_step.dependOn(&run_bench.step);
}
