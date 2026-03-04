const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Dependencies
    const tardy_dep = b.dependency("tardy", .{
        .target = target,
        .optimize = optimize,
    });

    // Main executable
    const exe = b.addExecutable(.{
        .name = "media_server",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tardy", .module = tardy_dep.module("tardy") },
            },
        }),
    });

    // Link C libraries
    exe.root_module.link_libc = true;
    exe.root_module.linkSystemLibrary("ssl", .{});
    exe.root_module.linkSystemLibrary("crypto", .{});
    exe.root_module.linkSystemLibrary("srtp2", .{});

    b.installArtifact(exe);

    // Media flow benchmark executable
    const bench = b.addExecutable(.{
        .name = "media_flow_bench",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/media_flow_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tardy", .module = tardy_dep.module("tardy") },
            },
        }),
    });
    bench.root_module.link_libc = true;
    bench.root_module.linkSystemLibrary("ssl", .{});
    bench.root_module.linkSystemLibrary("crypto", .{});
    bench.root_module.linkSystemLibrary("srtp2", .{});
    b.installArtifact(bench);

    // JSON toolkit benchmark executable
    const json_bench = b.addExecutable(.{
        .name = "json_bench",
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/json_bench.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{},
        }),
    });
    b.installArtifact(json_bench);

    // Run step
    const run_step = b.step("run", "Run the media server");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Tests
    const exe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tardy", .module = tardy_dep.module("tardy") },
            },
        }),
    });
    exe_tests.root_module.link_libc = true;
    exe_tests.root_module.linkSystemLibrary("ssl", .{});
    exe_tests.root_module.linkSystemLibrary("crypto", .{});
    exe_tests.root_module.linkSystemLibrary("srtp2", .{});

    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    // Benchmark step: zig build bench -- [packet_count]
    const bench_step = b.step("bench", "Run media flow benchmark");
    const run_bench = b.addRunArtifact(bench);
    run_bench.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_bench.addArgs(args);
    }
    bench_step.dependOn(&run_bench.step);

    // JSON benchmark step: zig build json-bench -- [iterations]
    const json_bench_step = b.step("json-bench", "Run JSON toolkit benchmark");
    const run_json_bench = b.addRunArtifact(json_bench);
    run_json_bench.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_json_bench.addArgs(args);
    }
    json_bench_step.dependOn(&run_json_bench.step);
}
