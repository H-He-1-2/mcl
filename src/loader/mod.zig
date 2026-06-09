const std = @import("std");
const package = @import("../version/package.zig");

pub const LoaderType = enum {
    fabric,
    quilt,
    // neoforge, // disabled per user request

    pub fn metaBaseUrl(self: LoaderType) []const u8 {
        return switch (self) {
            .fabric => "https://meta.fabricmc.net/v2",
            .quilt => "https://meta.quiltmc.org/v3",
            // .neoforge => "https://maven.neoforged.net/releases",
        };
    }

    pub fn mainClass(self: LoaderType) []const u8 {
        return switch (self) {
            .fabric => "net.fabricmc.loader.impl.launch.knot.KnotClient",
            .quilt => "org.quiltmc.loader.impl.launch.knot.KnotClient",
            // .neoforge => "cpw.mods.bootstraplauncher.BootstrapLauncher",
        };
    }

    pub fn name(self: LoaderType) []const u8 {
        return switch (self) {
            .fabric => "fabric",
            .quilt => "quilt",
            // .neoforge => "neoforge",
        };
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

/// Fetch the latest loader version string for a given Minecraft version.
/// Caller owns the returned string.
pub fn fetchLatestLoaderVersion(allocator: std.mem.Allocator, io: std.Io, loader_type: LoaderType, mc_version: []const u8) ![]u8 {
    const url = try std.fmt.allocPrint(allocator, "{s}/versions/loader/{s}", .{ loader_type.metaBaseUrl(), mc_version });
    defer allocator.free(url);

    const body = try fetchBody(allocator, io, url);
    defer allocator.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();

    const entries = parsed.value.array;
    if (entries.items.len == 0) return error.NoLoaderVersions;

    const first = entries.items[0].object;
    const loader_obj = first.get("loader") orelse return error.InvalidLoaderMeta;
    const version_str = loader_obj.object.get("version") orelse return error.InvalidLoaderMeta;

    return try allocator.dupe(u8, version_str.string);
}

/// Fetch the raw profile JSON body for a loader + MC version combination.
/// Caller owns the returned byte slice.
pub fn fetchLoaderProfileJson(allocator: std.mem.Allocator, io: std.Io, loader_type: LoaderType, mc_version: []const u8, loader_version: []const u8) ![]u8 {
    const url = try std.fmt.allocPrint(allocator, "{s}/versions/loader/{s}/{s}/profile/json", .{
        loader_type.metaBaseUrl(),
        mc_version,
        loader_version,
    });
    defer allocator.free(url);
    return try fetchBody(allocator, io, url);
}

// test "LoaderType includes neoforge" {
//     try std.testing.expectEqualStrings("neoforge", @tagName(LoaderType.neoforge));
//     try std.testing.expectEqualStrings("https://maven.neoforged.net/releases", LoaderType.neoforge.metaBaseUrl());
//     try std.testing.expectEqualStrings("cpw.mods.bootstraplauncher.BootstrapLauncher", LoaderType.neoforge.mainClass());
//     try std.testing.expectEqualStrings("neoforge", LoaderType.neoforge.name());
// }

// test "mavenToPath - neoforge coordinate" {
//     const a = std.testing.allocator;
//     const result = try package.VersionPackage.mavenToPath(a, "net.neoforged:neoforge:21.5.75:universal");
//     defer a.free(result);
//     try std.testing.expectEqualStrings("net/neoforged/neoforge/21.5.75/neoforge-21.5.75-universal.jar", result);
// }

test {
    _ = package;
}
