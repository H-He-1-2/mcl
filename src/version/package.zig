const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.package);

pub const Library = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    path: []const u8,
    url: []const u8,
    sha1: []const u8,
    size: u64,

    pub fn deinit(self: *Library) void {
        self.allocator.free(self.name);
        self.allocator.free(self.path);
        self.allocator.free(self.url);
        self.allocator.free(self.sha1);
    }
};

pub const AssetIndex = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    url: []const u8,
    sha1: []const u8,
    size: u64,
    total_size: u64,

    pub fn deinit(self: *AssetIndex) void {
        self.allocator.free(self.id);
        self.allocator.free(self.url);
        self.allocator.free(self.sha1);
    }
};

pub const VersionPackage = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    type: []const u8,
    downloads: Downloads,
    libraries: []Library,
    asset_index: ?AssetIndex,
    main_class: ?[]const u8,
    jvm_args: []const []const u8,
    game_args: []const []const u8,
    java_version: ?u32,
    inherits_from: ?[]const u8,

    pub const Downloads = struct {
        client: ?DownloadArtifact = null,

        pub const DownloadArtifact = struct {
            url: []const u8,
            sha1: []const u8,
            size: u64,
        };
    };

    /// Convert a Maven coordinate `group:artifact:version[:classifier]` to
    /// the relative library path used inside `.minecraft/libraries/`.
    /// e.g. `net.fabricmc:fabric-loader:0.16.10`
    ///    → `net/fabricmc/fabric-loader/0.16.10/fabric-loader-0.16.10.jar`
    pub fn mavenToPath(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
        var parts = std.mem.splitScalar(u8, name, ':');
        const group = parts.next() orelse return error.InvalidMavenCoordinate;
        const artifact = parts.next() orelse return error.InvalidMavenCoordinate;
        const version = parts.next() orelse return error.InvalidMavenCoordinate;
        const classifier = parts.next();

        const group_path = try std.mem.replaceOwned(u8, allocator, group, ".", "/");
        defer allocator.free(group_path);

        const jar_name = if (classifier) |cl|
            try std.fmt.allocPrint(allocator, "{s}-{s}-{s}.jar", .{ artifact, version, cl })
        else
            try std.fmt.allocPrint(allocator, "{s}-{s}.jar", .{ artifact, version });
        defer allocator.free(jar_name);

        return try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}", .{ group_path, artifact, version, jar_name });
    }

    /// Merge a loader profile into a base version package.
    /// The loader's `inheritsFrom` must match the base's id.
    /// Returns a new `VersionPackage` that the caller must `deinit`.
    pub fn merge(allocator: std.mem.Allocator, base: *const VersionPackage, loader: *const VersionPackage) !VersionPackage {
        const merged_id = try allocator.dupe(u8, loader.id);
        errdefer allocator.free(merged_id);

        const merged_type = if (loader.type.len > 0)
            try allocator.dupe(u8, loader.type)
        else
            try allocator.dupe(u8, base.type);
        errdefer allocator.free(merged_type);

        var client_artifact: ?VersionPackage.Downloads.DownloadArtifact = null;
        if (loader.downloads.client) |c| {
            client_artifact = .{
                .url = try allocator.dupe(u8, c.url),
                .sha1 = try allocator.dupe(u8, c.sha1),
                .size = c.size,
            };
        } else if (base.downloads.client) |c| {
            client_artifact = .{
                .url = try allocator.dupe(u8, c.url),
                .sha1 = try allocator.dupe(u8, c.sha1),
                .size = c.size,
            };
        }
        errdefer if (client_artifact) |*ca| {
            allocator.free(ca.url);
            allocator.free(ca.sha1);
        };

        const libraries = blk: {
            var merged_libs = try std.ArrayList(Library).initCapacity(allocator, base.libraries.len + loader.libraries.len);
            errdefer {
                for (merged_libs.items) |*lib| lib.deinit();
                merged_libs.deinit(allocator);
            }
            for (base.libraries) |*lib| {
                const duplicate = for (loader.libraries) |*llib| {
                    if (isArtifactDuplicate(lib.path, llib.path)) break true;
                } else false;
                if (duplicate) continue;
                try merged_libs.append(allocator, Library{
                    .allocator = allocator,
                    .name = try allocator.dupe(u8, lib.name),
                    .path = try allocator.dupe(u8, lib.path),
                    .url = try allocator.dupe(u8, lib.url),
                    .sha1 = try allocator.dupe(u8, lib.sha1),
                    .size = lib.size,
                });
            }
            for (loader.libraries) |*lib| {
                try merged_libs.append(allocator, Library{
                    .allocator = allocator,
                    .name = try allocator.dupe(u8, lib.name),
                    .path = try allocator.dupe(u8, lib.path),
                    .url = try allocator.dupe(u8, lib.url),
                    .sha1 = try allocator.dupe(u8, lib.sha1),
                    .size = lib.size,
                });
            }
            break :blk try merged_libs.toOwnedSlice(allocator);
        };
        errdefer {
            for (libraries) |*lib| lib.deinit();
            allocator.free(libraries);
        }

        var asset_index: ?AssetIndex = null;
        if (base.asset_index) |ai| {
            asset_index = AssetIndex{
                .allocator = allocator,
                .id = try allocator.dupe(u8, ai.id),
                .url = try allocator.dupe(u8, ai.url),
                .sha1 = try allocator.dupe(u8, ai.sha1),
                .size = ai.size,
                .total_size = ai.total_size,
            };
        }
        errdefer if (asset_index) |*ai| {
            allocator.free(ai.id);
            allocator.free(ai.url);
            allocator.free(ai.sha1);
        };

        const main_class = if (loader.main_class) |mc|
            try allocator.dupe(u8, mc)
        else if (base.main_class) |mc|
            try allocator.dupe(u8, mc)
        else
            null;
        errdefer if (main_class) |mc| allocator.free(mc);

        const merged_jvm = try mergeArgs(allocator, base.jvm_args, loader.jvm_args);
        errdefer {
            for (merged_jvm) |a| allocator.free(a);
            allocator.free(merged_jvm);
        }

        const merged_game = try mergeArgs(allocator, base.game_args, loader.game_args);
        errdefer {
            for (merged_game) |a| allocator.free(a);
            allocator.free(merged_game);
        }

        return VersionPackage{
            .allocator = allocator,
            .id = merged_id,
            .type = merged_type,
            .downloads = .{ .client = client_artifact },
            .libraries = libraries,
            .asset_index = asset_index,
            .main_class = main_class,
            .jvm_args = merged_jvm,
            .game_args = merged_game,
            .java_version = base.java_version,
            .inherits_from = null,
        };
    }

    pub fn fetch(allocator: std.mem.Allocator, io: std.Io, url: []const u8, versions_dir: ?[]const u8) !VersionPackage {
        var body: []u8 = undefined;
        if (fetchBody(allocator, io, url)) |b| {
            body = b;
        } else |err| switch (err) {
            error.TlsInitializationFailed => {
                if (std.mem.startsWith(u8, url, "https://")) {
                    const http_url = try std.fmt.allocPrint(allocator, "http://{s}", .{url["https://".len..]});
                    defer allocator.free(http_url);
                    body = try fetchBody(allocator, io, http_url);
                } else {
                    return err;
                }
            },
            else => |e| return e,
        }
        defer allocator.free(body);

        var pkg = try parseJsonBody(allocator, body);
        errdefer pkg.deinit();

        if (versions_dir) |base| {
            const ver_dir = try std.fs.path.join(allocator, &[_][]const u8{ base, pkg.id });
            defer allocator.free(ver_dir);
            std.Io.Dir.cwd().createDirPath(io, ver_dir) catch {};
            const json_name = try std.fmt.allocPrint(allocator, "{s}.json", .{pkg.id});
            defer allocator.free(json_name);
            const json_path = try std.fs.path.join(allocator, &[_][]const u8{ ver_dir, json_name });
            defer allocator.free(json_path);
            if (std.Io.Dir.cwd().createFile(io, json_path, .{})) |f| {
                defer f.close(io);
                f.writeStreamingAll(io, body) catch {};
            } else |err| {
                log.warn("failed to save version json: {}", .{err});
            }
        }

        return pkg;
    }

    pub fn fromJsonBody(allocator: std.mem.Allocator, body: []const u8) !VersionPackage {
        return try parseJsonBody(allocator, body);
    }

    pub fn fromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !VersionPackage {
        const body = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
        defer allocator.free(body);
        return try parseJsonBody(allocator, body);
    }

    pub fn deinit(self: *VersionPackage) void {
        self.allocator.free(self.id);
        self.allocator.free(self.type);
        if (self.downloads.client) |c| {
            self.allocator.free(c.url);
            self.allocator.free(c.sha1);
        }
        for (self.libraries) |*lib| lib.deinit();
        self.allocator.free(self.libraries);
        if (self.asset_index) |*ai| ai.deinit();
        if (self.main_class) |mc| self.allocator.free(mc);
        for (self.jvm_args) |a| self.allocator.free(a);
        self.allocator.free(self.jvm_args);
        for (self.game_args) |a| self.allocator.free(a);
        self.allocator.free(self.game_args);
        if (self.inherits_from) |ifrom| self.allocator.free(ifrom);
    }
};

