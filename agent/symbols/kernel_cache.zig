//! The kernel's symbols kept on disk between runs. Reading /proc/kallsyms costs the kernel
//! about a second to write out; the symbols only change on a reboot (a new _text address,
//! so a new kernel id) or when a module comes or goes (a new /proc/modules).

const std = @import("std");
const shared = @import("shared");
const Symbols = @import("kernel_symbols.zig").Symbols;

const File = shared.File;
const Directory = shared.directory.Directory;

const linux = std.os.linux;

const magic = "NUSKUKS1";
const file_bytes_max = 128 * 1024 * 1024;
const modules_bytes_max = 256 * 1024;
const path_bytes_max = 4096;

/// $XDG_CACHE_HOME/nusku, else ~/.cache/nusku; null when neither is known.
pub fn dir_default(buffer: *[path_bytes_max]u8) ?[]const u8 {
    if (env("XDG_CACHE_HOME")) |base| {
        return std.fmt.bufPrint(buffer, "{s}/nusku", .{base}) catch null;
    }
    const home = env("HOME") orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/.cache/nusku", .{home}) catch null;
}

/// The symbols kept for this kernel and these modules, or null.
pub fn load(arena: std.mem.Allocator, dir: []const u8, kernel_id: []const u8) ?Symbols {
    const fingerprint = modules_fingerprint() orelse return null;
    var path_buffer: [path_bytes_max]u8 = undefined;
    const path = path_of(&path_buffer, dir, kernel_id, fingerprint, "") orelse return null;
    var file = File.open(path) catch return null;
    defer file.deinit();
    const size = file.size_bytes() catch return null;
    if (size < magic.len or size > file_bytes_max) return null;
    const bytes = arena.alloc(u8, @intCast(size)) catch return null;
    const got = file.read_at(bytes, 0) catch return null;
    if (got != bytes.len) return null;
    return decode(bytes, kernel_id, fingerprint);
}

/// Keeps the symbols for the next run; a failure only costs that run the read.
pub fn store(dir: []const u8, kernel_id: []const u8, symbols: *const Symbols) void {
    const fingerprint = modules_fingerprint() orelse return;
    dir_make(dir) catch return;
    var path_buffer: [path_bytes_max]u8 = undefined;
    var temporary_buffer: [path_bytes_max]u8 = undefined;
    const path = path_of(&path_buffer, dir, kernel_id, fingerprint, "") orelse return;
    const temporary = path_of(&temporary_buffer, dir, kernel_id, fingerprint, ".tmp") orelse
        return;
    var header: [64 + 8 * 5]u8 = undefined;
    const head = encode_header(&header, kernel_id, fingerprint, symbols) orelse return;
    const parts = [_][]const u8{ head, symbols.symtab, symbols.strtab };
    file_write(temporary, &parts) catch {
        _ = linux.unlink(temporary);
        return;
    };
    if (linux.errno(linux.rename(temporary, path)) != .SUCCESS) {
        _ = linux.unlink(temporary);
        return;
    }
    others_remove(dir, std.fs.path.basename(path));
}

/// The files kept for an older boot or other modules: only the newest is kept.
fn others_remove(dir: []const u8, kept: []const u8) void {
    var dir_buffer: [path_bytes_max]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&dir_buffer, "{s}", .{dir}) catch return;
    var directory = Directory.open(dir_z) catch return;
    defer directory.deinit();
    var names: [16][64]u8 = undefined;
    var lengths: [16]usize = undefined;
    var count: usize = 0;
    while (directory.next() catch null) |name| {
        if (!std.mem.startsWith(u8, name, "kallsyms-") or std.mem.eql(u8, name, kept)) continue;
        if (count == names.len or name.len > 64) continue;
        @memcpy(names[count][0..name.len], name);
        lengths[count] = name.len;
        count += 1;
    }
    for (names[0..count], lengths[0..count]) |*name, length| {
        var path_buffer: [path_bytes_max]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buffer, "{s}/{s}", .{ dir, name[0..length] }) catch
            continue;
        _ = linux.unlink(path);
    }
}

/// A hash of the modules loaded, where each sits: a module loaded or removed gives another.
/// Only name, size and address count: a line's use count changes all the time.
fn modules_fingerprint() ?u64 {
    var file = File.open("/proc/modules") catch return null;
    defer file.deinit();
    var buffer: [modules_bytes_max]u8 = undefined;
    var total: usize = 0;
    while (total < buffer.len) {
        const got = file.read(buffer[total..]) catch return null;
        if (got == 0) break;
        total += got;
    }
    return fingerprint_of(buffer[0..total]);
}

fn fingerprint_of(modules: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var lines = std.mem.splitScalar(u8, modules, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        var index: usize = 0;
        while (fields.next()) |field| : (index += 1) {
            if (index == 0 or index == 1 or index == 5) {
                hasher.update(field);
                hasher.update(" ");
            }
        }
        hasher.update("\n");
    }
    return hasher.final();
}

fn path_of(buffer: *[path_bytes_max]u8, dir: []const u8, kernel_id: []const u8, fingerprint: u64, suffix: []const u8) ?[:0]const u8 {
    const key = std.hash.Wyhash.hash(fingerprint, kernel_id);
    const name = "{s}/kallsyms-{x:0>16}.bin{s}";
    return std.fmt.bufPrintZ(buffer, name, .{ dir, key, suffix }) catch null;
}

