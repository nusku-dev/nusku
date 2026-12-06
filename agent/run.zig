//! A profiling run.

const std = @import("std");
const protocol = @import("shared").protocol;
const os = @import("os/os.zig");
const target_layer = @import("target/target.zig");
const metrics_layer = @import("metrics/metrics.zig");
const symbols_layer = @import("symbols/symbols.zig");
const message_file = @import("message.zig");
const log = @import("log.zig").agent;

const timer = os.timer;
const launch = os.launch;
const Timer = timer.Timer;
const PidFd = os.pidfd.PidFd;
const Cancel = os.cancel.Cancel;
const Target = target_layer.Target;
const Metrics = metrics_layer.Metrics;
const Symbols = symbols_layer.Symbols;

pub const Options = struct {
    pid: ?u32 = null,
    program: ?protocol.Program = null,
    metrics: std.EnumSet(protocol.Metric) = .initOne(.cpu),
    interval_ms: u32 = 1000,
    duration_s: u32 = 0,
    binaries: bool = true,
};
/// Each is valid until the next `next`.
pub const Event = protocol.RunEvent;

const tick_ms_max = 100;
const binary_steps_per_tick = 6;
const tick_ms_start = 25;
const start_ms = 1000;

const Source = enum { report_timer, tick_timer, target_exit, cancel };
const Poll = os.poll.Poll(Source);

const Layers = struct {
    target: Target,
    metrics: Metrics,
    symbols: Symbols,

    fn create(gpa: std.mem.Allocator, options: Options, pid: u32) !*Layers {
        const layers = try gpa.create(Layers);
        errdefer gpa.destroy(layers);
        layers.target = try Target.init(gpa, pid);
        errdefer layers.target.deinit(gpa);
        const target = &layers.target;
        try layers.metrics.init(gpa, target, .{ .metrics = options.metrics });
        errdefer layers.metrics.deinit(gpa);
        const binaries = options.binaries;
        try layers.symbols.init(gpa, binaries, target.pid, target.vdso_image(), target.kernel);
        layers.symbols.kernel_cached = true;
        return layers;
    }

    fn destroy(layers: *Layers, gpa: std.mem.Allocator) void {
        layers.symbols.deinit(gpa);
        layers.metrics.deinit(gpa);
        layers.target.deinit(gpa);
        gpa.destroy(layers);
    }
};

const Program = struct {
    keep_running: bool,
    ended: bool = false,
};

