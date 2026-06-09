const std = @import("std");

const log = std.log.scoped(.java);

pub const CheckError = error{
    JavaNotFound,
} || std.process.RunError;

pub fn checkJavaVersion(allocator: std.mem.Allocator, io: std.Io, java_path: []const u8) !u32 {
    const result = std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ java_path, "-version" },
        .stderr_limit = std.Io.Limit.limited(4096),
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => return error.JavaNotFound,
        else => |e| return e,
    };
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }

    switch (result.term) {
        .exited => |code| {
            if (code != 0) return error.JavaNotFound;
        },
        else => return error.JavaNotFound,
    }

    if (std.mem.indexOf(u8, result.stderr, "version \"")) |start| {
        const ver_start = start + "version \"".len;
        if (std.mem.indexOfScalar(u8, result.stderr[ver_start..], '"')) |end| {
            const ver_str = result.stderr[ver_start .. ver_start + end];
            log.info("detected java version: {s}", .{ver_str});
            if (std.mem.indexOfScalar(u8, ver_str, '.')) |dot| {
                return std.fmt.parseInt(u32, ver_str[0..dot], 10) catch 0;
            }
            return 0;
        }
    }
    return 0;
}
