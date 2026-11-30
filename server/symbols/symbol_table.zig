//! The functions of one binary.

const std = @import("std");
const elf = @import("shared").elf;
const dwarf = @import("dwarf/dwarf.zig");

const assert = std.debug.assert;

const sym_bytes = 24;
const stt_func = 2;
const stt_gnu_ifunc = 10;
const stb_local = 0;
const stb_global = 1;
const stb_weak = 2;
const name_bytes_max = 4096;

pub const Error = error{ OutOfMemory, TooLarge };

pub const Input = struct {
    segments: []const elf.Segment,
    symtab: []const u8 = &.{},
    strtab: []const u8 = &.{},
    dynsym: []const u8 = &.{},
    dynstr: []const u8 = &.{},
    plt_symtab: []const u8 = &.{},
    plt_strtab: []const u8 = &.{},
    dwarf: ?dwarf.Sections = null,
};

const Source = struct { syms: []const u8, strs: []const u8 };

pub const Location = dwarf.Location;
pub const depth_max = dwarf.depth_max;

pub const Hit = struct {
    name: []const u8,
    inside: u64,
};

const Entry = struct {
    start: u64,
    name: u32,
    size: u32,
    rank: u8,
};

pub const SymbolTable = struct {
    entries: []Entry,
    count: usize,
    names: []u8,
    segments: []elf.Segment = &.{},
    debug: ?dwarf.DebugInfo = null,

    pub fn init(gpa: std.mem.Allocator, input: Input) Error!SymbolTable {
        var own: Source = .{ .syms = input.dynsym, .strs = input.dynstr };

        if (input.symtab.len > 0) {
            own.syms = input.symtab;
            own.strs = input.strtab;
        }

        const ptl_source = Source{ .syms = input.plt_symtab, .strs = input.plt_strtab };

        const sources = [_]Source{ own, ptl_source };

        var count: usize = 0;
        var names_total: usize = 0;
        for (sources) |source| for (0..source.syms.len / sym_bytes) |index| {
            const raw = sym_read(input.segments, source.syms, source.strs, index) orelse continue;
            count += 1;
            names_total += raw.name.len + 1;
        };
        if (names_total > std.math.maxInt(u32)) return error.TooLarge;

        const entries = try gpa.alloc(Entry, count);
        errdefer gpa.free(entries);
        const names = try gpa.alloc(u8, names_total);
        errdefer gpa.free(names);

        var filled: usize = 0;
        var names_at: usize = 0;
        for (sources) |source| for (0..source.syms.len / sym_bytes) |index| {
            const raw = sym_read(input.segments, source.syms, source.strs, index) orelse continue;
            @memcpy(names[names_at..][0..raw.name.len], raw.name);
            names[names_at + raw.name.len] = 0;
            entries[filled] = .{
                .start = raw.start,
                .name = @intCast(names_at),
                .size = @intCast(@min(raw.size, std.math.maxInt(u32))),
                .rank = raw.rank,
            };
            filled += 1;
            names_at += raw.name.len + 1;
        };
        assert(filled == count and names_at == names_total);
        std.mem.sortUnstable(Entry, entries, @as([]const u8, names), entry_less);
        const kept = aliases_drop(entries);
        sizes_fill(entries[0..kept]);
        var table = SymbolTable{ .entries = entries, .count = kept, .names = names };
        errdefer table.deinit(gpa);
        const sections = input.dwarf orelse return table;
        table.segments = try gpa.dupe(elf.Segment, input.segments);
        table.debug = dwarf.build(gpa, sections) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => null,
        };
        return table;
    }

    pub fn deinit(table: *SymbolTable, gpa: std.mem.Allocator) void {
        gpa.free(table.entries);
        gpa.free(table.names);
        gpa.free(table.segments);
        if (table.debug) |*debug| debug.deinit(gpa);
        table.* = undefined;
    }

    pub fn bytes(table: *const SymbolTable) u64 {
        const debug = if (table.debug) |*info| info.bytes() else 0;
        return table.entries.len * @sizeOf(Entry) + table.names.len +
            table.segments.len * @sizeOf(elf.Segment) + debug;
    }

    /// The frames at a file offset, innermost first; the last is the function it is compiled into.
    pub fn locate(table: *const SymbolTable, offset: u64, out: *[depth_max]Location) []Location {
        const hit = table.lookup(offset);
        const debug = if (table.debug) |*info| info else null;
        const address = if (debug != null) vaddr_of(table.segments, offset) else null;
        if (debug != null and address != null) {
            const found = debug.?.locate(address.?, out);
            if (found.len > 0) {
                const outer = &found[found.len - 1];
                if (hit) |named| outer.function = named.name;
                return found;
            }
        }
        const named = hit orelse return out[0..0];
        out[0] = .{ .function = named.name, .file = null, .line = 0, .inlined = false };
        return out[0..1];
    }

    pub fn lookup(table: *const SymbolTable, offset: u64) ?Hit {
        const entries = table.entries[0..table.count];
        var low: usize = 0;
        var high: usize = entries.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (entries[middle].start <= offset) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        if (low == 0) return null;

        const entry = entries[low - 1];
        const inside = offset - entry.start;
        if (inside >= entry.size) return null;
        return .{ .name = std.mem.sliceTo(table.names[entry.name..], 0), .inside = inside };
    }
};

