//! Writes the PortMaster package of sorz, the SDL host: a zip of the port's files, which
//! PortMaster installs from its `autoinstall` folder (`zig build portmaster`, build.zig; the files
//! are in packaging/portmaster). Taken from ffnyz's tool of the same name.
//!
//! Usage: portmaster OUTPUT ARCH GLIBC [KIND NAME SOURCE]...
//!
//! Each entry puts the file SOURCE into the zip as NAME. KIND is `file`; `program`, a file that the
//! system may run, refused if it asks for a function of `too_new`; or `port-json`, the port's
//! description, in which the tool sets the processor family ARCH and the oldest glibc GLIBC that
//! the program needs.
const std = @import("std");

/// What an entry of the command line is.
const Kind = enum { file, program, @"port-json" };

/// Library functions newer than the systems that PortMaster serves: a program that asks for one
/// fails on them. SDL's Wayland driver asks for `xkb_keymap_mod_get_mask` (libxkbcommon 1.10) when
/// it is built for a newer libxkbcommon than build.zig's `linux_xkbcommon`, and on ROCKNIX the
/// game then ends at once.
const too_new = [_][]const u8{"xkb_keymap_mod_get_mask"};

/// The first function of `too_new` that the program `data` names, or null.
fn tooNew(data: []const u8) ?[]const u8 {
    for (too_new) |function| {
        if (std.mem.indexOf(u8, data, function) != null) return function;
    }
    return null;
}

/// A file of the zip: its path in the zip, its bytes, and whether the system may run it.
const Entry = struct {
    name: []const u8,
    data: []const u8,
    program: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const output = args.next() orelse return error.Usage;
    const arch = args.next() orelse return error.Usage;
    const glibc = args.next() orelse return error.Usage;

    const cwd = std.Io.Dir.cwd();
    var entries: std.ArrayList(Entry) = .empty;
    while (args.next()) |kind_arg| {
        const kind = std.meta.stringToEnum(Kind, kind_arg) orelse return error.Usage;
        const name = args.next() orelse return error.Usage;
        const source = args.next() orelse return error.Usage;
        const data = try cwd.readFileAlloc(io, source, arena, .limited(std.math.maxInt(u32)));
        if (kind == .program) {
            if (tooNew(data)) |function| {
                std.log.err("{s} asks for {s}, which the systems that PortMaster serves lack", .{
                    source,
                    function,
                });
                return error.TooNewFunction;
            }
        }
        try entries.append(arena, .{
            .name = name,
            .data = if (kind == .@"port-json") try portJson(arena, data, arch, glibc) else data,
            .program = kind == .program,
        });
    }

    const file = try cwd.createFile(io, output, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writeZip(arena, &writer.interface, entries.items);
    try writer.interface.flush();
}

/// The port's description `template` (its port.json) with `arch`, the processor family of the
/// program, and `min_glibc`, the oldest glibc that it runs with, set in its attributes.
fn portJson(
    arena: std.mem.Allocator,
    template: []const u8,
    arch: []const u8,
    glibc: []const u8,
) ![]const u8 {
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, template, .{});
    if (root != .object) return error.PortJsonNotAnObject;
    const attr = root.object.getPtr("attr") orelse return error.PortJsonWithoutAttr;
    if (attr.* != .object) return error.PortJsonWithoutAttr;
    var archs: std.json.Array = .init(arena);
    try archs.append(.{ .string = arch });
    try attr.object.put(arena, "arch", .{ .array = archs });
    try attr.object.put(arena, "min_glibc", .{ .string = glibc });
    const text = try std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_4 });
    return std.mem.concat(arena, u8, &.{ text, "\n" });
}

/// The date of every entry: the earliest that a zip can hold, 1980-01-01, so that the same files
/// make the same zip.
const dos_date: u16 = (0 << 9) | (1 << 5) | 1;

/// "Made by" Unix, whose permissions the entries carry, with version 2.0 of the format, the first
/// with deflate; "needed to extract" is that version.
const made_by_unix: u16 = (3 << 8) | 20;
const version_needed: u16 = 20;

