const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("version/manifest.zig");
const package = @import("version/package.zig");
const fs = @import("core/fs.zig");
const config_mod = @import("core/config.zig");
const download = @import("network/download.zig");
const assets = @import("network/assets.zig");
const mirror = @import("core/mirror.zig");
const launcher_args = @import("launcher/args.zig");
const launcher_process = @import("launcher/process.zig");
const launcher_natives = @import("launcher/natives.zig");
const java = @import("launcher/java.zig");
const loader = @import("loader/mod.zig");

const log = std.log.scoped(.main);

fn initThreaded(allocator: std.mem.Allocator) std.Io.Threaded {
    if (comptime builtin.target.os.tag == .windows) {
        return std.Io.Threaded.init(allocator, .{
            .environ = .{ .block = .global },
        });
    } else if (comptime builtin.link_libc) {
        const env_ptr = @as([*:null]?[*:0]u8, std.c.environ);
        const env_len = std.mem.len(env_ptr);
        const env_slice: [:null]const ?[*:0]const u8 = @ptrCast(env_ptr[0..env_len :null]);
        return std.Io.Threaded.init(allocator, .{
            .environ = .{ .block = .{ .slice = env_slice } },
        });
    }
    return std.Io.Threaded.init(allocator, .{});
}

fn printLaunchUsage() void {
    std.debug.print(
        \\Usage: mcl launch <version_id> [options]
        \\
        \\Options:
        \\  offline                        Launch in offline mode
        \\  --width <W>                    Set resolution width (default: 854)
        \\  --height <H>                   Set resolution height (default: 480)
        \\  --memory <size>                JVM memory (default: 4G, from mcl.json)
        \\  --jvm-args-override <args>     Override default JVM args (quoted, space-separated)
        \\
    , .{});
}

fn printUsage() void {
    const usage =
        \\Usage: mcl <command>
        \\
        \\Commands:
        \\  install      <version>  Download a Minecraft version
        \\  install-loader <type> <mc_version> [loader_version]
        \\                          Install Fabric/Quilt mod loader
        \\  launch       <version>  Launch a Minecraft version
        \\
    ;
    std.debug.print(usage, .{});
}

fn runInstall(allocator: std.mem.Allocator, version_id: []const u8) !void {
    var threaded = initThreaded(allocator);
    defer threaded.deinit();
    const io = threaded.io();

    const root = try fs.getMinecraftRoot(allocator);
    defer allocator.free(root);

    var m = try manifest.Manifest.fetch(allocator, io);
    defer m.deinit();

    const maybe_ver = if (std.mem.eql(u8, version_id, "latest"))
        m.getLatestRelease()
    else
        m.getVersion(version_id);
    const ver = maybe_ver orelse {
        std.debug.print("install: version not found: {s}\n", .{version_id});
        return error.VersionNotFound;
    };

    const version_url = try mirror.translateUrl(allocator, ver.url);
    defer allocator.free(version_url);

    const versions_dir = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions" });
    defer allocator.free(versions_dir);

    var pkg = try package.VersionPackage.fetch(allocator, io, version_url, versions_dir);
    defer pkg.deinit();

    const client_info = pkg.downloads.client orelse {
        std.debug.print("no client artifact for {s}\n", .{pkg.id});
        return;
    };

    const jar_dir = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions", pkg.id });
    defer allocator.free(jar_dir);
    try fs.ensureDir(io, jar_dir);

    const jar_filename = try std.fmt.allocPrint(allocator, "{s}.jar", .{pkg.id});
    defer allocator.free(jar_filename);
    const jar_path = try std.fs.path.join(allocator, &[_][]const u8{ jar_dir, jar_filename });
    defer allocator.free(jar_path);

    if (!download.verifySha1File(allocator, io, jar_path, client_info.sha1)) {
        const client_url = try mirror.translateUrl(allocator, client_info.url);
        defer allocator.free(client_url);
        try download.downloadFile(allocator, io, client_url, jar_path, client_info.sha1);
        std.debug.print("client.jar saved: {s}\n", .{jar_path});
    } else {
        std.debug.print("client.jar up to date: {s}\n", .{jar_path});
    }

    {
        var task_arena = std.heap.ArenaAllocator.init(allocator);
        defer task_arena.deinit();
        const lib_tasks = try download.buildLibraryTasks(task_arena.allocator(), pkg.libraries, root);
        try download.downloadParallel(std.heap.smp_allocator, io, lib_tasks, 4);
    }

    if (pkg.asset_index) |ai| {
        const ai_url = try mirror.translateUrl(allocator, ai.url);
        defer allocator.free(ai_url);
        const ai_body = try assets.fetchAssetIndexBody(allocator, io, ai_url);
        defer allocator.free(ai_body);

        const indexes_dir = try std.fs.path.join(allocator, &[_][]const u8{ root, "assets", "indexes" });
        defer allocator.free(indexes_dir);
        try fs.ensureDir(io, indexes_dir);
        const ai_filename = try std.fmt.allocPrint(allocator, "{s}.json", .{ai.id});
        defer allocator.free(ai_filename);
        const ai_path = try std.fs.path.join(allocator, &[_][]const u8{ indexes_dir, ai_filename });
        defer allocator.free(ai_path);
        {
            const f = try std.Io.Dir.cwd().createFile(io, ai_path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, ai_body);
        }

        var asset_data = try assets.parseAssetIndexBody(allocator, ai_body);
        defer asset_data.deinit();
        var task_arena = std.heap.ArenaAllocator.init(allocator);
        defer task_arena.deinit();
        const asset_tasks = try download.buildAssetTasks(task_arena.allocator(), &asset_data, root);
        try download.downloadParallel(std.heap.smp_allocator, io, asset_tasks, 4);
    } else {
        std.debug.print("no asset index for version {s}\n", .{pkg.id});
    }

    std.debug.print("install complete for {s}\n", .{pkg.id});
}

