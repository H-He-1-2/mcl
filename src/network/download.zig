const std = @import("std");
const Sha1 = std.crypto.hash.Sha1;
const mirror = @import("../core/mirror.zig");
const package = @import("../version/package.zig");
const assets = @import("assets.zig");

const log = std.log.scoped(.download);

pub const Sha1Mismatch = error.Sha1Mismatch;

pub const DownloadTask = struct {
    url: []const u8,
    path: []const u8,
    sha1: []const u8,
};

// ── single-file download (kept for client.jar) ──

fn downloadInner(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    target_path: []const u8,
    expected_sha1_hex: []const u8,
) !void {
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
    var reader_buf: [1024]u8 = undefined;
    var data_buf: [8192]u8 = undefined;

    var req = try client.request(.GET, uri, .{});
    defer req.deinit();

    try req.sendBodiless();
    var response = try req.receiveHead(&redirect_buf);

    if (response.head.status != .ok) return error.HttpRequestFailed;

    const file = try std.Io.Dir.cwd().createFile(io, target_path, .{});
    var sha1 = Sha1.init(.{});
    var sha1_ok = false;
    defer {
        file.close(io);
        if (!sha1_ok) {
            std.Io.Dir.deleteFileAbsolute(io, target_path) catch {};
        }
    }

    const reader = response.reader(&reader_buf);
    while (true) {
        const n = reader.readSliceShort(&data_buf) catch |err| switch (err) {
            else => |e| return e,
        };
        if (n == 0) break;
        sha1.update(data_buf[0..n]);
        try file.writeStreamingAll(io, data_buf[0..n]);
    }

    sha1_ok = true;

    if (expected_sha1_hex.len > 0) {
        var expected: [20]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, expected_sha1_hex);
        const computed = sha1.finalResult();
        if (!std.mem.eql(u8, &computed, &expected)) {
            sha1_ok = false;
            return error.Sha1Mismatch;
        }
    }
}

pub fn downloadFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    target_path: []const u8,
    expected_sha1_hex: []const u8,
) !void {
    if (std.mem.startsWith(u8, url, "https://")) {
        var retries: u3 = 3;
        while (retries > 0) : (retries -= 1) {
            if (downloadInner(allocator, io, url, target_path, expected_sha1_hex)) {
                return;
            } else |_| {
                if (retries > 1)
                    std.Io.sleep(io, .fromMilliseconds(500), .real) catch {};
            }
        }
        std.Io.sleep(io, .fromMilliseconds(200), .real) catch {};
        const http_url = try std.fmt.allocPrint(allocator, "http://{s}", .{url["https://".len..]});
        defer allocator.free(http_url);
        return downloadInner(allocator, io, http_url, target_path, expected_sha1_hex);
    }
    return downloadInner(allocator, io, url, target_path, expected_sha1_hex);
}

// ── SHA1 helpers ──

fn sha1OfFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[20]u8 {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(data);
    var sha1 = Sha1.init(.{});
    sha1.update(data);
    return sha1.finalResult();
}

pub fn verifySha1File(allocator: std.mem.Allocator, io: std.Io, path: []const u8, expected_hex: []const u8) bool {
    const actual = sha1OfFile(allocator, io, path) catch return false;
    const actual_hex = actual orelse return false;
    var expected: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, expected_hex) catch return false;
    return std.mem.eql(u8, &actual_hex, &expected);
}

fn ensureParentDir(io: std.Io, full_path: []const u8) !void {
    const parent = std.fs.path.dirname(full_path) orelse return;
    try std.Io.Dir.cwd().createDirPath(io, parent);
}

// ── task builders ──

pub fn buildLibraryTasks(arena: std.mem.Allocator, libraries: []const package.Library, mc_root: []const u8) ![]DownloadTask {
    var tasks = try std.ArrayList(DownloadTask).initCapacity(arena, libraries.len);
    errdefer {
        for (tasks.items) |*t| {
            arena.free(t.url);
            arena.free(t.path);
            arena.free(t.sha1);
        }
        tasks.deinit(arena);
    }

    for (libraries) |lib| {
        if (lib.url.len == 0 or (!std.mem.startsWith(u8, lib.url, "http://") and !std.mem.startsWith(u8, lib.url, "https://"))) {
            log.warn("skipping library with no valid URL: {s}", .{lib.name});
            continue;
        }

        const lib_url = try mirror.translateUrl(arena, lib.url);
        errdefer arena.free(lib_url);

        const target_path = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "libraries", lib.path });
        errdefer arena.free(target_path);

        const sha1_dup = try arena.dupe(u8, lib.sha1);
        errdefer arena.free(sha1_dup);

        try tasks.append(arena, DownloadTask{
            .url = lib_url,
            .path = target_path,
            .sha1 = sha1_dup,
        });
    }

    return tasks.toOwnedSlice(arena);
}

