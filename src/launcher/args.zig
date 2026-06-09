const std = @import("std");
const builtin = @import("builtin");
const package = @import("../version/package.zig");

const log = std.log.scoped(.launcher);

const default_client_id = "c36a9fb6-4f2a-41ff-90bd-ae7cc92031eb";

pub const VarContext = struct {
    version_name: []const u8,
    game_directory: []const u8,
    assets_root: []const u8,
    assets_index_name: []const u8,
    auth_player_name: []const u8 = "Steve",
    auth_uuid: []const u8 = "00000000-0000-0000-0000-000000000000",
    auth_access_token: []const u8 = "offline",
    clientid: []const u8 = default_client_id,
    auth_xuid: []const u8 = "",
    user_type: []const u8 = "msa",
    version_type: []const u8,
    natives_directory: []const u8,
    classpath: []const u8,
    user_properties: []const u8 = "{}",
    launcher_name: []const u8 = "mcl",
    launcher_version: []const u8 = "1.0.0",
    resolution_width: []const u8 = "854",
    resolution_height: []const u8 = "480",
    quickPlayPath: []const u8 = "",
    quickPlaySingleplayer: []const u8 = "",
    quickPlayMultiplayer: []const u8 = "",
    quickPlayRealms: []const u8 = "",
    library_directory: []const u8,
    classpath_separator: []const u8 = ":",
};

const classpath_sep: u8 = if (builtin.target.os.tag == .windows) ';' else ':';

fn buildClasspath(arena: std.mem.Allocator, libraries: []const package.Library, mc_root: []const u8, client_jar: []const u8) ![]const u8 {
    var seen = std.StringHashMap(void).init(arena);
    defer seen.deinit();
    var parts = try std.ArrayList([]const u8).initCapacity(arena, libraries.len + 1);

    for (libraries) |lib| {
        const path = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "libraries", lib.path });
        const gop = try seen.getOrPut(path);
        if (!gop.found_existing) {
            try parts.append(arena, path);
        }
    }

    const client_gop = try seen.getOrPut(client_jar);
    if (!client_gop.found_existing) {
        try parts.append(arena, client_jar);
    }

    return std.mem.join(arena, &[_]u8{classpath_sep}, parts.items);
}

fn buildNativesDir(arena: std.mem.Allocator, mc_root: []const u8, version_id: []const u8) ![]const u8 {
    const dirname = try std.fmt.allocPrint(arena, "{s}-natives", .{version_id});
    return try std.fs.path.join(arena, &[_][]const u8{ mc_root, "versions", version_id, dirname });
}

fn filterArg(arena: std.mem.Allocator, args: [][]const u8, value: []const u8) ![][]const u8 {
    var filtered = try std.ArrayList([]const u8).initCapacity(arena, args.len);
    for (args) |a| {
        if (std.mem.eql(u8, a, value)) continue;
        try filtered.append(arena, a);
    }
    return filtered.items;
}

fn filterEmptyArgs(arena: std.mem.Allocator, args: [][]const u8) ![][]const u8 {
    var filtered = try std.ArrayList([]const u8).initCapacity(arena, args.len);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
            if (args[i].len == 0) {
                if (i > 0 and std.mem.startsWith(u8, args[i - 1], "--") and filtered.items.len > 0) {
                    _ = filtered.pop();
                }
                continue;
            }
        try filtered.append(arena, args[i]);
    }
    return filtered.items;
}