/// magic, id length, id, fingerprint, count, symtab length, strtab length, then both.
fn encode_header(buffer: []u8, kernel_id: []const u8, fingerprint: u64, symbols: *const Symbols) ?[]const u8 {
    if (kernel_id.len > 64) return null;
    var w: std.Io.Writer = .fixed(buffer);
    w.writeAll(magic) catch return null;
    w.writeInt(u32, @intCast(kernel_id.len), .little) catch return null;
    w.writeAll(kernel_id) catch return null;
    w.writeInt(u64, fingerprint, .little) catch return null;
    w.writeInt(u64, symbols.count, .little) catch return null;
    w.writeInt(u64, symbols.symtab.len, .little) catch return null;
    w.writeInt(u64, symbols.strtab.len, .little) catch return null;
    return w.buffered();
}

fn decode(bytes: []const u8, kernel_id: []const u8, fingerprint: u64) ?Symbols {
    var r: std.Io.Reader = .fixed(bytes);
    const found_magic = r.take(magic.len) catch return null;
    if (!std.mem.eql(u8, found_magic, magic)) return null;
    const id_len = r.takeInt(u32, .little) catch return null;
    if (id_len != kernel_id.len) return null;
    const found_id = r.take(id_len) catch return null;
    if (!std.mem.eql(u8, found_id, kernel_id)) return null;
    if ((r.takeInt(u64, .little) catch return null) != fingerprint) return null;
    const count = r.takeInt(u64, .little) catch return null;
    const symtab_len = r.takeInt(u64, .little) catch return null;
    const strtab_len = r.takeInt(u64, .little) catch return null;
    const symtab = r.take(@intCast(symtab_len)) catch return null;
    const strtab = r.take(@intCast(strtab_len)) catch return null;
    if (symtab.len % 24 != 0 or count == 0) return null;
    return .{ .symtab = symtab, .strtab = strtab, .count = @intCast(count) };
}

fn env(name: [*:0]const u8) ?[]const u8 {
    const value = std.mem.span(std.c.getenv(name) orelse return null);
    return if (value.len > 0 and value[0] == '/') value else null;
}

fn dir_make(path: []const u8) !void {
    if (path.len == 0 or path.len >= path_bytes_max or path[0] != '/') return error.NoDirectory;
    var buffer: [path_bytes_max]u8 = undefined;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end != path.len and path[end] != '/') continue;
        @memcpy(buffer[0..end], path[0..end]);
        buffer[end] = 0;
        switch (linux.errno(linux.mkdir(buffer[0..end :0], 0o700))) {
            .SUCCESS, .EXIST => {},
            else => return error.NoDirectory,
        }
    }
}

fn file_write(path: [:0]const u8, parts: []const []const u8) !void {
    const flags = linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const opened = linux.open(path, flags, 0o600);
    if (linux.errno(opened) != .SUCCESS) return error.Unwritable;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    for (parts) |bytes| {
        var written: usize = 0;
        while (written < bytes.len) {
            const result = linux.write(fd, bytes[written..].ptr, bytes.len - written);
            switch (linux.errno(result)) {
                .SUCCESS => written += result,
                .INTR => continue,
                else => return error.Unwritable,
            }
        }
    }
}

const testing = std.testing;

test "kept symbols come back for the same kernel and modules, and not for another kernel" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (modules_fingerprint() == null) return error.SkipZigTest;
    const dir = try std.fmt.allocPrint(arena, "/tmp/nusku-kallsyms-test-{d}", .{linux.getpid()});

    var symtab: [48]u8 = @splat(0);
    symtab[24] = 1;
    const symbols = Symbols{ .symtab = &symtab, .strtab = "\x00start_kernel\x00", .count = 1 };
    store(dir, "kernel-a", &symbols);
    defer {
        var buffer: [path_bytes_max]u8 = undefined;
        if (modules_fingerprint()) |fingerprint| {
            if (path_of(&buffer, dir, "kernel-a", fingerprint, "")) |path| _ = linux.unlink(path);
        }
        _ = linux.rmdir(arena.dupeZ(u8, dir) catch unreachable);
    }

    const back = load(arena, dir, "kernel-a") orelse return error.NotKept;
    try testing.expectEqual(@as(usize, 1), back.count);
    try testing.expectEqualSlices(u8, &symtab, back.symtab);
    try testing.expectEqualStrings("\x00start_kernel\x00", back.strtab);
    try testing.expect(load(arena, dir, "kernel-b") == null);
}

test "the modules fingerprint follows names, sizes and addresses, not use counts" {
    const before = "veth 45056 0 - Live 0x0000000000000000\n" ++
        "xt_nat 12288 30 - Live 0x0000000000000000\n";
    const used = "veth 45056 3 - Live 0x0000000000000000\n" ++
        "xt_nat 12288 31 - Live 0x0000000000000000\n";
    const loaded = before ++ "vfat 24576 0 - Live 0x0000000000000000\n";
    try testing.expectEqual(fingerprint_of(before), fingerprint_of(used));
    try testing.expect(fingerprint_of(before) != fingerprint_of(loaded));
}