fn writeJsonEscaped(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// Write this VersionPackage to a file as JSON.
/// The file format is compatible with parseJsonBody.
pub fn saveJson(self: *const VersionPackage, io: std.Io, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse "";
    if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);

    var write_buf: [8192]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var fw = file.writer(io, &write_buf);
    const w = &fw.interface;

    try w.writeAll("{\n  \"id\": \"");
    try w.writeAll(self.id);
    try w.writeAll("\",\n  \"type\": \"");
    try w.writeAll(self.type);
    try w.writeAll("\",\n  \"minimumLauncherVersion\": 21");

    if (self.downloads.client) |c| {
        try w.writeAll(",\n  \"downloads\": {\n    \"client\": {\n      \"path\": \"");
        try w.writeAll(self.id);
        try w.writeAll("/");
        try w.writeAll(self.id);
        try w.writeAll(".jar\",\n      \"url\": \"");
        try w.writeAll(c.url);
        try w.writeAll("\",\n      \"sha1\": \"");
        try w.writeAll(c.sha1);
        try w.writeAll("\",\n      \"size\": ");
        var size_buf: [32]u8 = undefined;
        const size_str = std.fmt.bufPrint(&size_buf, "{d}", .{c.size}) catch "0";
        try w.writeAll(size_str);
        try w.writeAll("\n    }\n  }");
    }

    try w.writeAll(",\n  \"libraries\": [\n");
    for (self.libraries, 0..) |*lib, i| {
        if (i > 0) try w.writeAll(",\n");
        try w.writeAll("    {\n      \"name\": \"");
        try w.writeAll(lib.name);
        try w.writeAll("\",\n      \"downloads\": {\n        \"artifact\": {\n          \"path\": \"");
        try w.writeAll(lib.path);
        try w.writeAll("\",\n          \"url\": \"");
        try w.writeAll(lib.url);
        try w.writeAll("\",\n          \"sha1\": \"");
        try w.writeAll(lib.sha1);
        try w.writeAll("\",\n          \"size\": ");
        var lib_size_buf: [32]u8 = undefined;
        const lib_size_str = std.fmt.bufPrint(&lib_size_buf, "{d}", .{lib.size}) catch "0";
        try w.writeAll(lib_size_str);
        try w.writeAll("\n        }\n      }\n    }");
    }
    try w.writeAll("\n  ]");

    if (self.asset_index) |ai| {
        try w.writeAll(",\n  \"assetIndex\": {\n    \"id\": \"");
        try w.writeAll(ai.id);
        try w.writeAll("\",\n    \"url\": \"");
        try w.writeAll(ai.url);
        try w.writeAll("\",\n    \"sha1\": \"");
        try w.writeAll(ai.sha1);
        try w.writeAll("\",\n    \"size\": ");
        var ai_size_buf: [32]u8 = undefined;
        const ai_size_str = std.fmt.bufPrint(&ai_size_buf, "{d}", .{ai.size}) catch "0";
        try w.writeAll(ai_size_str);
        try w.writeAll(",\n    \"totalSize\": ");
        var ai_ts_buf: [32]u8 = undefined;
        const ai_ts_str = std.fmt.bufPrint(&ai_ts_buf, "{d}", .{ai.total_size}) catch "0";
        try w.writeAll(ai_ts_str);
        try w.writeAll("\n  }");
    }

    if (self.main_class) |mc| {
        try w.writeAll(",\n  \"mainClass\": \"");
        try w.writeAll(mc);
        try w.writeAll("\"");
    }

    if (self.jvm_args.len > 0 or self.game_args.len > 0) {
        try w.writeAll(",\n  \"arguments\": {");
        if (self.jvm_args.len > 0) {
            try w.writeAll("\n    \"jvm\": [");
            for (self.jvm_args, 0..) |a, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll("\"");
                try w.writeAll(a);
                try w.writeAll("\"");
            }
            try w.writeAll("]");
        }
        if (self.game_args.len > 0) {
            if (self.jvm_args.len > 0) try w.writeAll(",");
            try w.writeAll("\n    \"game\": [");
            for (self.game_args, 0..) |a, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll("\"");
                try w.writeAll(a);
                try w.writeAll("\"");
            }
            try w.writeAll("]");
        }
        try w.writeAll("\n  }");
    }

    if (self.java_version) |jv| {
        try w.writeAll(",\n  \"javaVersion\": {\n    \"majorVersion\": ");
        var fmt_buf: [16]u8 = undefined;
        const fmt_str = try std.fmt.bufPrint(&fmt_buf, "{d}", .{jv});
        try w.writeAll(fmt_str);
        try w.writeAll("\n  }");
    }

    try w.writeAll("\n}\n");
    try fw.end();
}