fn resolveTemplate(arena: std.mem.Allocator, template: []const u8, ctx: *const VarContext) ![]const u8 {
    const subs = [_]struct { tag: []const u8, val: []const u8 }{
        .{ .tag = "${version_name}", .val = ctx.version_name },
        .{ .tag = "${game_directory}", .val = ctx.game_directory },
        .{ .tag = "${assets_root}", .val = ctx.assets_root },
        .{ .tag = "${assets_index_name}", .val = ctx.assets_index_name },
        .{ .tag = "${auth_player_name}", .val = ctx.auth_player_name },
        .{ .tag = "${auth_uuid}", .val = ctx.auth_uuid },
        .{ .tag = "${auth_access_token}", .val = ctx.auth_access_token },
        .{ .tag = "${clientid}", .val = ctx.clientid },
        .{ .tag = "${auth_xuid}", .val = ctx.auth_xuid },
        .{ .tag = "${user_type}", .val = ctx.user_type },
        .{ .tag = "${version_type}", .val = ctx.version_type },
        .{ .tag = "${natives_directory}", .val = ctx.natives_directory },
        .{ .tag = "${classpath}", .val = ctx.classpath },
        .{ .tag = "${user_properties}", .val = ctx.user_properties },
        .{ .tag = "${launcher_name}", .val = ctx.launcher_name },
        .{ .tag = "${launcher_version}", .val = ctx.launcher_version },
        .{ .tag = "${resolution_width}", .val = ctx.resolution_width },
        .{ .tag = "${resolution_height}", .val = ctx.resolution_height },
        .{ .tag = "${quickPlayPath}", .val = ctx.quickPlayPath },
        .{ .tag = "${quickPlaySingleplayer}", .val = ctx.quickPlaySingleplayer },
        .{ .tag = "${quickPlayMultiplayer}", .val = ctx.quickPlayMultiplayer },
        .{ .tag = "${quickPlayRealms}", .val = ctx.quickPlayRealms },
        .{ .tag = "${library_directory}", .val = ctx.library_directory },
        .{ .tag = "${classpath_separator}", .val = ctx.classpath_separator },
    };

    var current = template;
    var changed = false;
    for (subs) |s| {
        if (std.mem.indexOf(u8, current, s.tag) == null) continue;
        const next = try std.mem.replaceOwned(u8, arena, current, s.tag, s.val);
        current = next;
        changed = true;
    }

    if (!changed) return template;
    return current;
}

pub fn resolveArgs(arena: std.mem.Allocator, raw_args: []const []const u8, ctx: *const VarContext) ![][]const u8 {
    var resolved = try std.ArrayList([]const u8).initCapacity(arena, raw_args.len);
    for (raw_args) |raw| {
        const r = try resolveTemplate(arena, raw, ctx);
        try resolved.append(arena, r);
    }
    return resolved.items;
}

pub const AssembledArgs = struct {
    argv: [][]const u8,
    natives_dir: []const u8,
};

fn hasArg(args: [][]const u8, prefix: []const u8) bool {
    for (args) |a| {
        if (std.mem.indexOf(u8, a, prefix) != null) return true;
    }
    return false;
}

fn prependArgs(arena: std.mem.Allocator, args: [][]const u8, extras: []const []const u8) ![][]const u8 {
    var augmented = try std.ArrayList([]const u8).initCapacity(arena, extras.len + args.len);
    try augmented.appendSlice(arena, extras);
    try augmented.appendSlice(arena, args);
    return augmented.toOwnedSlice(arena);
}

