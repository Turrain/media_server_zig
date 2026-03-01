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
}
