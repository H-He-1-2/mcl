const std = @import("std");

pub const Mirror = enum {
    official,
    bmclapi,
};

pub const active: Mirror = .bmclapi;

const Replacement = struct {
    prefix: []const u8,
    replacement: []const u8,
};

const bmclapi_replacements = [_]Replacement{
    .{ .prefix = "https://launchermeta.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
    .{ .prefix = "https://piston-meta.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
    .{ .prefix = "https://piston-data.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
    .{ .prefix = "https://resources.download.minecraft.net", .replacement = "https://bmclapi2.bangbang93.com/assets" },
    .{ .prefix = "https://libraries.minecraft.net", .replacement = "https://bmclapi2.bangbang93.com/libraries" },
    .{ .prefix = "http://launchermeta.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
    .{ .prefix = "http://piston-meta.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
    .{ .prefix = "http://piston-data.mojang.com", .replacement = "https://bmclapi2.bangbang93.com" },
};

pub fn translateUrl(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    if (active == .official) return try allocator.dupe(u8, url);

    const list: []const Replacement = switch (active) {
        .official => unreachable,
        .bmclapi => &bmclapi_replacements,
    };

    for (list) |r| {
        if (std.mem.startsWith(u8, url, r.prefix)) {
            return try std.fmt.allocPrint(allocator, "{s}{s}", .{ r.replacement, url[r.prefix.len..] });
        }
    }

    return try allocator.dupe(u8, url);
}

test "translateUrl - bmclapi replaces mojang meta" {
    const a = std.testing.allocator;
    const result = try translateUrl(a, "https://launchermeta.mojang.com/v1/packages/some.json");
    defer a.free(result);
    try std.testing.expectEqualStrings("https://bmclapi2.bangbang93.com/v1/packages/some.json", result);
}

test "translateUrl - bmclapi replaces piston" {
    const a = std.testing.allocator;
    const result = try translateUrl(a, "https://piston-data.mojang.com/v2/objects/some.jar");
    defer a.free(result);
    try std.testing.expectEqualStrings("https://bmclapi2.bangbang93.com/v2/objects/some.jar", result);
}

test "translateUrl - no match passes through" {
    const a = std.testing.allocator;
    const url = "https://example.com/some/file.jar";
    const result = try translateUrl(a, url);
    defer a.free(result);
    try std.testing.expectEqualStrings(url, result);
}
