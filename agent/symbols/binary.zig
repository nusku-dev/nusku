//! A binary opened to send its symbols.

const std = @import("std");
const assert = std.debug.assert;
const target = @import("../target/target.zig");
const shared = @import("shared");
const Region = target.Region;
const elf_file = @import("../elf/elf.zig").file;
const vdso_symbols = @import("vdso_symbols.zig");
const kernel_symbols = @import("kernel_symbols.zig");
const debug_file = @import("debug_file.zig");
const plt_symbols = @import("plt_symbols.zig");

const elf = shared.elf;
const File = shared.File;

const segments_max = 16;
const plt_read_max = 32 * 1024 * 1024;

const stream = shared.protocol.binary;
pub const Section = stream.Section;
pub const Header = stream.Header;
pub const Chunk = stream.Chunk;

pub const Binary = struct {
    header: Header,
    starts: std.EnumArray(Section, u64),
    origin: union(enum) {
        file: File,
        memory: std.EnumArray(Section, []const u8),
    },
    plt: plt_symbols.Symbols = .{},
    debug: ?File = null,
    from_debug: std.EnumSet(Section) = .initEmpty(),

    pub fn deinit(binary: *Binary) void {
        switch (binary.origin) {
            .file => |*file| file.deinit(),
            .memory => {},
        }
        if (binary.debug) |*file| file.deinit();
        binary.* = undefined;
    }

    pub fn read(
        binary: *const Binary,
        section: Section,
        offset: u64,
        buffer: []u8,
    ) ![]const u8 {
        assert(buffer.len > 0);

        const size = binary.header.sizes.get(section);
        if (offset >= size) return buffer[0..0];

        const wanted: usize = @intCast(@min(buffer.len, size - offset));
        const made: ?[]const u8 = switch (section) {
            .plt_symtab => binary.plt.symtab,
            .plt_strtab => binary.plt.strtab,
            else => null,
        };
        if (made) |bytes| {
            @memcpy(buffer[0..wanted], bytes[@intCast(offset)..][0..wanted]);
            return buffer[0..wanted];
        }
        if (binary.from_debug.contains(section)) {
            const start = binary.starts.get(section) + offset;
            const got = try binary.debug.?.read_at(buffer[0..wanted], start);
            if (got != wanted) return error.FileChanged;

            return buffer[0..wanted];
        }
        switch (binary.origin) {
            .file => |*file| {
                const start = binary.starts.get(section) + offset;
                const got = try file.read_at(buffer[0..wanted], start);
                if (got != wanted) return error.FileChanged;
            },
            .memory => |sections| {
                const bytes = sections.get(section);
                assert(bytes.len == size);
                @memcpy(buffer[0..wanted], bytes[@intCast(offset)..][0..wanted]);
            },
        }
        return buffer[0..wanted];
    }
};

/// `image`, the agent's vDSO, must outlive the binary.
pub fn open(
    arena: std.mem.Allocator,
    pid: u32,
    region: *const Region,
    prefix: []u8,
    image: ?*const target.VdsoImage,
) !Binary {
    if (std.mem.eql(u8, region.path, target.vdso_path)) return open_vdso(arena, region, image);
    if (region.path.len == 0 or region.path[0] != '/') return error.NotAFile;
    const id = region.build_id orelse return error.NoBuildId;

    var file = try target.file_open(pid, region, prefix);
    errdefer file.deinit();

    var loaded = elf_file.load(&file, &plt_symbols.sections, plt_read_max) catch |err|
        switch (err) {
            error.TooLarge => try elf_file.load(&file, &.{}, 0),
            else => return err,
        };
    defer loaded.deinit();
    const layout = try layout_read(arena, id, region.path, loaded.bytes);
    var binary = Binary{ .header = layout.header, .starts = layout.starts, .origin = .{ .file = file } };
    debug_file.attach(&binary, id);
    return binary;
}

