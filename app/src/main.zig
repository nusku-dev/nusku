const std = @import("std");
const webui = @import("webui");
const build_options = @import("build_options");
const api = @import("api/api.zig");
const static = @import("static.zig");

const vite_url = "http://127.0.0.1:5173/";
const web_port_default = 80;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (version_asked(args)) {
        const name = if (build_options.web) "nusku-web" else "nusku-app";
        var buffer: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "{s} {s}\n", .{ name, build_options.version }) catch unreachable;
        _ = std.os.linux.write(1, line.ptr, line.len);
        return 0;
    }
    webui.setConfig(.multi_client, true);
    const window = webui.newWindow();
    window.setSize(1280, 800);
    window.setMinimumSize(800, 500);
    window.setCenter();

    try api.bind(window);

    if (build_options.dev) {
        try window.setPort(build_options.dev_port);
    } else {
        window.setFileHandler(static.serve);
    }
    stop_signals_catch();
    if (build_options.web) {
        serve(window, args) catch return 1;
    } else if (try open(window)) {
        while (webui.waitAsync() and !stopping.load(.acquire)) pause();
        window.close();
        webui.exit();
    } else {
        while (!stopping.load(.acquire)) pause();
    }

    webui.clean();
    api.deinit();
    return 0;
}

const show_tries = 3;

fn open(window: webui) !bool {
    const content: [:0]const u8 = if (build_options.dev) vite_url else "index.html";
    for (0..show_tries) |_| {
        window.show(content) catch continue;
        return true;
    }
    const served = try window.startServer(content);
    const url = if (build_options.dev) vite_url else served;
    std.debug.print("nusku-app: no window opened; open {s} in a browser\n", .{url});
    webui.setTimeout(0);
    return false;
}

var stopping = std.atomic.Value(bool).init(false);

fn on_stop(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
}

fn stop_signals_catch() void {
    const action = std.posix.Sigaction{
        .handler = .{ .handler = on_stop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);
    std.posix.sigaction(.TERM, &action, null);
    std.posix.sigaction(.HUP, &action, null);
}

fn pause() void {
    const interval = std.os.linux.timespec{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&interval, null);
}

const Settings = struct { port: u16, public: bool };

fn serve(window: webui, args: []const [:0]const u8) !void {
    const settings = settings_read(args) catch {
        std.debug.print("usage: nusku-web [--port N] [--public] [--version]\n", .{});
        return error.InvalidUsage;
    };
    if (!build_options.dev) window.setPort(settings.port) catch return port_fail(settings.port);
    window.setPublic(settings.public);
    webui.setTimeout(0);
    const content: [:0]const u8 = if (build_options.dev) vite_url else "index.html";
    const served = window.startServer(content) catch return port_fail(settings.port);
    std.debug.print("nusku-web: open {s} in a browser (Ctrl-C to stop)\n", .{served});
    if (settings.public) {
        std.debug.print("nusku-web: listening on every network: anyone who reaches this port " ++
            "can profile this machine, with no password\n", .{});
    }
    while (!stopping.load(.acquire)) pause();
}

fn port_fail(port: u16) error{PortUnavailable} {
    std.debug.print("nusku-web: cannot serve on port {d}: in use, or not allowed\n", .{port});
    if (port < 1024 and std.os.linux.geteuid() != 0) {
        std.debug.print("nusku-web: a port under 1024 needs root or CAP_NET_BIND_SERVICE; " ++
            "or pick another with --port 8080\n", .{});
    }
    return error.PortUnavailable;
}

fn settings_read(args: []const [:0]const u8) !Settings {
    var settings = Settings{ .port = web_port_default, .public = false };
    if (std.c.getenv("NUSKU_PORT")) |text| {
        settings.port = try std.fmt.parseInt(u16, std.mem.span(text), 10);
    }
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--public")) {
            settings.public = true;
        } else if (std.mem.eql(u8, arg, "--port") and index + 1 < args.len) {
            index += 1;
            settings.port = try std.fmt.parseInt(u16, args[index], 10);
        } else {
            return error.InvalidUsage;
        }
    }
    if (settings.port == 0) return error.InvalidUsage;
    return settings;
}

fn version_asked(args: []const [:0]const u8) bool {
    if (args.len < 2) return false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) return true;
    }
    return false;
}

test {
    _ = api;
    _ = static;
}

test "--version or -v anywhere asks for the version, and nothing else does" {
    try std.testing.expect(version_asked(&.{ "nusku-app", "--version" }));
    try std.testing.expect(version_asked(&.{ "nusku-web", "--port", "8080", "-v" }));
    try std.testing.expect(!version_asked(&.{"nusku-app"}));
    try std.testing.expect(!version_asked(&.{ "nusku-web", "--port", "8080" }));
}
