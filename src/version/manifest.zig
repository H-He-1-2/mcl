const std = @import("std");
const Version = @import("version.zig").Version;
const mirror = @import("../core/mirror.zig");

pub const Manifest = struct {
    allocator: std.mem.Allocator,
    latest_release: []const u8,
    latest_snapshot: []const u8,
    versions: []Version,

    pub fn fetch(allocator: std.mem.Allocator, io: std.Io) !Manifest {
        const manifest_url = try mirror.translateUrl(allocator, "https://launchermeta.mojang.com/mc/game/version_manifest_v2.json");
        defer allocator.free(manifest_url);

        var body: []u8 = undefined;
        if (fetchBody(allocator, io, manifest_url)) |b| {
            body = b;
        } else |err| switch (err) {
            error.TlsInitializationFailed => {
                if (std.mem.startsWith(u8, manifest_url, "https://")) {
                    const http_fallback = try std.fmt.allocPrint(allocator, "http://{s}", .{manifest_url["https://".len..]});
                    defer allocator.free(http_fallback);
                    body = try fetchBody(allocator, io, http_fallback);
                } else return err;
            },
            else => |e| return e,
        }
        defer allocator.free(body);

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        const root = parsed.value;

        const latest_obj = root.object.get("latest") orelse return error.InvalidJsonFormat;
        const latest_object = latest_obj.object;
        const latest_release = try allocator.dupe(u8, (latest_object.get("release") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(latest_release);

        const latest_snapshot = try allocator.dupe(u8, (latest_object.get("snapshot") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(latest_snapshot);

        const versions_array = (root.object.get("versions") orelse return error.InvalidJsonFormat).array;
        var versions = try std.ArrayList(Version).initCapacity(allocator, versions_array.items.len);
        errdefer {
            for (versions.items) |*v| v.deinit();
            versions.deinit(allocator);
        }

        for (versions_array.items) |item| {
            const obj = item.object;
            const v = try Version.init(
                allocator,
                (obj.get("id") orelse return error.InvalidJsonFormat).string,
                (obj.get("type") orelse return error.InvalidJsonFormat).string,
                (obj.get("url") orelse return error.InvalidJsonFormat).string,
                (obj.get("time") orelse return error.InvalidJsonFormat).string,
                (obj.get("releaseTime") orelse return error.InvalidJsonFormat).string,
            );
            try versions.append(allocator, v);
        }

        return Manifest{
            .allocator = allocator,
            .latest_release = latest_release,
            .latest_snapshot = latest_snapshot,
            .versions = try versions.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *Manifest) void {
        self.allocator.free(self.latest_release);
        self.allocator.free(self.latest_snapshot);
        for (self.versions) |*v| v.deinit();
        self.allocator.free(self.versions);
    }

    pub fn getLatestRelease(self: *const Manifest) ?*const Version {
        return self.getVersion(self.latest_release);
    }

    pub fn getLatestSnapshot(self: *const Manifest) ?*const Version {
        return self.getVersion(self.latest_snapshot);
    }

    pub fn getVersion(self: *const Manifest, id: []const u8) ?*const Version {
        for (self.versions) |*v| {
            if (std.mem.eql(u8, v.id, id)) return v;
        }
        return null;
    }
};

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