/// Writes `entries` to `out` as a zip, in their order. Each is compressed with deflate unless that
/// would not make it smaller, and carries Unix permissions: rwxr-xr-x for a program, rw-r--r--
/// for the rest. The zip has no 64-bit records, so it fails on an entry or a zip of 4 GiB.
fn writeZip(arena: std.mem.Allocator, out: *std.Io.Writer, entries: []const Entry) !void {
    var central: std.Io.Writer.Allocating = .init(arena);
    var offset: u32 = 0;
    for (entries) |entry| {
        const stored = try compress(arena, entry.data);
        const name_len = std.math.cast(u16, entry.name.len) orelse return error.NameTooLong;
        const size = std.math.cast(u32, entry.data.len) orelse return error.ZipTooLarge;
        const stored_size = std.math.cast(u32, stored.data.len) orelse return error.ZipTooLarge;
        const crc32 = std.hash.Crc32.hash(entry.data);
        const local: std.zip.LocalFileHeader = .{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = version_needed,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = stored.method,
            .last_modification_time = 0,
            .last_modification_date = dos_date,
            .crc32 = crc32,
            .compressed_size = stored_size,
            .uncompressed_size = size,
            .filename_len = name_len,
            .extra_len = 0,
        };
        try out.writeStruct(local, .little);
        try out.writeAll(entry.name);
        try out.writeAll(stored.data);

        const mode: u32 = if (entry.program) 0o100755 else 0o100644;
        const header: std.zip.CentralDirectoryFileHeader = .{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = made_by_unix,
            .version_needed_to_extract = version_needed,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = stored.method,
            .last_modification_time = 0,
            .last_modification_date = dos_date,
            .crc32 = crc32,
            .compressed_size = stored_size,
            .uncompressed_size = size,
            .filename_len = name_len,
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = mode << 16,
            .local_file_header_offset = offset,
        };
        try central.writer.writeStruct(header, .little);
        try central.writer.writeAll(entry.name);

        const entry_size = @sizeOf(std.zip.LocalFileHeader) + name_len + stored_size;
        offset = std.math.add(u32, offset, entry_size) catch return error.ZipTooLarge;
    }
    const count = std.math.cast(u16, entries.len) orelse return error.TooManyEntries;
    const directory = central.written();
    const end: std.zip.EndRecord = .{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = count,
        .record_count_total = count,
        .central_directory_size = std.math.cast(u32, directory.len) orelse
            return error.ZipTooLarge,
        .central_directory_offset = offset,
        .comment_len = 0,
    };
    try out.writeAll(directory);
    try out.writeStruct(end, .little);
}

/// `data` as an entry holds it: compressed with deflate, or as it is when deflate would not make
/// it smaller.
fn compress(arena: std.mem.Allocator, data: []const u8) !struct {
    method: std.zip.CompressionMethod,
    data: []const u8,
} {
    // (The compressor writes its blocks in pieces of the output's buffer, which must not start
    // empty.)
    var packed_data: std.Io.Writer.Allocating = try .initCapacity(arena, 64 * 1024);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var deflate: std.compress.flate.Compress = try .init(
        &packed_data.writer,
        &window,
        .raw,
        .default,
    );
    try deflate.writer.writeAll(data);
    try deflate.finish();
    const result = packed_data.written();
    if (result.len >= data.len) return .{ .method = .store, .data = data };
    return .{ .method = .deflate, .data = result };
}

test "a zip's entries read back whole, with their permissions" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A large repetitive entry that deflate shrinks, a tiny one that it would not, and an empty
    // one.
    const big = try arena.alloc(u8, 300 * 1024);
    for (big, 0..) |*b, i| {
        b.* = @truncate((i % 251) ^ (i / 4096));
    }
    const entries = [_]Entry{
        .{ .name = "Game.sh", .data = "#!/bin/bash\n", .program = true },
        .{ .name = "game/data.bin", .data = big },
        .{ .name = "game/empty.txt", .data = "" },
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "test.zip", .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writeZip(arena, &writer.interface, &entries);
        try writer.interface.flush();
    }

    const file = try tmp.dir.openFile(io, "test.zip", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var iterator: std.zip.Iterator = try .init(&reader);
    var filename: [64]u8 = undefined;
    for (entries) |expected| {
        const entry = (try iterator.next()) orelse return error.TestMissingEntry;
        const name = try entry.getFilename(&reader, &filename, .{});
        try std.testing.expectEqualStrings(expected.name, name);
        try std.testing.expectEqual(expected.data.len, entry.uncompressed_size);
        try std.testing.expectEqual(std.hash.Crc32.hash(expected.data), entry.crc32);

        try reader.seekTo(entry.header_zip_offset);
        const header = try reader.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const mode: u32 = if (expected.program) 0o100755 else 0o100644;
        try std.testing.expectEqual(mode, header.external_file_attributes >> 16);

        var data: std.Io.Writer.Allocating = .init(arena);
        try entry.extractTo(&reader, &data.writer);
        try std.testing.expectEqualSlices(u8, expected.data, data.written());
    }
    try std.testing.expectEqual(null, try iterator.next());
}

test "the port's description gets the processor family and the glibc" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try portJson(
        arena,
        \\{"version": 4, "attr": {"title": "T", "arch": [], "min_glibc": "", "rtr": false}}
    ,
        "aarch64",
        "2.28",
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const attr = parsed.object.get("attr").?.object;
    try std.testing.expectEqualStrings("aarch64", attr.get("arch").?.array.items[0].string);
    try std.testing.expectEqual(1, attr.get("arch").?.array.items.len);
    try std.testing.expectEqualStrings("2.28", attr.get("min_glibc").?.string);
    try std.testing.expectEqualStrings("T", attr.get("title").?.string);
    // The attributes keep their order.
    try std.testing.expectEqualStrings("title", attr.keys()[0]);
    try std.testing.expectEqualStrings("rtr", attr.keys()[3]);
}

test "a program that asks for a function too new for PortMaster's systems is refused" {
    const program = "\x7fELF\x00xkb_keymap_new_from_names\x00xkb_keymap_mod_get_mask\x00";
    try std.testing.expectEqualStrings("xkb_keymap_mod_get_mask", tooNew(program).?);
    try std.testing.expectEqual(null, tooNew("\x7fELF\x00xkb_keymap_mod_get_index\x00"));
}