pub const Run = struct {
    gpa: std.mem.Allocator,
    pid: u32,
    program: ?Program,
    interval_ms: u32,
    layers: *Layers,
    pidfd: PidFd,
    cancel: Cancel,
    report_timer: Timer,
    tick_timer: Timer,
    poll: Poll,
    deadline_ns: ?u64,
    message: protocol.Message,
    message_arena: std.heap.ArenaAllocator,
    phase: enum { running, closing, ended },
    stop_reason: protocol.RunStop,
    binary_steps: u32,
    ticks_fast: bool,
    reports: u64,
    started_ns: u64,

    pub fn init(gpa: std.mem.Allocator, options: Options) !Run {
        errdefer |err| log.err("profiling failed", .{ .pid = if (options.pid != null) options.pid else 0, .cause = err });

        if (options.interval_ms == 0) return error.InvalidInterval;
        if (options.metrics.count() == 0) return error.NoMetrics;
        if ((options.pid == null) == (options.program == null)) return error.NoTarget;
        if (options.pid) |pid| if (!os.process.pid_valid(pid)) return error.InvalidPid;
        if (options.program) |program| if (program.argv.len == 0) return error.NoTarget;

        const pid = options.pid orelse try program_launch(gpa, options.program.?);

        errdefer if (options.program != null) launch.discard(pid);

        const layers = try Layers.create(gpa, options, pid);
        errdefer layers.destroy(gpa);
        var pidfd = try PidFd.init(pid);
        errdefer pidfd.deinit();
        var cancel = try Cancel.init();
        errdefer cancel.deinit();
        var report_timer = try Timer.init(options.interval_ms);
        errdefer report_timer.deinit();
        var tick_timer = try Timer.init(@min(tick_ms_start, options.interval_ms));
        errdefer tick_timer.deinit();

        log.info("profiling started", .{
            .pid = pid,
            .launched = options.program != null,
            .interval_ms = options.interval_ms,
            .duration_s = options.duration_s,
        });
        if (options.program != null) launch.release(pid);

        return .{
            .gpa = gpa,
            .pid = pid,
            .program = if (options.program) |program| .{
                .keep_running = program.keep_running,
            } else null,
            .interval_ms = options.interval_ms,
            .layers = layers,
            .pidfd = pidfd,
            .cancel = cancel,
            .report_timer = report_timer,
            .tick_timer = tick_timer,
            .poll = Poll.init(.init(.{
                .report_timer = report_timer.fd,
                .tick_timer = tick_timer.fd,
                .target_exit = pidfd.fd,
                .cancel = cancel.fd,
            })),
            .deadline_ns = timer.deadline_from(options.duration_s),
            .message = undefined,
            .message_arena = .init(gpa),
            .phase = .running,
            .stop_reason = .cancelled,
            .binary_steps = 0,
            .ticks_fast = true,
            .reports = 0,
            .started_ns = timer.monotonic_ns(),
        };
    }

    pub fn deinit(run: *Run) void {
        run.program_end();
        run.tick_timer.deinit();
        run.report_timer.deinit();
        run.layers.destroy(run.gpa);
        run.cancel.deinit();
        run.pidfd.deinit();
        run.message_arena.deinit();
        run.* = undefined;
    }

    pub fn next(run: *Run) !?Event {
        while (true) {
            switch (run.phase) {
                .ended => return null,
                .closing => return run.close(),
                .running => {},
            }
            if (run.binary_steps > 0) {
                run.binary_steps -= 1;
                if (run.layers.symbols.step()) |event| return event_of(event);
                run.binary_steps = 0;
            }
            if (try run.wait()) |event| return event;
        }
    }

    pub fn binary_want(run: *Run, wanted: bool) void {
        run.layers.symbols.want(if (wanted) .yes else .no);
    }

    pub fn binary_later(run: *Run) void {
        run.layers.symbols.want(.later);
    }

    pub fn binaries_resend(run: *Run) void {
        run.layers.symbols.resend();
    }

    /// Safe from any thread, and from a signal handler.
    pub fn stop(run: *const Run) void {
        run.cancel.trigger();
    }

    fn wait(run: *Run) !?Event {
        const ready = try run.poll.wait(timer.timeout_ms(run.deadline_ns));
        if (ready.contains(.tick_timer)) {
            _ = try run.tick_timer.expirations_read();
            try run.layers.metrics.tick(run.gpa, &run.layers.target);
            run.binary_steps = binary_steps_per_tick;
            try run.ticks_settle();
        }
        const due = ready.contains(.report_timer);
        if (due) _ = try run.report_timer.expirations_read();
        const stop_reason = stop_reason_of(ready, run.deadline_ns);
        if (!due and stop_reason == null) return null;
        if (stop_reason) |reason| {
            run.stop_reason = reason;
            run.phase = .closing;
        }
        return try run.report();
    }

    fn ticks_settle(run: *Run) !void {
        if (!run.ticks_fast) return;
        if (timer.monotonic_ns() - run.started_ns < start_ms * std.time.ns_per_ms) return;
        run.ticks_fast = false;
        try run.tick_timer.period_set(@min(tick_ms_max, run.interval_ms));
    }

    fn report(run: *Run) !Event {
        const layers = run.layers;
        const windows = try layers.metrics.collect(run.gpa, &layers.target);
        _ = run.message_arena.reset(.retain_capacity);
        run.message = try message_file.build(run.message_arena.allocator(), .{
            .pid = run.pid,
            .regions = layers.target.regions,
            .kernel = layers.target.kernel,
            .windows = &windows,
        });
        try layers.symbols.stacks_see(layers.target.regions, run.message.stacks);
        run.reports += 1;
        return .{ .report = &run.message };
    }

    fn close(run: *Run) Event {
        const symbols = &run.layers.symbols;
        symbols.stop();
        if (symbols.step()) |event| return event_of(event);
        run.phase = .ended;

        if (run.stop_reason == .target_exited) {
            if (run.program) |*program| program.ended = true;
        }
        run.program_end();
        log.info("profiling stopped", .{
            .pid = run.pid,
            .reason = run.stop_reason,
            .reports = run.reports,
            .seconds = (timer.monotonic_ns() - run.started_ns) / std.time.ns_per_s,
        });
        return .{ .stopped = run.stop_reason };
    }

    fn program_end(run: *Run) void {
        if (run.program) |*program| {
            if (program.keep_running or program.ended) return;
            launch.end(run.pid);
            program.ended = true;
        }
    }
};