fn findBundledJava(allocator: std.mem.Allocator, io: std.Io, root: []const u8) ?[]const u8 {
    const runtime_dirs = [_][]const u8{
        "java-runtime-iota",
        "java-runtime-gamma",
        "java-runtime-delta",
        "java-runtime-beta",
        "java-runtime-alpha",
        "java-runtime-epsilon",
    };
    const java_exe = if (builtin.target.os.tag == .windows) "bin/java.exe" else "bin/java";

    for (runtime_dirs) |dir| {
        const full_path = std.fs.path.join(allocator, &[_][]const u8{ root, "runtime", dir, java_exe }) catch continue;
        std.Io.Dir.cwd().access(io, full_path, .{}) catch {
            allocator.free(full_path);
            continue;
        };
        return full_path;
    }
    return null;
}

fn loadLocalVersion(allocator: std.mem.Allocator, io: std.Io, root: []const u8, version_id: []const u8) !?package.VersionPackage {
    const json_path = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions", version_id, version_id });
    defer allocator.free(json_path);
    const json_path_with_ext = try std.fmt.allocPrint(allocator, "{s}.json", .{json_path});
    defer allocator.free(json_path_with_ext);

    std.Io.Dir.cwd().access(io, json_path_with_ext, .{}) catch return null;

    var p = package.VersionPackage.fromFile(allocator, io, json_path_with_ext) catch |err| {
        log.warn("failed to parse local version json: {}", .{err});
        return null;
    };
    errdefer p.deinit();
    return p;
}