pub fn assemble(
    arena: std.mem.Allocator,
    java_path: []const u8,
    java_version: u32,
    pkg: *const package.VersionPackage,
    mc_root: []const u8,
    player_name: []const u8,
    player_uuid: []const u8,
    player_token: []const u8,
    custom_width: ?[]const u8,
    custom_height: ?[]const u8,
    custom_memory: []const u8,
    jvm_args_override: ?[]const u8,
) !AssembledArgs {
    const jar_filename = try std.fmt.allocPrint(arena, "{s}.jar", .{pkg.id});
    const client_jar = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "versions", pkg.id, jar_filename });
    const game_dir = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "versions", pkg.id });

    const natives_dir = try buildNativesDir(arena, mc_root, pkg.id);

    const cp = try buildClasspath(arena, pkg.libraries, mc_root, client_jar);

    const asset_index_name = if (pkg.asset_index) |ai| ai.id else pkg.id;
    const assets_root = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "assets" });

    const libraries_root = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "libraries" });
    const sep: []const u8 = if (builtin.target.os.tag == .windows) ";" else ":";

    var ctx = VarContext{
        .version_name = pkg.id,
        .game_directory = game_dir,
        .assets_root = assets_root,
        .assets_index_name = asset_index_name,
        .version_type = pkg.type,
        .natives_directory = natives_dir,
        .classpath = cp,
        .auth_player_name = player_name,
        .auth_uuid = player_uuid,
        .auth_access_token = player_token,
        .library_directory = libraries_root,
        .classpath_separator = sep,
    };
    if (custom_width) |w| ctx.resolution_width = w;
    if (custom_height) |h| ctx.resolution_height = h;

    const main_class = pkg.main_class orelse "net.minecraft.client.main.Main";

    var jvm_resolved = try resolveArgs(arena, pkg.jvm_args, &ctx);
    if (java_version < 22) {
        jvm_resolved = try filterArg(arena, jvm_resolved, "--sun-misc-unsafe-memory-access=allow");
    }
    if (java_version >= 22) {
        jvm_resolved = try prependArgs(arena, jvm_resolved, &[_][]const u8{"--enable-native-access=ALL-UNNAMED"});
    }

    if (builtin.target.os.tag == .windows) {
        jvm_resolved = try prependArgs(arena, jvm_resolved, &[_][]const u8{
            "-Dstdout.encoding=UTF-8",
            "-Dstderr.encoding=UTF-8",
        });
    }

    if (jvm_args_override) |override_str| {
        var list = try std.ArrayList([]const u8).initCapacity(arena, 8);
        var it = std.mem.splitSequence(u8, override_str, " ");
        while (it.next()) |token| {
            if (token.len > 0) try list.append(arena, token);
        }
        jvm_resolved = try prependArgs(arena, jvm_resolved, list.items);
    } else {
        const xmx_val = try std.fmt.allocPrint(arena, "-Xmx{s}", .{custom_memory});
        const default_jvm_args = [_][]const u8{
            xmx_val,
            "-XX:+UseG1GC",
            "-XX:+UnlockExperimentalVMOptions",
            "-XX:G1NewSizePercent=20",
            "-XX:G1ReservePercent=20",
            "-XX:MaxGCPauseMillis=50",
            "-XX:G1HeapRegionSize=32M",
            "-Dfml.ignoreInvalidMinecraftCertificates=True",
            "-Dfml.ignorePatchDiscrepancies=True",
            "-Djdk.lang.Process.allowAmbiguousCommands=True",
        };
        if (!hasArg(jvm_resolved, "-Xmx")) {
            jvm_resolved = try prependArgs(arena, jvm_resolved, &default_jvm_args);
        }
    }
    if (!hasArg(jvm_resolved, "preferIPv4Stack")) {
        var augmented = try std.ArrayList([]const u8).initCapacity(arena, jvm_resolved.len + 1);
        try augmented.appendSlice(arena, jvm_resolved);
        try augmented.append(arena, "-Djava.net.preferIPv4Stack=true");
        jvm_resolved = try augmented.toOwnedSlice(arena);
    }

    var game_resolved = try resolveArgs(arena, pkg.game_args, &ctx);
    game_resolved = try filterArg(arena, game_resolved, "--demo");
    game_resolved = try filterEmptyArgs(arena, game_resolved);

    var argv = try std.ArrayList([]const u8).initCapacity(arena, 1 + jvm_resolved.len + 1 + game_resolved.len);
    try argv.append(arena, java_path);
    try argv.appendSlice(arena, jvm_resolved);
    try argv.append(arena, main_class);
    try argv.appendSlice(arena, game_resolved);

    return AssembledArgs{
        .argv = argv.items,
        .natives_dir = natives_dir,
    };
}

test "filterArg - remove matching entries" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const input = try aa.dupe([]const u8, &[_][]const u8{ "--demo", "--other", "--demo" });
    const result = try filterArg(aa, input, "--demo");
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("--other", result[0]);
}

test "filterArg - no match" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const input = try aa.dupe([]const u8, &[_][]const u8{ "--foo", "--bar" });
    const result = try filterArg(aa, input, "--baz");
    try std.testing.expectEqual(@as(usize, 2), result.len);
}

test "filterEmptyArgs - removes empties and preceding flags" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const input = try aa.dupe([]const u8, &[_][]const u8{ "--width", "", "--height", "480", "" });
    const result = try filterEmptyArgs(aa, input);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqualStrings("--height", result[0]);
    try std.testing.expectEqualStrings("480", result[1]);
}

test "hasArg - prefix match" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();
    const args = try aa.dupe([]const u8, &[_][]const u8{ "-Xmx4G", "-XX:+UseG1GC" });
    try std.testing.expect(hasArg(args, "-Xmx"));
    try std.testing.expect(!hasArg(args, "-Xms"));
    try std.testing.expect(hasArg(args, "-XX:+UseG1GC"));
}