fn program_launch(gpa: std.mem.Allocator, program: protocol.Program) !u32 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const pid = try launch.launch(arena.allocator(), program.argv);
    log.info("program launched", .{ .program = program.argv[0], .pid = pid });
    return pid;
}

fn event_of(event: symbols_layer.Event) Event {
    return switch (event) {
        .offer => |offered| .{ .binary_offer = offered },
        .begin => |header| .{ .binary_begin = header },
        .chunk => |chunk| .{ .binary_chunk = chunk },
        .end => .binary_end,
        .abort => .binary_abort,
    };
}

fn stop_reason_of(ready: std.EnumSet(Source), deadline_ns: ?u64) ?protocol.RunStop {
    if (ready.contains(.cancel)) return .cancelled;
    if (ready.contains(.target_exit)) return .target_exited;
    const deadline = deadline_ns orelse return null;
    return if (timer.monotonic_ns() >= deadline) .duration else null;
}

const testing = std.testing;
const child_process = @import("testing/process.zig");

const Seen = struct {
    reports: u32 = 0,
    samples: u64 = 0,
    offers: u32 = 0,
    begins: u32 = 0,
    chunks: u32 = 0,
    ends: u32 = 0,
    aborts: u32 = 0,
    stopped: ?protocol.RunStop = null,
    elapsed_ms: u64 = 0,

    fn of(options: Options) !?Seen {
        const started_ns = timer.monotonic_ns();
        var run = Run.init(testing.allocator, options) catch |err| switch (err) {
            error.PermissionDenied => return null,
            else => return err,
        };
        defer run.deinit();
        var seen = Seen{};
        while (try run.next()) |event| switch (event) {
            .report => |message| {
                seen.reports += 1;
                seen.samples += message.samples;
            },
            .binary_offer => {
                seen.offers += 1;
                run.binary_want(true);
            },
            .binary_begin => seen.begins += 1,
            .binary_chunk => seen.chunks += 1,
            .binary_end => seen.ends += 1,
            .binary_abort => seen.aborts += 1,
            .stopped => |reason| seen.stopped = reason,
        };
        seen.elapsed_ms = (timer.monotonic_ns() - started_ns) / std.time.ns_per_ms;
        return seen;
    }
};

test "a bad option is refused before anything is loaded" {
    try testing.expectError(error.InvalidPid, Run.init(testing.allocator, .{ .pid = 0 }));
    const no_interval = Run.init(testing.allocator, .{ .pid = 1, .interval_ms = 0 });
    try testing.expectError(error.InvalidInterval, no_interval);
    const no_metrics = Run.init(testing.allocator, .{ .pid = 1, .metrics = .initEmpty() });
    try testing.expectError(error.NoMetrics, no_metrics);
    try testing.expectError(error.NoTarget, Run.init(testing.allocator, .{}));
    const both = Run.init(testing.allocator, .{ .pid = 1, .program = .{ .argv = &.{"true"} } });
    try testing.expectError(error.NoTarget, both);
    const missing = Run.init(testing.allocator, .{ .program = .{ .argv = &.{"no-such-nusku"} } });
    try testing.expectError(error.ProgramNotFound, missing);
}

