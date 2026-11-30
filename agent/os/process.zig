//! Processes: checking a pid.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const File = @import("shared").File;

pub fn pid_valid(pid: u32) bool {
    if (pid == 0) return false;
    return pid <= std.math.maxInt(i32);
}

pub fn current_pid() u32 {
    const pid = linux.getpid();
    assert(pid > 0);
    return @intCast(pid);
}

pub fn file_open(pid: u32, path: []const u8) error{Unreadable}!File {
    var path_buffer: [4200]u8 = undefined;
    const full = std.fmt.bufPrintZ(&path_buffer, "/proc/{d}/root{s}", .{ pid, path }) catch
        return error.Unreadable;
    return File.open(full) catch error.Unreadable;
}

pub fn mapping_open(pid: u32, path: []const u8, start: u64, end: u64, inode: u64) error{Unreadable}!File {
    if (file_open(pid, path)) |opened| {
        if (same_file(opened, inode)) |file| return file;
    } else |_| {}
    if (start < end) {
        var path_buffer: [64]u8 = undefined;
        const mapping = std.fmt.bufPrintZ(&path_buffer, "/proc/{d}/map_files/{x}-{x}", .{
            pid,
            start,
            end,
        }) catch unreachable;
        if (File.open(mapping)) |file| return file else |_| {}
    }
    if (inode == 0 or path.len == 0 or path[0] != '/') return error.Unreadable;
    var own_buffer: [4200]u8 = undefined;
    const own = std.fmt.bufPrintZ(&own_buffer, "{s}", .{path}) catch return error.Unreadable;
    const opened = File.open(own) catch return error.Unreadable;
    return same_file(opened, inode) orelse error.Unreadable;
}

fn same_file(opened: File, inode: u64) ?File {
    var file = opened;
    const same = if (file.stat()) |found| inode == 0 or found.inode == inode else |_| true;
    if (same) return file;
    file.deinit();
    return null;
}

test "pid_valid refuses the pids that mean more than one process" {
    try std.testing.expect(!pid_valid(0));
    try std.testing.expect(pid_valid(1));
    try std.testing.expect(pid_valid(std.math.maxInt(i32)));
    try std.testing.expect(!pid_valid(@as(u32, std.math.maxInt(i32)) + 1));
}

test "a mapping of a process that has exited still opens by its path, if it is the same file" {
    const forked = std.c.fork();
    if (forked < 0) return error.SkipZigTest;
    if (forked == 0) std.c._exit(0);
    var status: c_int = 0;
    _ = std.c.waitpid(forked, &status, 0);
    const gone: u32 = @intCast(forked);

    var own = try file_open(current_pid(), "/bin/sh");
    const inode = (try own.stat()).inode;
    own.deinit();

    var file = try mapping_open(gone, "/bin/sh", 0x1000, 0x2000, inode);
    file.deinit();
    const other = mapping_open(gone, "/bin/sh", 0x1000, 0x2000, inode + 1);
    try std.testing.expectError(error.Unreadable, other);
    const unknown = mapping_open(gone, "/bin/sh", 0x1000, 0x2000, 0);
    try std.testing.expectError(error.Unreadable, unknown);
}

test "file_open reads a file as the process sees it" {
    var file = try file_open(current_pid(), "/bin/sh");
    file.deinit();
    try std.testing.expectError(error.Unreadable, file_open(current_pid(), "/no/such/file"));
}