const Raw = struct {
    name: []const u8,
    start: u64,
    size: u64,
    rank: u8,
};

fn sym_read(segments: []const elf.Segment, syms: []const u8, strs: []const u8, index: usize) ?Raw {
    const at = index * sym_bytes;
    assert(at + sym_bytes <= syms.len);

    const name_at = std.mem.readInt(u32, syms[at..][0..4], .little);
    const info = syms[at + 4];
    const section_index = std.mem.readInt(u16, syms[at + 6 ..][0..2], .little);
    const value = std.mem.readInt(u64, syms[at + 8 ..][0..8], .little);
    const size = std.mem.readInt(u64, syms[at + 16 ..][0..8], .little);

    const kind = info & 0xf;
    if (kind != stt_func and kind != stt_gnu_ifunc) return null;
    if (section_index == 0) return null;
    const start = file_offset(segments, value) orelse return null;

    if (name_at >= strs.len) return null;
    const rest = strs[name_at..];
    const length = std.mem.indexOfScalar(u8, rest, 0) orelse return null;
    // `memcpy@@GLIBC_2.14` is memcpy; `strcmp@plt` is the stub, not strcmp, and keeps its name.
    const plt = std.mem.endsWith(u8, rest[0..length], "@plt");
    const version_at = std.mem.indexOfScalar(u8, rest[0..length], '@') orelse length;
    const unversioned = if (plt) length else version_at;
    if (unversioned == 0) return null;
    return .{
        .name = rest[0..@min(unversioned, name_bytes_max)],
        .start = start,
        .size = size,
        .rank = rank_of(info >> 4),
    };
}

fn file_offset(segments: []const elf.Segment, address: u64) ?u64 {
    for (segments) |segment| {
        if (address < segment.vaddr) continue;
        const inside = address - segment.vaddr;
        if (inside >= segment.filesz) continue;
        return std.math.add(u64, segment.offset, inside) catch return null;
    }
    return null;
}

fn entry_less(names: []const u8, a: Entry, b: Entry) bool {
    if (a.start != b.start) return a.start < b.start;
    if (a.rank != b.rank) return a.rank < b.rank;
    const a_len = std.mem.indexOfScalar(u8, names[a.name..], 0).?;
    const b_len = std.mem.indexOfScalar(u8, names[b.name..], 0).?;
    if (a_len != b_len) return a_len < b_len;
    return a.name < b.name;
}

fn aliases_drop(entries: []Entry) usize {
    var kept: usize = 0;
    for (entries) |entry| {
        if (kept > 0 and entries[kept - 1].start == entry.start) continue;
        entries[kept] = entry;
        kept += 1;
    }
    return kept;
}

fn sizes_fill(entries: []Entry) void {
    for (entries, 0..) |*entry, index| {
        if (entry.size != 0) continue;
        const size = if (index + 1 < entries.len) entries[index + 1].start - entry.start else 1;
        entry.size = @intCast(@min(size, std.math.maxInt(u32)));
    }
}

/// Of the names at one address, the one a person knows: exported first, then the shortest.
fn rank_of(binding: u8) u8 {
    return switch (binding) {
        stb_global => 0,
        stb_weak => 1,
        stb_local => 2,
        else => 3,
    };
}

fn vaddr_of(segments: []const elf.Segment, offset: u64) ?u64 {
    for (segments) |segment| {
        if (offset < segment.offset) continue;
        const inside = offset - segment.offset;
        if (inside >= segment.filesz) continue;
        return std.math.add(u64, segment.vaddr, inside) catch return null;
    }
    return null;
}

const testing = std.testing;