test "a launched program is profiled from its start, then ended or kept running (root)" {
    const busy = [_][]const u8{ "sh", "-c", "while :; do :; done" };
    for ([_]bool{ false, true }) |keep_running| {
        var run = Run.init(testing.allocator, .{
            .program = .{ .argv = &busy, .keep_running = keep_running },
            .interval_ms = 200,
            .duration_s = 1,
            .binaries = false,
        }) catch |err| switch (err) {
            error.PermissionDenied => return error.SkipZigTest,
            else => return err,
        };
        const pid = run.pid;
        var samples: u64 = 0;
        var stopped: ?protocol.RunStop = null;
        while (try run.next()) |event| switch (event) {
            .report => |message| samples += message.samples,
            .stopped => |reason| stopped = reason,
            else => {},
        };
        run.deinit();
        try testing.expectEqual(@as(?protocol.RunStop, .duration), stopped);
        try testing.expect(samples >= 40);

        var waited: u32 = 0;
        while (!launch.reaped(pid)) : (waited += 1) {
            if (keep_running and waited == 20) break;
            if (waited > 200) return error.NotEnded;
            timer.sleep_ms(10);
        }
        if (keep_running) {
            try testing.expect(!launch.reaped(pid));
            launch.discard(pid);
        }
    }
}

test "a run stops at its duration, then sends the binaries it sampled (root)" {
    const busy = [_][]const u8{ "sh", "-c", "while :; do :; done" };
    const seen = (try Seen.of(.{
        .program = .{ .argv = &busy },
        .interval_ms = 300,
        .duration_s = 1,
    })) orelse return error.SkipZigTest;

    std.debug.print("run: {d} reports, {d} samples, {d} ms; binaries: {d} offered, " ++
        "{d} begun, {d} chunks, {d} ended, {d} aborted\n", .{
        seen.reports, seen.samples, seen.elapsed_ms, seen.offers,
        seen.begins,  seen.chunks,  seen.ends,       seen.aborts,
    });
    try testing.expectEqual(@as(?protocol.RunStop, .duration), seen.stopped);
    // This includes sending the kernel symbols and each sampled binary, so its upper bound
    // depends on local I/O speed rather than how quickly the run stops at its deadline.
    try testing.expect(seen.elapsed_ms >= 1000);
    try testing.expect(seen.reports >= 3 and seen.reports <= 5);
    try testing.expect(seen.samples >= 40);
    try testing.expect(seen.begins >= 1);
    try testing.expectEqual(seen.begins, seen.ends + seen.aborts);
    try testing.expect(seen.aborts <= 1);
}

test "a run stops when the target exits (root)" {
    const child = try child_process.burner_spawn(30_000);
    defer child_process.child_reap(child);
    var run = Run.init(testing.allocator, .{
        .pid = child,
        .interval_ms = 200,
        .binaries = false,
    }) catch |err| switch (err) {
        error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    defer run.deinit();

    var seen = Seen{};
    var killed_ns: ?u64 = null;
    while (try run.next()) |event| switch (event) {
        .report => |message| {
            seen.reports += 1;
            seen.samples += message.samples;
            if (seen.reports == 2) {
                killed_ns = timer.monotonic_ns();
                child_process.child_kill(child);
            }
        },
        .stopped => |reason| seen.stopped = reason,
        else => {},
    };

    try testing.expectEqual(@as(?protocol.RunStop, .target_exited), seen.stopped);
    try testing.expect(seen.reports >= 2);
    try testing.expect(seen.samples >= 20);
    try testing.expectEqual(@as(u32, 0), seen.offers);
    try testing.expect(timer.monotonic_ns() - killed_ns.? < 5000 * std.time.ns_per_ms);
}

test "stop ends the run at its next wait, with its last report (root)" {
    const child = try child_process.burner_spawn(5000);
    defer child_process.child_reap(child);
    var run = Run.init(testing.allocator, .{ .pid = child, .binaries = false }) catch |err|
        switch (err) {
            error.PermissionDenied => return error.SkipZigTest,
            else => return err,
        };
    defer run.deinit();

    run.stop();
    const started_ns = timer.monotonic_ns();
    var reports: u32 = 0;
    var stopped: ?protocol.RunStop = null;
    while (try run.next()) |event| switch (event) {
        .report => reports += 1,
        .stopped => |reason| stopped = reason,
        else => {},
    };
    const elapsed_ms = (timer.monotonic_ns() - started_ns) / std.time.ns_per_ms;
    std.debug.print("stop: ended after {d} ms\n", .{elapsed_ms});
    try testing.expectEqual(@as(?protocol.RunStop, .cancelled), stopped);
    try testing.expectEqual(@as(u32, 1), reports);
    try testing.expect(elapsed_ms < 1000);
}
