const std = @import("std");

pub const AssetEntry = struct {
    path: []const u8,
    hash: []const u8,
};

pub const AssetIndexData = struct {
    allocator: std.mem.Allocator,
    entries: []AssetEntry,

    pub fn deinit(self: *AssetIndexData) void {
        for (self.entries) |e| {
            self.allocator.free(e.path);
            self.allocator.free(e.hash);
        }
        self.allocator.free(self.entries);
    }
};

pub fn fetchAssetIndexBody(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    var body: []u8 = undefined;
    if (fetchBody(allocator, io, url)) |b| {
        body = b;
    } else |err| switch (err) {
        error.TlsInitializationFailed => {
            if (std.mem.startsWith(u8, url, "https://")) {
                const http_url = try std.fmt.allocPrint(allocator, "http://{s}", .{url["https://".len..]});
                defer allocator.free(http_url);
                body = try fetchBody(allocator, io, http_url);
            } else return err;
        },
        else => |e| return e,
    }
    return body;
}

pub fn parseAssetIndexBody(allocator: std.mem.Allocator, body: []const u8) !AssetIndexData {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const objects = root.object.get("objects") orelse return AssetIndexData{
        .allocator = allocator,
        .entries = &[_]AssetEntry{},
    };
    const obj_map = objects.object;

    var entries = try std.ArrayList(AssetEntry).initCapacity(allocator, obj_map.count());
    errdefer {
        for (entries.items) |e| {
            allocator.free(e.path);
            allocator.free(e.hash);
        }
        entries.deinit(allocator);
    }

    var iter = obj_map.iterator();
    while (iter.next()) |entry| {
        const virtual_path = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(virtual_path);

        const obj_val = entry.value_ptr.*;
        const hash = try allocator.dupe(u8, (obj_val.object.get("hash") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(hash);

        try entries.append(allocator, .{
            .path = virtual_path,
            .hash = hash,
        });
    }

    return AssetIndexData{
        .allocator = allocator,
        .entries = try entries.toOwnedSlice(allocator),
    };
}

pub fn fetchAssetIndex(allocator: std.mem.Allocator, io: std.Io, url: []const u8) !AssetIndexData {
    const body = try fetchAssetIndexBody(allocator, io, url);
    defer allocator.free(body);
    return try parseAssetIndexBody(allocator, body);
}

fn fetchBody(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const now = std.Io.Clock.real.now(io);
    if (client.ca_bundle_lock.tryLock(io)) {
        defer client.ca_bundle_lock.unlock(io);
        client.ca_bundle.rescan(allocator, io, now) catch {};
    }
    client.now = now;

    const uri = try std.Uri.parse(url);
    var redirect_buf: [8 * 1024]u8 = undefined;
    var response_body: std.Io.Writer.Allocating = .init(allocator);
    defer response_body.deinit();

    const result = try client.fetch(.{
        .location = .{ .uri = uri },
        .method = .GET,
        .redirect_buffer = &redirect_buf,
        .response_writer = &response_body.writer,
    });
    if (result.status != .ok) return error.HttpRequestFailed;
    return response_body.toOwnedSlice();
}