fn open_vdso(
    arena: std.mem.Allocator,
    region: *const Region,
    image_found: ?*const target.VdsoImage,
) !Binary {
    const image = image_found orelse return error.NoVdso;
    if (!image.matches(region.end - region.start)) return error.NoVdso;
    const id = image.build_id orelse return error.NoBuildId;
    if (region.build_id) |expected| {
        if (!std.mem.eql(u8, expected, id)) return error.WrongFile;
    }

    var layout = try layout_read(arena, id, target.vdso_path, image.bytes);
    var sections = std.EnumArray(Section, []const u8).initFill(&.{});
    for (std.enums.values(Section)) |section| {
        const start: usize = @intCast(layout.starts.get(section));
        const size: usize = @intCast(layout.header.sizes.get(section));
        sections.set(section, image.bytes[start..][0..size]);
    }
    if (try vdso_symbols.symbols(arena, image.bytes)) |written| {
        sections.set(.symtab, written.symtab);
        sections.set(.strtab, written.strtab);
        layout.header.sizes.set(.symtab, written.symtab.len);
        layout.header.sizes.set(.strtab, written.strtab.len);
    }
    return .{ .header = layout.header, .starts = layout.starts, .origin = .{ .memory = sections } };
}

/// The symbols must outlive it.
pub fn kernel_binary(
    arena: std.mem.Allocator,
    id: []const u8,
    symbols: *const kernel_symbols.Symbols,
) !Binary {
    var sizes = std.EnumArray(Section, u64).initFill(0);
    sizes.set(.symtab, symbols.symtab.len);
    sizes.set(.strtab, symbols.strtab.len);
    var sections = std.EnumArray(Section, []const u8).initFill(&.{});
    sections.set(.symtab, symbols.symtab);
    sections.set(.strtab, symbols.strtab);
    return .{
        .header = .{
            .build_id = try arena.dupe(u8, id),
            .path = kernel_symbols.path,
            .segments = try arena.dupe(elf.Segment, &.{kernel_symbols.segment}),
            .sizes = sizes,
        },
        .starts = .initFill(0),
        .origin = .{ .memory = sections },
    };
}

const Layout = struct {
    header: Header,
    starts: std.EnumArray(Section, u64),
};

fn layout_read(
    arena: std.mem.Allocator,
    id: []const u8,
    path: []const u8,
    bytes: []const u8,
) !Layout {
    var segments: [segments_max]elf.Segment = undefined;
    const segments_count = try elf.segments_executable(bytes, &segments);

    var layout = Layout{
        .header = .{
            .build_id = try arena.dupe(u8, id),
            .path = try arena.dupe(u8, path),
            .segments = try arena.dupe(elf.Segment, segments[0..segments_count]),
            .sizes = .initFill(0),
        },
        .starts = .initFill(0),
    };
    for (std.enums.values(Section)) |section| {
        const found = (elf.find(bytes, section.name()) catch return error.NotElf) orelse continue;
        const content = elf.bytes_of(bytes, found) orelse continue;
        layout.header.sizes.set(section, content.len);
        layout.starts.set(section, found.offset);
        if (found.flags & elf.shf_compressed != 0) layout.header.compressed.insert(section);
    }
    return layout;
}

const testing = std.testing;
const os = @import("../os/os.zig");
const process = @import("../os/os.zig").process;

fn region_test(path: []const u8, id: ?[]const u8) Region {
    return .{
        .start = 0x1000,
        .end = 0x2000,
        .offset = 0,
        .inode = 0,
        .path = path,
        .build_id = id,
    };
}

fn section_read_all(
    arena: std.mem.Allocator,
    binary: *const Binary,
    section: Section,
    chunk_bytes: usize,
) ![]const u8 {
    const buffer = try arena.alloc(u8, chunk_bytes);
    var list: std.ArrayList(u8) = .empty;
    var offset: u64 = 0;
    while (offset < binary.header.sizes.get(section)) {
        const chunk = try binary.read(section, offset, buffer);
        try testing.expect(chunk.len > 0);
        try list.appendSlice(arena, chunk);
        offset += chunk.len;
    }
    try testing.expectEqual(binary.header.sizes.get(section), list.items.len);
    return list.items;
}

test "a stripped library takes its symbols and DWARF from its debug file on this machine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prefix: [target.build_id_prefix_size]u8 = undefined;
    const pid = process.current_pid();
    const libc = "/usr/lib/x86_64-linux-gnu/libc.so.6";

    var file = target.file_open(pid, &region_test(libc, null), &prefix) catch return error.SkipZigTest;
    const prefix_read = try file.read_at(&prefix, 0);
    file.deinit();
    const id = target.build_id_of(prefix[0..prefix_read]) orelse return error.SkipZigTest;
    var installed = debug_file.open(id) orelse return error.SkipZigTest;
    installed.deinit();

    var binary = try open(arena.allocator(), pid, &region_test(libc, id), &prefix, null);
    defer binary.deinit();
    try testing.expect(binary.header.debug_file);
    try testing.expect(binary.from_debug.contains(.symtab));
    try testing.expect(binary.header.sizes.get(.symtab) > 1000 * 24);
    try testing.expect(binary.header.sizes.get(.dynsym) > 0);
    try testing.expect(!binary.from_debug.contains(.dynsym));

    const strtab = try section_read_all(arena.allocator(), &binary, .strtab, 4096);
    try testing.expect(std.mem.indexOf(u8, strtab, "malloc") != null);
}