fn sym_write(
    out: []u8,
    index: usize,
    name: u32,
    info: u8,
    section_index: u16,
    value: u64,
    size: u64,
) void {
    const at = index * sym_bytes;
    std.mem.writeInt(u32, out[at..][0..4], name, .little);
    out[at + 4] = info;
    out[at + 5] = 0;
    std.mem.writeInt(u16, out[at + 6 ..][0..2], section_index, .little);
    std.mem.writeInt(u64, out[at + 8 ..][0..8], value, .little);
    std.mem.writeInt(u64, out[at + 16 ..][0..8], size, .little);
}

const strs_test = "\x00main\x00helper\x00data\x00start\x00alias\x00";
const name_main = 1;
const name_helper = 6;
const name_data = 13;
const name_start = 18;
const name_alias = 24;

const segments_test = [_]elf.Segment{.{ .offset = 0x1000, .vaddr = 0x401000, .filesz = 0x2000 }};

test "a lookup finds the function that contains the offset, in file offsets" {
    var syms: [4 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, name_main, 0x12, 1, 0x401100, 0x40);
    sym_write(&syms, 1, name_helper, 0x02, 1, 0x401200, 0x10);
    sym_write(&syms, 2, name_data, 0x11, 2, 0x402800, 0x100);
    sym_write(&syms, 3, name_start, 0x12, 0, 0x401300, 0x10);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = &syms,
        .strtab = strs_test,
    });
    defer table.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), table.count);

    const first = table.lookup(0x1100).?;
    try testing.expectEqualStrings("main", first.name);
    try testing.expectEqual(@as(u64, 0), first.inside);
    const middle = table.lookup(0x1120).?;
    try testing.expectEqualStrings("main", middle.name);
    try testing.expectEqual(@as(u64, 0x20), middle.inside);
    try testing.expectEqualStrings("main", table.lookup(0x113f).?.name);

    try testing.expectEqual(@as(?Hit, null), table.lookup(0x1140));
    try testing.expectEqual(@as(?Hit, null), table.lookup(0x10ff));
    try testing.expectEqualStrings("helper", table.lookup(0x1200).?.name);
    try testing.expectEqual(@as(?Hit, null), table.lookup(0x1210));
    try testing.expectEqual(@as(?Hit, null), table.lookup(std.math.maxInt(u64)));
}

test "a function without a size lasts until the next one, and aliases keep one name" {
    var syms: [3 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, name_start, 0x12, 1, 0x401000, 0);
    sym_write(&syms, 1, name_main, 0x12, 1, 0x401100, 0x20);
    sym_write(&syms, 2, name_alias, 0x12, 1, 0x401100, 0x20);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = &syms,
        .strtab = strs_test,
    });
    defer table.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), table.count);
    try testing.expectEqualStrings("start", table.lookup(0x10ff).?.name);
    try testing.expectEqualStrings("start", table.lookup(0x1050).?.name);
    try testing.expectEqualStrings("main", table.lookup(0x1100).?.name);
}

test "of the names at one address, the exported, shortest one wins, without its version" {
    const strs = "\x00start_impl\x00start_alias_2\x00start@@V_2.34\x00start@V_2.2\x00";
    var syms: [4 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, 1, 0x02, 1, 0x401100, 0x20);
    sym_write(&syms, 1, 12, 0x02, 1, 0x401100, 0x20);
    sym_write(&syms, 2, 26, 0x12, 1, 0x401100, 0x20);
    sym_write(&syms, 3, 40, 0x12, 1, 0x401100, 0x20);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = &syms,
        .strtab = strs,
    });
    defer table.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), table.count);
    try testing.expectEqualStrings("start", table.lookup(0x1100).?.name);
}

test "bad symbols are skipped: bad name, address outside the segments, cut-off table" {
    var syms: [4 * sym_bytes + 10]u8 = @splat(0);
    sym_write(&syms, 0, 9999, 0x12, 1, 0x401100, 0x10);
    sym_write(&syms, 1, name_main, 0x12, 1, 0x500000, 0x10);
    sym_write(&syms, 2, 0, 0x12, 1, 0x401100, 0x10);
    sym_write(&syms, 3, name_helper, 0x12, 1, 0x401200, 0x10);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = &syms,
        .strtab = strs_test,
    });
    defer table.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), table.count);
    try testing.expectEqualStrings("helper", table.lookup(0x1200).?.name);

    var no_end = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = syms[3 * sym_bytes ..][0..sym_bytes],
        .strtab = "\x00main\x00helper",
    });
    defer no_end.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), no_end.count);
}