pub fn parseLibraryNormal(allocator: std.mem.Allocator, lib_obj: std.json.ObjectMap) !?Library {
    if (lib_obj.get("downloads")) |downloads_entry| {
        const artifact_entry = downloads_entry.object.get("artifact") orelse return null;
        const art_obj = artifact_entry.object;

        const lib_path = try allocator.dupe(u8, (art_obj.get("path") orelse return null).string);
        errdefer allocator.free(lib_path);
        const lib_url = if (art_obj.get("url")) |u|
            try allocator.dupe(u8, u.string)
        else
            try allocator.dupe(u8, "");
        errdefer allocator.free(lib_url);
        const lib_sha1 = if (art_obj.get("sha1")) |s|
            try allocator.dupe(u8, s.string)
        else
            try allocator.dupe(u8, "");
        errdefer allocator.free(lib_sha1);
        const lib_size: u64 = if (art_obj.get("size")) |s| @as(u64, @intCast(s.integer)) else 0;

        const lib_name = if (lib_obj.get("name")) |n|
            try allocator.dupe(u8, n.string)
        else
            try allocator.dupe(u8, lib_path);
        errdefer allocator.free(lib_name);

        return Library{
            .allocator = allocator,
            .name = lib_name,
            .path = lib_path,
            .url = lib_url,
            .sha1 = lib_sha1,
            .size = lib_size,
        };
    }
    return null;
}