fn runLaunch(allocator: std.mem.Allocator, version_id: []const u8, launch_opts: []const []const u8) !void {
    var opt_width: ?[]const u8 = null;
    var opt_height: ?[]const u8 = null;
    var opt_memory: ?[]const u8 = null;
    var opt_jvm_override: ?[]const u8 = null;
    var offline_mode = false;

    {
        var i: usize = 0;
        while (i < launch_opts.len) : (i += 1) {
            const opt = launch_opts[i];
            if (std.mem.eql(u8, opt, "offline")) {
                offline_mode = true;
            } else if (std.mem.eql(u8, opt, "--width")) {
                i += 1;
                if (i >= launch_opts.len) {
                    std.debug.print("error: --width requires a value\n", .{});
                    return error.MissingValue;
                }
                opt_width = launch_opts[i];
            } else if (std.mem.eql(u8, opt, "--height")) {
                i += 1;
                if (i >= launch_opts.len) {
                    std.debug.print("error: --height requires a value\n", .{});
                    return error.MissingValue;
                }
                opt_height = launch_opts[i];
            } else if (std.mem.eql(u8, opt, "--memory")) {
                i += 1;
                if (i >= launch_opts.len) {
                    std.debug.print("error: --memory requires a value\n", .{});
                    return error.MissingValue;
                }
                opt_memory = launch_opts[i];
            } else if (std.mem.eql(u8, opt, "--jvm-args-override")) {
                i += 1;
                if (i >= launch_opts.len) {
                    std.debug.print("error: --jvm-args-override requires a value\n", .{});
                    return error.MissingValue;
                }
                opt_jvm_override = launch_opts[i];
            } else if (!std.mem.startsWith(u8, opt, "--") and !std.mem.eql(u8, opt, "offline")) {
                std.debug.print("warning: unknown launch option: {s}\n", .{opt});
            }
        }
    }

    var threaded = initThreaded(allocator);
    defer threaded.deinit();
    const io = threaded.io();

    const root = try fs.getMinecraftRoot(allocator);
    defer allocator.free(root);

    var cfg = try config_mod.Config.load(allocator, io, root);
    defer cfg.deinit(allocator);

    // --- prefer bundled Java runtime ---
    const java_path = if (findBundledJava(allocator, io, root)) |path| path else blk: {
        const duped = try allocator.dupe(u8, cfg.java_path);
        break :blk duped;
    };
    defer allocator.free(java_path);

    // --- use offline credentials ---
    std.debug.print("using offline mode\n", .{});

    // --- display check (Linux/X11) ---
    if (builtin.target.os.tag == .linux) {
        const display_ptr = std.c.getenv("DISPLAY");
        if (display_ptr == null or std.mem.sliceTo(display_ptr.?, 0).len == 0) {
            std.debug.print("error: DISPLAY environment variable is not set. Minecraft requires an X server.\n", .{});
            std.debug.print("  On WSL2, install a Windows X server (VcXsrv, Xming) and run: export DISPLAY=$(hostname).local:0\n", .{});
            return error.DisplayMissing;
        }
    }

    // --- java pre-check ---
    const java_version = java.checkJavaVersion(allocator, io, java_path) catch |err| {
        std.debug.print("java check failed: {}\n", .{err});
        std.debug.print("  java path: {s}\n", .{java_path});
        return error.JavaNotFound;
    };
    log.debug("java major version: {d}", .{java_version});

    // --- resolve version (local file first, then manifest) ---
    var pkg = if (try loadLocalVersion(allocator, io, root, version_id)) |local_pkg| blk: {
        std.debug.print("using cached version: {s}\n", .{version_id});
        break :blk local_pkg;
    } else if (offline_mode) {
        std.debug.print("version not cached locally and offline mode: {s}\n", .{version_id});
        return error.VersionNotFound;
    } else blk: {
        var m = try manifest.Manifest.fetch(allocator, io);
        defer m.deinit();

        const maybe_ver = if (std.mem.eql(u8, version_id, "latest"))
            m.getLatestRelease()
        else
            m.getVersion(version_id);
        const ver = maybe_ver orelse {
            std.debug.print("launch: version not found: {s}\n", .{version_id});
            return error.VersionNotFound;
        };

        const version_url = try mirror.translateUrl(allocator, ver.url);
        defer allocator.free(version_url);

        var p = try package.VersionPackage.fetch(allocator, io, version_url, null);
        errdefer p.deinit();
        break :blk p;
    };
    defer pkg.deinit();

    // --- java version check ---
    if (pkg.java_version) |required| {
        if (java_version < required) {
            std.debug.print("error: Minecraft {s} requires Java {d}+, but found Java {d}\n", .{ pkg.id, required, java_version });
            std.debug.print("  please set java_path in mcl.json to a Java {d}+ binary\n", .{required});
            return error.JavaTooOld;
        }
    }

    // --- check client.jar ---
    const jar_filename = try std.fmt.allocPrint(allocator, "{s}.jar", .{pkg.id});
    defer allocator.free(jar_filename);
    const jar_path = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions", pkg.id, jar_filename });
    defer allocator.free(jar_path);

    {
        const jar_file = std.Io.Dir.cwd().openFile(io, jar_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("client.jar not found for {s}. run 'mcl install {s}' first.\n", .{ pkg.id, version_id });
                return error.ClientJarMissing;
            },
            else => |e| return e,
        };
        jar_file.close(io);
    }

    // --- extract natives ---
    const natives_name = try std.fmt.allocPrint(allocator, "{s}-natives", .{pkg.id});
    defer allocator.free(natives_name);
    const natives_dir = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions", pkg.id, natives_name });
    defer allocator.free(natives_dir);
    try launcher_natives.extractNatives(allocator, io, pkg.libraries, root, natives_dir);

    // --- assemble & launch ---
    var launch_arena = std.heap.ArenaAllocator.init(allocator);
    defer launch_arena.deinit();
    const launch_alloc = launch_arena.allocator();

    const mem_value = opt_memory orelse cfg.jvm_memory;

    const assembled = try launcher_args.assemble(
        launch_alloc,
        java_path,
        java_version,
        &pkg,
        root,
        "Steve",
        "00000000-0000-0000-0000-000000000000",
        "offline",
        opt_width,
        opt_height,
        mem_value,
        opt_jvm_override,
    );

    std.debug.print("launching Minecraft {s} as Steve...\n", .{pkg.id});

    launcher_process.launch(allocator, io, assembled.argv, assembled.natives_dir) catch |err| {
        std.debug.print("launch failed: {}\n", .{err});
        return err;
    };
}