test "without a .symtab the dynamic symbols are used, and nothing at all is an empty table" {
    var syms: [1 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, name_main, 0x12, 1, 0x401100, 0x40);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .dynsym = &syms,
        .dynstr = strs_test,
    });
    defer table.deinit(testing.allocator);
    try testing.expectEqualStrings("main", table.lookup(0x1101).?.name);

    var empty = try SymbolTable.init(testing.allocator, .{ .segments = &.{} });
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(?Hit, null), empty.lookup(0));
}

test "a function at the very last offset, with no size, does not overflow" {
    var syms: [1 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, name_main, 0x12, 1, 0x10, 0);
    const segments = [_]elf.Segment{.{
        .offset = std.math.maxInt(u64) - 0x10,
        .vaddr = 0,
        .filesz = 0x100,
    }};
    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments,
        .symtab = &syms,
        .strtab = strs_test,
    });
    defer table.deinit(testing.allocator);
    try testing.expectEqualStrings("main", table.lookup(std.math.maxInt(u64)).?.name);
}

fn table_fuzz(_: void, smith: *testing.Smith) !void {
    var segments: [2]elf.Segment = undefined;
    for (&segments) |*segment| segment.* = .{
        .offset = smith.value(u64),
        .vaddr = smith.value(u64),
        .filesz = smith.value(u64),
    };
    var syms: [16 * sym_bytes]u8 = undefined;
    var strs: [256]u8 = undefined;
    const syms_len = smith.slice(&syms);
    const strs_len = smith.slice(&strs);

    var table = SymbolTable.init(testing.allocator, .{
        .segments = &segments,
        .symtab = syms[0..syms_len],
        .strtab = strs[0..strs_len],
    }) catch |err| switch (err) {
        error.TooLarge => return,
        error.OutOfMemory => return err,
    };
    defer table.deinit(testing.allocator);

    const entries = table.entries[0..table.count];
    for (entries, 0..) |entry, index| {
        if (index > 0) try testing.expect(entries[index - 1].start < entry.start);
        try testing.expect(entry.size > 0);
        try testing.expect(entry.name < table.names.len);
        const hit = table.lookup(entry.start).?;
        try testing.expectEqual(@as(u64, 0), hit.inside);
        try testing.expect(hit.name.len > 0);
    }
    _ = table.lookup(smith.value(u64));
}

test "fuzz: a table from any bytes is consistent (zig build test --fuzz)" {
    try testing.fuzz({}, table_fuzz, .{});
}

test "the table fuzz body on random inputs (until --fuzz works in this Zig)" {
    var prng = std.Random.DefaultPrng.init(0x6e75736b75);
    var input: [2048]u8 = undefined;
    for (0..2000) |_| {
        const length = prng.random().uintAtMost(usize, input.len);
        prng.random().bytes(input[0..length]);
        var smith: testing.Smith = .{ .in = input[0..length] };
        try table_fuzz({}, &smith);
    }
}

test "a PLT stub is named name@plt, and a function before it with no size ends where it starts" {
    const strs = "\x00_init\x00main\x00memcpy@@GLIBC_2.14\x00";
    var syms: [3 * sym_bytes]u8 = @splat(0);
    sym_write(&syms, 0, 1, 0x12, 1, 0x401000, 0);
    sym_write(&syms, 1, 7, 0x12, 1, 0x401100, 0x40);
    sym_write(&syms, 2, 12, 0x12, 1, 0x401200, 0x10);
    const plt_strs = "\x00strcmp@plt\x00";
    var plt_syms: [2 * sym_bytes]u8 = @splat(0);
    sym_write(&plt_syms, 1, 1, 0x02, 1, 0x401020, 0x10);

    var table = try SymbolTable.init(testing.allocator, .{
        .segments = &segments_test,
        .symtab = &syms,
        .strtab = strs,
        .plt_symtab = &plt_syms,
        .plt_strtab = plt_strs,
    });
    defer table.deinit(testing.allocator);

    try testing.expectEqualStrings("_init", table.lookup(0x1005).?.name);
    try testing.expectEqualStrings("strcmp@plt", table.lookup(0x1025).?.name);
    try testing.expectEqual(@as(?Hit, null), table.lookup(0x1030));
    try testing.expectEqualStrings("main", table.lookup(0x1110).?.name);
    try testing.expectEqualStrings("memcpy", table.lookup(0x1200).?.name);
}
