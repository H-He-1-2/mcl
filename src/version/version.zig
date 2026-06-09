const std = @import("std");

pub const Version = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    type: []const u8,
    url: []const u8,
    time: []const u8,
    releaseTime: []const u8,

    pub fn init(allocator: std.mem.Allocator, id: []const u8, vtype: []const u8, url: []const u8, time: []const u8, releaseTime: []const u8) !Version {
        const id_dup = try allocator.dupe(u8, id);
        errdefer allocator.free(id_dup);
        const type_dup = try allocator.dupe(u8, vtype);
        errdefer allocator.free(type_dup);
        const url_dup = try allocator.dupe(u8, url);
        errdefer allocator.free(url_dup);
        const time_dup = try allocator.dupe(u8, time);
        errdefer allocator.free(time_dup);
        const releaseTime_dup = try allocator.dupe(u8, releaseTime);
        errdefer allocator.free(releaseTime_dup);

        return Version{
            .allocator = allocator,
            .id = id_dup,
            .type = type_dup,
            .url = url_dup,
            .time = time_dup,
            .releaseTime = releaseTime_dup,
        };
    }

    pub fn deinit(self: *Version) void {
        self.allocator.free(self.id);
        self.allocator.free(self.type);
        self.allocator.free(self.url);
        self.allocator.free(self.time);
        self.allocator.free(self.releaseTime);
    }
};