fn runInstallLoader(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) {
        std.debug.print("Usage: mcl install-loader <type> <mc_version> [loader_version]\n", .{});
        std.debug.print("  type: fabric | quilt\n", .{});
        return;
    }
    const loader_type_str = args[0];
    const mc_version_arg = args[1];
    const explicit_loader_version: ?[]const u8 = if (args.len > 2) args[2] else null;

    const loader_type: ?loader.LoaderType = if (std.mem.eql(u8, loader_type_str, "fabric"))
        .fabric else if (std.mem.eql(u8, loader_type_str, "quilt"))
        .quilt
    //     else if (std.mem.eql(u8, loader_type_str, "neoforge"))
    //     .neoforge
    else
        null;
    const lt = loader_type orelse {
        std.debug.print("unknown loader type: {s} (expected fabric or quilt)\n", .{loader_type_str});
        return;
    };

    var threaded = initThreaded(allocator);
    defer threaded.deinit();
    const io = threaded.io();

    const root = try fs.getMinecraftRoot(allocator);
    defer allocator.free(root);

    // 1. Resolve MC version via manifest
    var m = try manifest.Manifest.fetch(allocator, io);
    defer m.deinit();

    const maybe_ver = if (std.mem.eql(u8, mc_version_arg, "latest"))
        m.getLatestRelease()
    else
        m.getVersion(mc_version_arg);
    const ver = maybe_ver orelse {
        std.debug.print("version not found in manifest: {s}\n", .{mc_version_arg});
        return error.VersionNotFound;
    };
    std.debug.print("resolved {s} to {s}\n", .{ mc_version_arg, ver.id });

    var loader_pkg = blk: {
        const loader_version = if (explicit_loader_version) |lv|
            try allocator.dupe(u8, lv)
        else
            try loader.fetchLatestLoaderVersion(allocator, io, lt, ver.id);
        defer allocator.free(loader_version);
        std.debug.print("using {s} loader version {s}\n", .{ lt.name(), loader_version });
        const loader_body = try loader.fetchLoaderProfileJson(allocator, io, lt, ver.id, loader_version);
        defer allocator.free(loader_body);
        break :blk try package.VersionPackage.fromJsonBody(allocator, loader_body);
    };
    defer loader_pkg.deinit();

    if (loader_pkg.inherits_from) |ifrom| {
        if (!std.mem.eql(u8, ifrom, ver.id)) {
            std.debug.print("warning: loader inheritsFrom {s}, but resolved version is {s}\n", .{ ifrom, ver.id });
        }
    }

    if (loader_pkg.main_class == null) {
        loader_pkg.main_class = try allocator.dupe(u8, lt.mainClass());
    }

    // 5. Fetch base version package
    const version_url = try mirror.translateUrl(allocator, ver.url);
    defer allocator.free(version_url);

    var base_pkg = try package.VersionPackage.fetch(allocator, io, version_url, null);
    defer base_pkg.deinit();

    // 6. Merge base + loader into a combined profile
    var merged_pkg = try package.VersionPackage.merge(allocator, &base_pkg, &loader_pkg);
    defer merged_pkg.deinit();

    // 7. Save merged profile JSON to disk
    const versions_base = try std.fs.path.join(allocator, &[_][]const u8{ root, "versions" });
    defer allocator.free(versions_base);
    const ver_dir = try std.fs.path.join(allocator, &[_][]const u8{ versions_base, merged_pkg.id });
    defer allocator.free(ver_dir);
    try fs.ensureDir(io, ver_dir);
    const json_path = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ ver_dir, merged_pkg.id });
    defer allocator.free(json_path);

    try package.saveJson(&merged_pkg, io, json_path);
    std.debug.print("saved merged profile: {s}\n", .{json_path});

    // 8. Download client.jar (named after merged id so runLaunch finds it)
    if (merged_pkg.downloads.client) |client_info| {
        const jar_filename = try std.fmt.allocPrint(allocator, "{s}.jar", .{merged_pkg.id});
        defer allocator.free(jar_filename);
        const jar_path = try std.fs.path.join(allocator, &[_][]const u8{ ver_dir, jar_filename });
        defer allocator.free(jar_path);

        if (!download.verifySha1File(allocator, io, jar_path, client_info.sha1)) {
            const client_url = try mirror.translateUrl(allocator, client_info.url);
            defer allocator.free(client_url);
            try download.downloadFile(allocator, io, client_url, jar_path, client_info.sha1);
            std.debug.print("client.jar saved: {s}\n", .{jar_path});
        } else {
            std.debug.print("client.jar up to date: {s}\n", .{jar_path});
        }
    }

    // 9. Download all libraries (use merged_pkg.libraries which includes base + loader)
    {
        var task_arena = std.heap.ArenaAllocator.init(allocator);
        defer task_arena.deinit();

        const lib_tasks = try download.buildLibraryTasks(task_arena.allocator(), merged_pkg.libraries, root);
        try download.downloadParallel(std.heap.smp_allocator, io, lib_tasks, 4);
    }

    // 10. Download asset index + assets
    if (merged_pkg.asset_index) |ai| {
        const ai_url = try mirror.translateUrl(allocator, ai.url);
        defer allocator.free(ai_url);
        const ai_body = try assets.fetchAssetIndexBody(allocator, io, ai_url);
        defer allocator.free(ai_body);

        const indexes_dir = try std.fs.path.join(allocator, &[_][]const u8{ root, "assets", "indexes" });
        defer allocator.free(indexes_dir);
        try fs.ensureDir(io, indexes_dir);
        const ai_filename = try std.fmt.allocPrint(allocator, "{s}.json", .{ai.id});
        defer allocator.free(ai_filename);
        const ai_path = try std.fs.path.join(allocator, &[_][]const u8{ indexes_dir, ai_filename });
        defer allocator.free(ai_path);
        {
            const f = try std.Io.Dir.cwd().createFile(io, ai_path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, ai_body);
        }

        var asset_data = try assets.parseAssetIndexBody(allocator, ai_body);
        defer asset_data.deinit();
        var task_arena = std.heap.ArenaAllocator.init(allocator);
        defer task_arena.deinit();
        const asset_tasks = try download.buildAssetTasks(task_arena.allocator(), &asset_data, root);
        try download.downloadParallel(std.heap.smp_allocator, io, asset_tasks, 4);
    }

    std.debug.print("install-loader complete: {s}\n", .{merged_pkg.id});
    std.debug.print("  launch with: mcl launch {s}\n", .{merged_pkg.id});
}

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer {
        const check = gpa.deinit();
        if (check == .leak) @panic("Memory leak detected");
    }
    const allocator = gpa.allocator();

    var args = try init.args.iterateAllocator(allocator);
    defer args.deinit();

    _ = args.next();

    const subcommand = args.next() orelse {
        printUsage();
        return;
    };

    if (std.mem.eql(u8, subcommand, "install")) {
        const version_id = args.next() orelse {
            std.debug.print("Usage: mcl install <version_id>\n", .{});
            return;
        };
        try runInstall(allocator, version_id);
    } else if (std.mem.eql(u8, subcommand, "install-loader")) {
        var loader_args = try std.ArrayList([]const u8).initCapacity(allocator, 4);
        defer loader_args.deinit(allocator);
        while (args.next()) |a| try loader_args.append(allocator, a);
        try runInstallLoader(allocator, loader_args.items);
    } else if (std.mem.eql(u8, subcommand, "launch")) {
        const version_id = args.next() orelse {
            printLaunchUsage();
            return;
        };
        var launch_opts = try std.ArrayList([]const u8).initCapacity(allocator, 4);
        defer launch_opts.deinit(allocator);
        while (args.next()) |a| try launch_opts.append(allocator, a);
        try runLaunch(allocator, version_id, launch_opts.items);
    } else {
        std.debug.print("unknown command: {s}\n", .{subcommand});
        printUsage();
        return error.UnknownCommand;
    }
}

test {
    _ = manifest;
    _ = package;
    _ = fs;
    _ = config_mod;
    _ = download;
    _ = assets;
    _ = mirror;
    _ = launcher_args;
    _ = launcher_process;
    _ = launcher_natives;
    _ = loader;
}
