const std = @import("std");
const builtin = @import("builtin");
const package = @import("../version/package.zig");

const log = std.log.scoped(.natives);

fn isNativeFile(filename: []const u8) bool {
    if (std.mem.startsWith(u8, filename, "META-INF/")) return false;
    switch (builtin.target.os.tag) {
        .windows => return std.mem.endsWith(u8, filename, ".dll"),
        .macos => return std.mem.endsWith(u8, filename, ".dylib"),
        .linux => return std.mem.endsWith(u8, filename, ".so"),
        else => return false,
    }
}

fn extractOne(io: std.Io, reader: *std.Io.File.Reader, entry: std.zip.Iterator.Entry, dest_path: []const u8) !void {
    try reader.seekTo(entry.file_offset);
    const local_header = try reader.interface.takeStruct(std.zip.LocalFileHeader, .little);
    const data_start = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) +
        local_header.filename_len + local_header.extra_len;
    try reader.seekTo(data_start);

    const parent = std.fs.path.dirname(dest_path) orelse "";
    if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);

    const file = try std.Io.Dir.cwd().createFile(io, dest_path, .{});
    defer file.close(io);

    var out_buf: [8192]u8 = undefined;
    var file_writer = file.writer(io, &out_buf);

    switch (entry.compression_method) {
        .store => try reader.interface.streamExact64(&file_writer.interface, entry.uncompressed_size),
        .deflate => {
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var decompress = std.compress.flate.Decompress.init(&reader.interface, .raw, &flate_buf);
            try decompress.reader.streamExact64(&file_writer.interface, entry.uncompressed_size);
        },
        else => return error.UnsupportedCompression,
    }
    try file_writer.end();
}

fn scanAndExtract(io: std.Io, jar_path: []const u8, natives_dir: []const u8, basename_buf: *[std.fs.max_path_bytes]u8) !bool {
    const file = std.Io.Dir.cwd().openFile(io, jar_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(io);

    var reader_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &reader_buf);

    var iter = std.zip.Iterator.init(&reader) catch |err| switch (err) {
        error.ZipNoEndRecord, error.ZipTruncated => return false,
        else => return err,
    };

    var any_extracted = false;
    while (true) {
        const maybe_entry = iter.next() catch break;
        const entry = maybe_entry orelse break;

        if (entry.filename_len > basename_buf.len) continue;

        try reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
        const filename = basename_buf[0..entry.filename_len];
        try reader.interface.readSliceAll(filename);

        if (!isNativeFile(filename)) continue;

        const basename = std.fs.path.basename(filename);
        const dest_path = try std.fs.path.join(
            std.heap.page_allocator,
            &[_][]const u8{ natives_dir, basename },
        );
        defer std.heap.page_allocator.free(dest_path);

        extractOne(io, &reader, entry, dest_path) catch |err| {
            log.warn("failed to extract {s}: {}", .{ basename, err });
            continue;
        };
        log.debug("extracted: {s}", .{basename});
        any_extracted = true;
    }

    return any_extracted;
}

pub fn extractNatives(allocator: std.mem.Allocator, io: std.Io, libraries: []const package.Library, mc_root: []const u8, natives_dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, natives_dir);
    log.info("extracting natives to {s}", .{natives_dir});

    var count: usize = 0;
    for (libraries) |lib| {
        const jar_path = try std.fs.path.join(allocator, &[_][]const u8{ mc_root, "libraries", lib.path });
        defer allocator.free(jar_path);

        var basename_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (try scanAndExtract(io, jar_path, natives_dir, &basename_buf)) {
            log.info("  <- {s}", .{lib.path});
            count += 1;
        }
    }

    if (count == 0) {
        log.warn("no native libraries found", .{});
    } else {
        log.info("extracted natives from {d} libraries", .{count});
    }
}