test "a binary with its own symbols and DWARF opens no debug file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prefix: [target.build_id_prefix_size]u8 = undefined;
    const pid = process.current_pid();
    var own = try target.Target.init(testing.allocator, pid);
    defer own.deinit(testing.allocator);
    const exe = for (own.regions) |*region| {
        if (region.build_id != null and std.mem.indexOf(u8, region.path, "test") != null) break region;
    } else return error.SkipZigTest;
    var binary = try open(arena.allocator(), pid, exe, &prefix, null);
    defer binary.deinit();
    if (binary.header.sizes.get(.symtab) == 0) return error.SkipZigTest;
    if (binary.header.sizes.get(.debug_info) == 0) return error.SkipZigTest;
    try testing.expect(binary.debug == null);
    try testing.expect(!binary.header.debug_file);
    try testing.expectEqual(@as(usize, 0), binary.from_debug.count());
}

test "the vDSO is a binary: its header, and its dynamic symbols in small chunks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pid = process.current_pid();

    var own = try target.Target.init(testing.allocator, os.process.current_pid());
    defer own.deinit(testing.allocator);
    const image = own.vdso_image() orelse return error.SkipZigTest;
    const id = image.build_id orelse return error.SkipZigTest;
    const region = Region{
        .start = 0x7000,
        .end = 0x7000 + image.bytes.len,
        .offset = 0,
        .inode = 0,
        .path = target.vdso_path,
        .build_id = id,
    };

    var prefix: [target.build_id_prefix_size]u8 = undefined;
    var binary = try open(arena.allocator(), pid, &region, &prefix, image);
    defer binary.deinit();

    try testing.expectEqualSlices(u8, id, binary.header.build_id);
    try testing.expectEqualStrings(target.vdso_path, binary.header.path);
    try testing.expect(binary.header.segments.len >= 1);
    const dynsym_size = binary.header.sizes.get(.dynsym);
    try testing.expect(dynsym_size > 0 and dynsym_size % 24 == 0);

    const dynstr = try section_read_all(arena.allocator(), &binary, .dynstr, 7);
    try testing.expect(std.mem.indexOf(u8, dynstr, "__vdso_clock_gettime") != null);

    var other = region;
    other.end += 4096;
    try testing.expectError(error.NoVdso, open(arena.allocator(), pid, &other, &prefix, image));
    try testing.expectError(error.NoVdso, open(arena.allocator(), pid, &region, &prefix, null));
}

test "a system binary: chunks of any size give the same bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prefix: [target.build_id_prefix_size]u8 = undefined;
    const pid = process.current_pid();

    var file = try target.file_open(pid, &region_test("/bin/sh", null), &prefix);
    const prefix_read = try file.read_at(&prefix, 0);
    file.deinit();
    const id = target.build_id_of(prefix[0..prefix_read]) orelse return error.SkipZigTest;

    var binary = try open(arena.allocator(), pid, &region_test("/bin/sh", id), &prefix, null);
    defer binary.deinit();
    try testing.expect(binary.header.segments.len >= 1);
    const dynsym_size = binary.header.sizes.get(.dynsym);
    try testing.expect(dynsym_size > 0 and dynsym_size % 24 == 0);

    const small = try section_read_all(arena.allocator(), &binary, .dynsym, 100);
    const large = try section_read_all(arena.allocator(), &binary, .dynsym, 1 << 20);
    try testing.expectEqualSlices(u8, small, large);
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), (try binary.read(.dynsym, dynsym_size, &buffer)).len);
}

test "regions without a file or without an identity are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prefix: [target.build_id_prefix_size]u8 = undefined;
    const pid = process.current_pid();

    const anonymous = region_test("", null);
    const gpa = arena.allocator();
    try testing.expectError(error.NotAFile, open(gpa, pid, &anonymous, &prefix, null));
    const no_id = region_test("/bin/sh", null);
    try testing.expectError(error.NoBuildId, open(gpa, pid, &no_id, &prefix, null));
}