pub fn buildAssetTasks(arena: std.mem.Allocator, asset_data: *const assets.AssetIndexData, mc_root: []const u8) ![]DownloadTask {
    var tasks = try std.ArrayList(DownloadTask).initCapacity(arena, asset_data.entries.len);
    errdefer {
        for (tasks.items) |*t| {
            arena.free(t.url);
            arena.free(t.path);
            arena.free(t.sha1);
        }
        tasks.deinit(arena);
    }

    for (asset_data.entries) |entry| {
        const subdir = entry.hash[0..2];
        const target_dir = try std.fs.path.join(arena, &[_][]const u8{ mc_root, "assets", "objects", subdir });
        const target_path = try std.fs.path.join(arena, &[_][]const u8{ target_dir, entry.hash });
        const official_url = try std.fmt.allocPrint(arena, "https://resources.download.minecraft.net/{s}/{s}", .{ subdir, entry.hash });
        const asset_url = try mirror.translateUrl(arena, official_url);
        const hash_dup = try arena.dupe(u8, entry.hash);

        try tasks.append(arena, DownloadTask{
            .url = asset_url,
            .path = target_path,
            .sha1 = hash_dup,
        });
    }

    return tasks.toOwnedSlice(arena);
}

// ── parallel download ──

const max_task_retries: u3 = 3;

const ParallelContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    next_idx: std.atomic.Value(usize),
    completed: std.atomic.Value(usize),
    failed: std.atomic.Value(usize),
    tasks: []const DownloadTask,
    total: usize,
};

fn downloadOne(
    allocator: std.mem.Allocator,
    io: std.Io,
    task: DownloadTask,
) bool {
    ensureParentDir(io, task.path) catch return false;

    var retries: u3 = max_task_retries;
    var delay_ms: u64 = 500;

    while (retries > 0) : (retries -= 1) {
        if (retries < max_task_retries) {
            std.Io.sleep(io, .fromMilliseconds(@as(i64, @intCast(delay_ms))), .real) catch {};
            delay_ms *= 2;
        }
        if (downloadFile(allocator, io, task.url, task.path, task.sha1)) {
            return true;
        } else |_| {
            std.Io.Dir.deleteFileAbsolute(io, task.path) catch {};
            continue;
        }
    }
    return false;
}

fn workerFn(ctx: *ParallelContext) void {
    while (true) {
        const idx = ctx.next_idx.fetchAdd(1, .acquire);
        if (idx >= ctx.total) return;

        const task = ctx.tasks[idx];

        if (verifySha1File(ctx.allocator, ctx.io, task.path, task.sha1)) {
            const c = ctx.completed.fetchAdd(1, .release) + 1;
            if (c == ctx.total or c % 50 == 0) {
                std.debug.print("  ... progress: {d}/{d} ({d}%)\n", .{ c, ctx.total, @as(u64, @intCast(c * 100 / ctx.total)) });
            }
            continue;
        }

        if (downloadOne(ctx.allocator, ctx.io, task)) {
            const c = ctx.completed.fetchAdd(1, .release) + 1;
            if (c == ctx.total or c % 50 == 0) {
                std.debug.print("  ... progress: {d}/{d} ({d}%)\n", .{ c, ctx.total, @as(u64, @intCast(c * 100 / ctx.total)) });
            }
        } else {
            _ = ctx.failed.fetchAdd(1, .release);
            std.debug.print("  ... task {d} failed after retries: {s}\n", .{ idx, task.path });
        }
    }
}

pub fn downloadParallel(allocator: std.mem.Allocator, io: std.Io, tasks: []const DownloadTask, thread_count: u32) !void {
    const n = @min(thread_count, @as(u32, @intCast(tasks.len)));
    if (n == 0) return;

    const total = tasks.len;
    if (total > 0) std.debug.print("  ... downloading {d} files with {d} threads\n", .{ total, n });

    var ctx = ParallelContext{
        .allocator = allocator,
        .io = io,
        .next_idx = std.atomic.Value(usize).init(0),
        .completed = std.atomic.Value(usize).init(0),
        .failed = std.atomic.Value(usize).init(0),
        .tasks = tasks,
        .total = total,
    };

    var threads = try allocator.alloc(std.Thread, n);
    defer allocator.free(threads);

    var spawned: usize = 0;
    errdefer for (0..spawned) |i| threads[i].join();

    for (0..n) |i| {
        threads[i] = try std.Thread.spawn(.{}, workerFn, .{&ctx});
        spawned += 1;
    }

    for (0..n) |i| {
        threads[i].join();
    }

    const done = ctx.completed.load(.acquire);
    const failures = ctx.failed.load(.acquire);

    std.debug.print("  ... {d}/{d} complete", .{ done, total });
    if (failures > 0) {
        std.debug.print(", {d} failed\n", .{failures});
        return error.DownloadFailed;
    }
    std.debug.print("\n", .{});
}
