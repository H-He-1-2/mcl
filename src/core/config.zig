const std = @import("std");

const log = std.log.scoped(.config);

const default_java = "java";
const default_jvm_memory = "4G";

pub const Config = struct {
    java_path: []const u8,
    jvm_memory: []const u8,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !Config {
        const config_path = try std.fs.path.join(allocator, &[_][]const u8{ root, "mcl.json" });
        defer allocator.free(config_path);

        const contents = std.Io.Dir.cwd().readFileAlloc(io, config_path, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => {
                log.info("no mcl.json found, using defaults", .{});
                return Config{
                    .java_path = try allocator.dupe(u8, default_java),
                    .jvm_memory = try allocator.dupe(u8, default_jvm_memory),
                };
            },
            else => |e| return e,
        };
        defer allocator.free(contents);

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, contents, .{});
        defer parsed.deinit();
        const root_obj = parsed.value.object;

        return Config{
            .java_path = if (root_obj.get("java_path")) |v| try allocator.dupe(u8, v.string) else try allocator.dupe(u8, default_java),
            .jvm_memory = if (root_obj.get("jvm_memory")) |v| try allocator.dupe(u8, v.string) else try allocator.dupe(u8, default_jvm_memory),
        };
    }

    pub fn save(self: *const Config, allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
        const config_path = try std.fs.path.join(allocator, &[_][]const u8{ root, "mcl.json" });
        defer allocator.free(config_path);

        const json_str = try std.json.Stringify.valueAlloc(allocator, self, .{});
        defer allocator.free(json_str);

        const file = try std.Io.Dir.cwd().createFile(io, config_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, json_str);
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        allocator.free(self.java_path);
        allocator.free(self.jvm_memory);
    }
};
