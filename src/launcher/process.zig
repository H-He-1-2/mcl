const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.launcher);

pub const LaunchError = error{
    JavaNotFound,
    ProcessSpawnFailed,
    ProcessExitedWithError,
};

pub fn launch(_: std.mem.Allocator, io: std.Io, argv: []const []const u8, natives_dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, natives_dir);
    log.info("natives dir ensured: {s}", .{natives_dir});

    for (argv, 0..) |arg, i| {
        if (arg.len == 0) {
            log.warn("argv[{d}] is empty, this may cause issues", .{i});
        }
    }

    log.info("launching: {s}", .{argv[0]});
    for (argv[1..], 1..) |arg, i| {
        log.debug("  argv[{d}]: {s}", .{ i, arg });
    }

    // Write launch.bat for manual debugging on Windows
    if (comptime builtin.target.os.tag == .windows) {
        writeLaunchBat(io, argv) catch |err| {
            log.warn("failed to write launch.bat: {}", .{err});
        };
    }

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdout = .inherit,
        .stderr = .inherit,
        .stdin = .inherit,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.JavaNotFound,
        error.AccessDenied => return error.JavaNotFound,
        else => return error.ProcessSpawnFailed,
    };

    const term = child.wait(io) catch |err| {
        log.err("wait failed: {}", .{err});
        return error.ProcessExitedWithError;
    };

    switch (term) {
        .exited => |code| {
            if (code != 0) {
                log.err("java exited with code {d}", .{code});
                return error.ProcessExitedWithError;
            }
            log.info("java exited normally", .{});
        },
        .signal => |sig| {
            log.info("java terminated by signal {d}", .{sig});
        },
        .stopped => |sig| {
            log.info("java stopped by signal {d}", .{sig});
        },
        .unknown => |code| {
            log.err("java exited with unknown code {d}", .{code});
            return error.ProcessExitedWithError;
        },
    }
}

fn writeLaunchBat(io: std.Io, argv: []const []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, "mcl-launch.bat", .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var fw = file.writer(io, &buf);
    const w = &fw.interface;

    try w.writeAll("@echo off\r\n");
    try w.writeAll("rem MCL-generated launch script\r\nrem run this from cmd.exe to reproduce\r\n\r\n");

    for (argv, 0..) |arg, i| {
        if (i > 0) try w.writeByte(' ');
        try w.writeByte('"');
        for (arg) |c| switch (c) {
            '%' => try w.writeAll("%%"),
            '&' => try w.writeAll("^&"),
            '|' => try w.writeAll("^|"),
            '^' => try w.writeAll("^^"),
            '<' => try w.writeAll("^<"),
            '>' => try w.writeAll("^>"),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }
    try w.writeAll("\r\n");
    try w.writeAll("echo.\r\n");
    try w.writeAll("echo If Java starts successfully from this script,\r\n");
    try w.writeAll("echo the bug is in MCL's process spawning.\r\necho If it also fails, compare args with official launcher.\r\n");
    try w.writeAll("pause\r\n");
    try fw.end();
    log.info("wrote mcl-launch.bat for manual debugging", .{});
}
