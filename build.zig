const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "mcl",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const exe_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);

    const win_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const win_exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = win_target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    const win_exe = b.addExecutable(.{
        .name = "mcl",
        .root_module = win_exe_mod,
    });
    const win_step = b.step("windows", "Build Windows (x86_64) release binary");
    const win_install = b.addInstallArtifact(win_exe, .{ .dest_sub_path = "mcl-windows.exe" });
    win_step.dependOn(&win_install.step);
}