pub fn parseLibraryMaven(allocator: std.mem.Allocator, lib_obj: std.json.ObjectMap) !?Library {
    const name_val = lib_obj.get("name") orelse return null;
    const lib_name = try allocator.dupe(u8, name_val.string);
    errdefer allocator.free(lib_name);
    const lib_path = try VersionPackage.mavenToPath(allocator, name_val.string);
    errdefer allocator.free(lib_path);

    const lib_url = blk: {
        if (lib_obj.get("downloads")) |downloads_entry| {
            if (downloads_entry.object.get("artifact")) |art| {
                if (art.object.get("url")) |u| {
                    break :blk try allocator.dupe(u8, u.string);
                }
            }
        }
        if (lib_obj.get("url")) |u| {
            const base_url = u.string;
            if (base_url.len > 0) {
                if (std.mem.endsWith(u8, base_url, "/")) {
                    break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ base_url, lib_path });
                } else {
                    break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_url, lib_path });
                }
            }
        }
        break :blk try allocator.dupe(u8, lib_path);
    };
    errdefer allocator.free(lib_url);
    const lib_sha1 = if (lib_obj.get("sha1")) |s| try allocator.dupe(u8, s.string) else try allocator.dupe(u8, "");
    errdefer allocator.free(lib_sha1);
    const lib_size: u64 = if (lib_obj.get("size")) |s| @as(u64, @intCast(s.integer)) else 0;

    return Library{
        .allocator = allocator,
        .name = lib_name,
        .path = lib_path,
        .url = lib_url,
        .sha1 = lib_sha1,
        .size = lib_size,
    };
}

