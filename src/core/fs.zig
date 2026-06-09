const std = @import("std");
const builtin = @import("builtin");

pub fn getMinecraftRoot(allocator: std.mem.Allocator) ![]const u8 {
    const env_key: [:0]const u8 = if (builtin.target.os.tag == .windows)
        "APPDATA"
    else
        "HOME";

    const env_value_ptr = std.c.getenv(env_key) orelse return error.EnvironmentVariableMissing;
    const env_value = std.mem.sliceTo(env_value_ptr, 0);

    const suffix = if (builtin.target.os.tag == .windows)
        "\\.minecraft"
    else
        "/.minecraft";

    return try std.fs.path.join(allocator, &[_][]const u8{ env_value, suffix });
}

pub fn ensureDir(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}
