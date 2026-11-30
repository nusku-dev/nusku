//! Symbols for a binary's PLT stubs: `strcmp@plt` for the stub its calls to strcmp go
//! through. A stub has no symbol of its own, so without these its samples took the name of
//! whatever came before: `_init`, often, whose size is 0.

const std = @import("std");
const elf = @import("shared").elf;

const sym_bytes = 24;
const rela_bytes = 24;
const stub_bytes = 16;
const stt_func = 2;
const stb_local = 0;
const r_x86_64_jump_slot = 7;
const stubs_max = 1 << 16;

pub const sections = [_][]const u8{
    ".rela.plt",
    ".dynsym",
    ".dynstr",
};

pub const Symbols = struct {
    symtab: []const u8 = &.{},
    strtab: []const u8 = &.{},
};

/// `image` holds the section headers and `sections`; null when the binary has no PLT.
pub fn symbols(arena: std.mem.Allocator, image: []const u8) !?Symbols {
    const rela = section_bytes(image, ".rela.plt") orelse return null;
    const dynsym = section_bytes(image, ".dynsym") orelse return null;
    const dynstr = section_bytes(image, ".dynstr") orelse return null;
    const count = rela.len / rela_bytes;
    if (count == 0 or count > stubs_max) return null;

    const plt = (elf.find(image, ".plt") catch return null);
    const plt_sec = (elf.find(image, ".plt.sec") catch return null);
    const plt_got = (elf.find(image, ".plt.got") catch return null);

    const stubs_start = if (plt_sec) |found|
        found.vaddr
    else if (plt) |found|
        found.vaddr + stub_bytes
    else
        return null;
    const stubs_section = plt_sec orelse plt.?;
    const stubs_end = stubs_section.vaddr + stubs_section.size;
    if (stubs_start + count * stub_bytes > stubs_end) return null;

    var symtab: std.ArrayList(u8) = .empty;
    var strtab: std.ArrayList(u8) = .empty;
    try strtab.append(arena, 0);
    try symtab.appendNTimes(arena, 0, sym_bytes);

    for (0..count) |index| {
        const entry = rela[index * rela_bytes ..][0..rela_bytes];
        const info = std.mem.readInt(u64, entry[8..16], .little);
        const address = stubs_start + index * stub_bytes;
        const name = if (info & 0xffffffff == r_x86_64_jump_slot)
            dynamic_name(dynsym, dynstr, info >> 32)
        else
            null;
        if (name) |found| {
            try symbol_add(arena, &symtab, &strtab, found, "@plt", address, stub_bytes);
        } else {
            try symbol_add(arena, &symtab, &strtab, "[plt]", "", address, stub_bytes);
        }
    }
    if (plt_sec != null) {
        if (plt) |lazy| try symbol_add(arena, &symtab, &strtab, "[plt]", "", lazy.vaddr, lazy.size);
    } else {
        try symbol_add(arena, &symtab, &strtab, "[plt]", "", plt.?.vaddr, stub_bytes);
    }
    if (plt_got) |got| try symbol_add(arena, &symtab, &strtab, "[plt]", "", got.vaddr, got.size);
    return .{ .symtab = symtab.items, .strtab = strtab.items };
}

fn dynamic_name(dynsym: []const u8, dynstr: []const u8, index: u64) ?[]const u8 {
    if (index == 0 or index >= dynsym.len / sym_bytes) return null;
    const at: usize = @intCast(index * sym_bytes);
    const name_at = std.mem.readInt(u32, dynsym[at..][0..4], .little);
    if (name_at >= dynstr.len) return null;
    const name = std.mem.sliceTo(dynstr[name_at..], 0);
    return if (name.len == 0) null else name;
}

fn symbol_add(
    arena: std.mem.Allocator,
    symtab: *std.ArrayList(u8),
    strtab: *std.ArrayList(u8),
    name: []const u8,
    suffix: []const u8,
    address: u64,
    size: u64,
) !void {
    if (size == 0) return;
    const name_at: u32 = @intCast(strtab.items.len);
    try strtab.appendSlice(arena, name);
    try strtab.appendSlice(arena, suffix);
    try strtab.append(arena, 0);

    var sym: [sym_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, sym[0..4], name_at, .little);
    sym[4] = (stb_local << 4) | stt_func;
    std.mem.writeInt(u16, sym[6..8], 1, .little);
    std.mem.writeInt(u64, sym[8..16], address, .little);
    std.mem.writeInt(u64, sym[16..24], size, .little);
    try symtab.appendSlice(arena, &sym);
}

fn section_bytes(image: []const u8, name: []const u8) ?[]const u8 {
    const found = (elf.find(image, name) catch return null) orelse return null;
    return elf.bytes_of(image, found);
}

const testing = std.testing;
const File = @import("shared").File;
const elf_file = @import("../elf/elf.zig").file;

test "a dynamic program's PLT stubs get name@plt, each inside its PLT section" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var file = File.open("/bin/sh") catch return error.SkipZigTest;
    defer file.deinit();
    var loaded = try elf_file.load(&file, &sections, 16 * 1024 * 1024);
    defer loaded.deinit();
    const found = try symbols(arena, loaded.bytes) orelse return error.SkipZigTest;

    const plt = try elf.find(loaded.bytes, ".plt");
    const plt_sec = try elf.find(loaded.bytes, ".plt.sec");
    var named: usize = 0;
    for (1..found.symtab.len / sym_bytes) |index| {
        const sym = found.symtab[index * sym_bytes ..][0..sym_bytes];
        const name_at = std.mem.readInt(u32, sym[0..4], .little);
        const name = std.mem.sliceTo(found.strtab[name_at..], 0);
        const address = std.mem.readInt(u64, sym[8..16], .little);
        const inside = for ([_]?elf.Section{ plt, plt_sec }) |section| {
            const in = section orelse continue;
            if (address >= in.vaddr and address < in.vaddr + in.size) break true;
        } else false;
        if (std.mem.endsWith(u8, name, "@plt")) {
            named += 1;
            try testing.expect(inside);
        }
    }
    try testing.expect(named > 10);
}