fn parseLibraryClassifiers(allocator: std.mem.Allocator, lib_obj: std.json.ObjectMap, base_name: []const u8) ![]Library {
    const downloads_entry = (lib_obj.get("downloads") orelse return &[_]Library{}).object;
    const classifiers_entry = (downloads_entry.get("classifiers") orelse return &[_]Library{}).object;

    var result = try std.ArrayList(Library).initCapacity(allocator, classifiers_entry.count());
    errdefer {
        for (result.items) |*lib| lib.deinit();
        result.deinit(allocator);
    }

    var iter = classifiers_entry.iterator();
    while (iter.next()) |entry| {
        const classifier = entry.key_ptr.*;
        const art_obj = entry.value_ptr.*;
        if (art_obj != .object) continue;

        const ao = art_obj.object;

        const artifact_path = try allocator.dupe(u8, (ao.get("path") orelse continue).string);
        errdefer allocator.free(artifact_path);
        const artifact_url = try allocator.dupe(u8, (ao.get("url") orelse continue).string);
        errdefer allocator.free(artifact_url);
        const artifact_sha1 = try allocator.dupe(u8, (ao.get("sha1") orelse continue).string);
        errdefer allocator.free(artifact_sha1);
        const artifact_size: u64 = if (ao.get("size")) |s| @as(u64, @intCast(s.integer)) else 0;

        const classifier_name = if (base_name.len > 0)
            try std.fmt.allocPrint(allocator, "{s}:{s}", .{ base_name, classifier })
        else
            try allocator.dupe(u8, classifier);
        errdefer allocator.free(classifier_name);

        try result.append(allocator, Library{
            .allocator = allocator,
            .name = classifier_name,
            .path = artifact_path,
            .url = artifact_url,
            .sha1 = artifact_sha1,
            .size = artifact_size,
        });
    }

    return result.toOwnedSlice(allocator);
}

fn isArtifactDuplicate(a_path: []const u8, b_path: []const u8) bool {
    const a_last_slash = std.mem.lastIndexOfScalar(u8, a_path, '/') orelse return false;
    const b_last_slash = std.mem.lastIndexOfScalar(u8, b_path, '/') orelse return false;

    const a_dir = a_path[0..a_last_slash];
    const a_ver_slash = std.mem.lastIndexOfScalar(u8, a_dir, '/') orelse return false;
    const a_base = a_dir[0..a_ver_slash];
    const a_ver = a_dir[a_ver_slash + 1..];
    const a_jar = a_path[a_last_slash + 1..];

    const b_dir = b_path[0..b_last_slash];
    const b_ver_slash = std.mem.lastIndexOfScalar(u8, b_dir, '/') orelse return false;
    const b_base = b_dir[0..b_ver_slash];
    const b_ver = b_dir[b_ver_slash + 1..];
    const b_jar = b_path[b_last_slash + 1..];

    if (!std.mem.eql(u8, a_base, b_base)) return false;

    const a_no_ext = if (std.mem.endsWith(u8, a_jar, ".jar")) a_jar[0..a_jar.len - 4] else a_jar;
    const b_no_ext = if (std.mem.endsWith(u8, b_jar, ".jar")) b_jar[0..b_jar.len - 4] else b_jar;

    const a_ver_pos = std.mem.indexOf(u8, a_no_ext, a_ver) orelse return false;
    const b_ver_pos = std.mem.indexOf(u8, b_no_ext, b_ver) orelse return false;

    const a_before = a_no_ext[0..a_ver_pos];
    const a_after = a_no_ext[a_ver_pos + a_ver.len ..];
    const b_before = b_no_ext[0..b_ver_pos];
    const b_after = b_no_ext[b_ver_pos + b_ver.len ..];

    const a_before_trim = if (a_before.len > 0 and a_before[a_before.len - 1] == '-') a_before[0..a_before.len - 1] else a_before;
    const b_before_trim = if (b_before.len > 0 and b_before[b_before.len - 1] == '-') b_before[0..b_before.len - 1] else b_before;
    if (!std.mem.eql(u8, a_before_trim, b_before_trim)) return false;

    const a_after_trim = if (a_after.len > 0 and a_after[0] == '-') a_after[1..] else a_after;
    const b_after_trim = if (b_after.len > 0 and b_after[0] == '-') b_after[1..] else b_after;
    return std.mem.eql(u8, a_after_trim, b_after_trim);
}

