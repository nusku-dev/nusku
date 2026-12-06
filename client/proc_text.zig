//! A process's name and command line, read once while it is alive: a profile keeps them
//! after the process is gone.

// TODO: MOVE THIS TO agent and send to client
const std = @import("std");
const linux = std.os.linux;

pub const name_max = 16;
pub const command_max = 512;

/// The process's name, as in /proc/<pid>/comm; empty when it can't be read.
pub fn name(pid: u32, buffer: *[name_max]u8) []const u8 {
    const got = read(pid, "comm", buffer);
    return std.mem.trimEnd(u8, got, "\n");
}

/// Its arguments joined by spaces, cut at `command_max`; empty when it can't be read.
pub fn command(pid: u32, buffer: *[command_max]u8) []const u8 {
    const got = read(pid, "cmdline", buffer);
    const text = std.mem.trimEnd(u8, got, "\x00");
    for (buffer[0..text.len]) |*byte| if (byte.* == 0) {
        byte.* = ' ';
    };
    return text;
}

fn read(pid: u32, file: []const u8, buffer: []u8) []u8 {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buffer, "/proc/{d}/{s}", .{ pid, file }) catch unreachable;
    const opened = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return buffer[0..0];
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    const got = linux.read(fd, buffer.ptr, buffer.len);
    if (linux.errno(got) != .SUCCESS) return buffer[0..0];
    return buffer[0..got];
}

const testing = std.testing;

test "this process's own name and command line" {
    const self: u32 = @intCast(linux.getpid());
    var name_buffer: [name_max]u8 = undefined;
    var command_buffer: [command_max]u8 = undefined;
    try testing.expect(name(self, &name_buffer).len > 0);
    const line = command(self, &command_buffer);
    try testing.expect(line.len > 0);
    try testing.expect(std.mem.indexOfScalar(u8, line, 0) == null);
}

test "a process that is gone reads as empty" {
    var name_buffer: [name_max]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), name(std.math.maxInt(u32) - 1, &name_buffer).len);
}