fn mergeArgs(allocator: std.mem.Allocator, base: []const []const u8, extra: []const []const u8) ![]const []const u8 {
    var result = try std.ArrayList([]const u8).initCapacity(allocator, base.len + extra.len);
    errdefer {
        for (result.items) |a| allocator.free(a);
        result.deinit(allocator);
    }
    for (base) |a| try result.append(allocator, try allocator.dupe(u8, a));
    for (extra) |a| try result.append(allocator, try allocator.dupe(u8, a));
    return result.toOwnedSlice(allocator);
}

fn parseJsonBody(allocator: std.mem.Allocator, body: []const u8) !VersionPackage {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const id = try allocator.dupe(u8, (root.object.get("id") orelse return error.InvalidJsonFormat).string);
    errdefer allocator.free(id);

    const vtype = if (root.object.get("type")) |t|
        try allocator.dupe(u8, t.string)
    else
        try allocator.dupe(u8, "release");
    errdefer allocator.free(vtype);

    var client_artifact: ?VersionPackage.Downloads.DownloadArtifact = null;
    if (root.object.get("downloads")) |downloads_obj| {
        if (downloads_obj.object.get("client")) |client_obj| {
            const c = client_obj.object;
            const c_url = try allocator.dupe(u8, (c.get("url") orelse return error.InvalidJsonFormat).string);
            errdefer allocator.free(c_url);
            const c_sha1 = try allocator.dupe(u8, (c.get("sha1") orelse return error.InvalidJsonFormat).string);
            errdefer allocator.free(c_sha1);
            const c_size: u64 = if (c.get("size")) |s| @as(u64, @intCast(s.integer)) else 0;

            client_artifact = VersionPackage.Downloads.DownloadArtifact{
                .url = c_url,
                .sha1 = c_sha1,
                .size = c_size,
            };
        }
    }

    var libraries = try std.ArrayList(Library).initCapacity(allocator, 16);
    errdefer {
        for (libraries.items) |*lib| lib.deinit();
        libraries.deinit(allocator);
    }

    if (root.object.get("libraries")) |libs_array| {
        for (libs_array.array.items) |lib_item| {
            const lib_obj = lib_item.object;
            if (!rulesAllow(lib_obj)) continue;

            const base_name = if (lib_obj.get("name")) |n| n.string else "";

            var lib = try parseLibraryNormal(allocator, lib_obj) orelse
                try parseLibraryMaven(allocator, lib_obj) orelse
                continue;

            errdefer lib.deinit();
            try libraries.append(allocator, lib);

            const classifier_libs = try parseLibraryClassifiers(allocator, lib_obj, base_name);
            var classifier_appended: usize = 0;
            errdefer {
                for (classifier_libs[classifier_appended..]) |*cl| cl.deinit();
                allocator.free(classifier_libs);
            }
            for (classifier_libs) |cl| {
                try libraries.append(allocator, cl);
                classifier_appended += 1;
            }
            allocator.free(classifier_libs);
        }
    }

    var asset_index: ?AssetIndex = null;
    if (root.object.get("assetIndex")) |ai_obj| {
        const ai = ai_obj.object;
        const ai_id = try allocator.dupe(u8, (ai.get("id") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(ai_id);
        const ai_url = try allocator.dupe(u8, (ai.get("url") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(ai_url);
        const ai_sha1 = try allocator.dupe(u8, (ai.get("sha1") orelse return error.InvalidJsonFormat).string);
        errdefer allocator.free(ai_sha1);

        const ai_size: u64 = if (ai.get("size")) |s| @as(u64, @intCast(s.integer)) else 0;
        const ai_total_size: u64 = if (ai.get("totalSize")) |s| @as(u64, @intCast(s.integer)) else 0;

        asset_index = AssetIndex{
            .allocator = allocator,
            .id = ai_id,
            .url = ai_url,
            .sha1 = ai_sha1,
            .size = ai_size,
            .total_size = ai_total_size,
        };
    }

    const main_class = if (root.object.get("mainClass")) |mc|
        try allocator.dupe(u8, mc.string)
    else
        null;
    errdefer if (main_class) |mc| allocator.free(mc);

    const jvm_args = if (root.object.get("arguments")) |args_obj|
        try parseArgsArray(allocator, args_obj.object.get("jvm"))
    else
        &[_][]const u8{};
    errdefer {
        for (jvm_args) |a| allocator.free(a);
        allocator.free(jvm_args);
    }

    const game_args = if (root.object.get("arguments")) |args_obj|
        try parseArgsArray(allocator, args_obj.object.get("game"))
    else if (root.object.get("minecraftArguments")) |mc_args|
        try splitMinecraftArgs(allocator, mc_args.string)
    else
        &[_][]const u8{};
    errdefer {
        for (game_args) |a| allocator.free(a);
        allocator.free(game_args);
    }

    const java_version: ?u32 = if (root.object.get("javaVersion")) |jv|
        @as(u32, @intCast((jv.object.get("majorVersion") orelse return error.InvalidJsonFormat).integer))
    else
        null;

    const inherits_from: ?[]const u8 = if (root.object.get("inheritsFrom")) |ifrom|
        try allocator.dupe(u8, ifrom.string)
    else
        null;
    errdefer if (inherits_from) |ifrom| allocator.free(ifrom);

    return VersionPackage{
        .allocator = allocator,
        .id = id,
        .type = vtype,
        .downloads = .{ .client = client_artifact },
        .libraries = try libraries.toOwnedSlice(allocator),
        .asset_index = asset_index,
        .main_class = main_class,
        .jvm_args = jvm_args,
        .game_args = game_args,
        .java_version = java_version,
        .inherits_from = inherits_from,
    };
}

fn currentOSName() []const u8 {
    return switch (builtin.target.os.tag) {
        .windows => "windows",
        .macos => "osx",
        .linux => "linux",
        else => "",
    };
}

fn currentArchName() ?[]const u8 {
    return switch (builtin.cpu.arch) {
        .x86 => "x86",
        else => null,
    };
}

fn rulesAllow(obj: std.json.ObjectMap) bool {
    const rules_array = obj.get("rules") orelse return true;

    var allowed = false;
    for (rules_array.array.items) |rule_item| {
        const rule = rule_item.object;
        const os_entry = rule.get("os");
        const matches = if (os_entry) |os| blk: {
            const os_obj = os.object;
            const expected_name = os_obj.get("name") orelse break :blk true;
            if (!std.mem.eql(u8, expected_name.string, currentOSName())) break :blk false;
            if (os_obj.get("arch")) |arch_val| {
                const expected_arch = arch_val.string;
                const our_arch = currentArchName() orelse break :blk false;
                break :blk std.mem.eql(u8, expected_arch, our_arch);
            }
            break :blk true;
        } else true;

        if (matches) {
            const action = (rule.get("action") orelse continue).string;
            allowed = std.mem.eql(u8, action, "allow");
        }
    }

    return allowed;
}

fn parseArgsArray(allocator: std.mem.Allocator, maybe_array: ?std.json.Value) ![]const []const u8 {
    var result = try std.ArrayList([]const u8).initCapacity(allocator, 4);
    const arr = maybe_array orelse return try result.toOwnedSlice(allocator);
    errdefer {
        for (result.items) |a| allocator.free(a);
        result.deinit(allocator);
    }

    for (arr.array.items) |item| {
        switch (item) {
            .string => |s| {
                const duped = try allocator.dupe(u8, s);
                errdefer allocator.free(duped);
                try result.append(allocator, duped);
            },
            .object => |obj| {
                if (!rulesAllow(obj)) continue;
                const value = obj.get("value") orelse continue;
                switch (value) {
                    .string => |s| {
                        const duped = try allocator.dupe(u8, s);
                        errdefer allocator.free(duped);
                        try result.append(allocator, duped);
                    },
                    .array => |inner_arr| {
                        for (inner_arr.items) |val_item| {
                            if (val_item != .string) continue;
                            const duped = try allocator.dupe(u8, val_item.string);
                            errdefer allocator.free(duped);
                            try result.append(allocator, duped);
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    return result.toOwnedSlice(allocator);
}

fn splitMinecraftArgs(allocator: std.mem.Allocator, args_str: []const u8) ![]const []const u8 {
    var result = try std.ArrayList([]const u8).initCapacity(allocator, 16);
    errdefer {
        for (result.items) |a| allocator.free(a);
        result.deinit(allocator);
    }

    var it = std.mem.tokenizeScalar(u8, args_str, ' ');
    while (it.next()) |token| {
        const duped = try allocator.dupe(u8, token);
        errdefer allocator.free(duped);
        try result.append(allocator, duped);
    }

    return result.toOwnedSlice(allocator);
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

test "mavenToPath - basic" {
    const a = std.testing.allocator;
    const result = try VersionPackage.mavenToPath(a, "net.fabricmc:fabric-loader:0.16.10");
    defer a.free(result);
    try std.testing.expectEqualStrings("net/fabricmc/fabric-loader/0.16.10/fabric-loader-0.16.10.jar", result);
}

// test "mavenToPath - with classifier" {
//     const a = std.testing.allocator;
//     const result = try VersionPackage.mavenToPath(a, "net.neoforged:neoforge:21.5.75:universal");
//     defer a.free(result);
//     try std.testing.expectEqualStrings("net/neoforged/neoforge/21.5.75/neoforge-21.5.75-universal.jar", result);
// }

// test "isArtifactDuplicate - exact same path" {
//     const a = "net/neoforged/neoforge/21.5.75/neoforge-21.5.75.jar";
//     const b = "net/neoforged/neoforge/21.5.75/neoforge-21.5.75.jar";
//     try std.testing.expect(isArtifactDuplicate(a, b));
// }

// test "isArtifactDuplicate - same artifact different classifier" {
//     const a = "net/neoforged/neoforge/21.5.75/neoforge-21.5.75-client.jar";
//     const b = "net/neoforged/neoforge/21.5.75/neoforge-21.5.75-server.jar";
//     try std.testing.expect(!isArtifactDuplicate(a, b));
// }

test "isArtifactDuplicate - different artifact" {
    const a = "com/google/gson/gson/2.11.0/gson-2.11.0.jar";
    const b = "com/google/guava/guava/33.2.0-jre/guava-33.2.0-jre.jar";
    try std.testing.expect(!isArtifactDuplicate(a, b));
}

test "isArtifactDuplicate - same artifact different version" {
    const a = "com/google/gson/gson/2.10.1/gson-2.10.1.jar";
    const b = "com/google/gson/gson/2.11.0/gson-2.11.0.jar";
    try std.testing.expect(isArtifactDuplicate(a, b));
}

test "mavenToPath - invalid (missing fields)" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidMavenCoordinate, VersionPackage.mavenToPath(a, "invalid"));
}
