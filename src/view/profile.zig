//! A profile as text.

const std = @import("std");
const server = @import("server");
const protocol = @import("shared").protocol;
const term = @import("../term/term.zig");

const assert = std.debug.assert;
const Style = term.Style;
const Writer = std.Io.Writer;
const Frame = server.Frame;
const Profile = server.Profile;

pub const Summary = struct {
    pid: u32,
    name: ?[]const u8 = null,
    elapsed_ms: u64 = 0,
    reason: ?protocol.RunStop,
    part: ?Part = null,
    live_hint: []const u8 = "Ctrl-C to stop",

    pub const Part = struct { from_s: u64, to_s: ?u64 };
};

pub const Options = struct {
    top: usize = 20,
    cutoff_tenths: u64 = 10,
    color: bool = false,
};

pub fn write(
    w: *Writer,
    arena: std.mem.Allocator,
    profile: *const Profile,
    summary: Summary,
    options: Options,
) !void {
    const style = Style{ .color = options.color };
    _ = try header_write(w, style, profile, summary);
    if (profile.samples == 0) {
        try w.print("\n  {s}No samples:{s} the process was never on a CPU while it was " ++
            "profiled.\n", .{ style.on(term.yellow), style.off() });
        return;
    }
    var names = Names{ .arena = arena };
    const functions = try functions_rank(arena, &names, profile.stacks, true);
    _ = try functions_write(w, style, functions, profile.samples, options.top);

    var tree = try Tree.build(arena, &names, profile.stacks);
    try tree.write(w, style, profile.samples, options.cutoff_tenths);
    try quality_write(w, style, arena, profile);
}

pub fn live_write(
    w: *Writer,
    arena: std.mem.Allocator,
    profile: *const Profile,
    summary: Summary,
    options: Options,
    lines_before: usize,
) !usize {
    assert(summary.reason == null);
    try term.lines_erase(w, lines_before);
    const style = Style{ .color = options.color };
    var lines = try header_write(w, style, profile, summary);
    if (profile.samples == 0) {
        try w.print("\n  {s}waiting for samples\u{2026}{s}\n", .{
            style.on(term.dim),
            style.off(),
        });
        return lines + 2;
    }
    var names = Names{ .arena = arena };
    const functions = try functions_rank(arena, &names, profile.stacks, false);
    lines += try functions_write(w, style, functions, profile.samples, options.top);
    try w.flush();
    return lines;
}

pub fn folded_write(w: *Writer, arena: std.mem.Allocator, profile: *const Profile) !void {
    var names = Names{ .arena = arena };
    for (profile.stacks) |stack| {
        if (stack.frames.len == 0) continue;
        if (!stack.complete) {
            try w.writeAll(if (go_switch(stack)) go_marker ++ ";" else "[incomplete];");
        }
        var position = stack.frames.len;
        while (position > 0) {
            position -= 1;
            const frame = stack.frames[position];
            try w.writeAll(try names.of(frame));
            if (frame.kernel and frame.function != null) try w.writeAll("_[k]");
            if (position > 0) try w.writeByte(';');
        }
        try w.print(" {d}\n", .{stack.samples});
    }
}

fn header_write(w: *Writer, style: Style, profile: *const Profile, summary: Summary) !usize {
    const lines: usize = 2;
    const separator = " \u{00b7} ";
    try w.print("\n  {s}nusku{s}  ", .{ style.on(term.bold_cyan), style.off() });
    if (summary.name) |name| try w.print("{s}{s}{s} ", .{ style.on(term.bold), name, style.off() });
    try w.print("{s}[pid {d}]{s}{s}", .{ style.on(term.dim), summary.pid, separator, style.off() });
    try w.print("{d}.{d} s", .{ summary.elapsed_ms / 1000, summary.elapsed_ms % 1000 / 100 });
    try w.print("{s}{s}{s}", .{ style.on(term.dim), separator, style.off() });
    try w.print("{d} samples at {d} Hz", .{ profile.samples, profile.sample_hz });
    if (summary.part) |part| {
        try w.print("{s}{s}seconds {d} to ", .{ style.on(term.dim), separator, part.from_s });
        if (part.to_s) |to_s| try w.print("{d}{s}", .{ to_s, style.off() }) else {
            try w.print("the end{s}", .{style.off()});
        }
    }
    const reason = summary.reason orelse {
        try w.print("{s}{s}live \u{00b7} {s}{s}\n", .{
            style.on(term.dim),
            separator,
            summary.live_hint,
            style.off(),
        });
        return lines + try losses_write(w, style, profile);
    };
    try w.print("{s}{s}{s}{s}\n", .{
        style.on(term.dim),
        separator,
        style.off(),
        switch (reason) {
            .duration => "duration reached",
            .target_exited => "process exited",
            .cancelled => "interrupted",
        },
    });
    return lines + try losses_write(w, style, profile);
}

fn losses_write(w: *Writer, style: Style, profile: *const Profile) !usize {
    var lines: usize = 0;
    if (profile.samples_lost > 0) {
        try w.print("  {s}! {d} samples lost: the kernel's buffer was full{s}\n", .{
            style.on(term.yellow),
            profile.samples_lost,
            style.off(),
        });
        lines += 1;
    }
    if (profile.windows_rejected > 0) {
        try w.print("  {s}! {d} reports lost: too big to keep{s}\n", .{
            style.on(term.yellow),
            profile.windows_rejected,
            style.off(),
        });
        lines += 1;
    }
    return lines;
}

const Function = struct {
    name: []const u8,
    module: ?[]const u8,
    self: u64,
    total: u64,
    inlined: u64 = 0,
    lines: std.StringHashMapUnmanaged(LineCount) = .empty,
    hot: ?[]const u8 = null,
};

const LineCount = struct { self: u64 = 0, total: u64 = 0 };

/// With `with_lines`, each function also gets the source line it spent the most time on.
fn functions_rank(
    arena: std.mem.Allocator,
    names: *Names,
    stacks: []const server.SymbolStack,
    with_lines: bool,
) ![]Function {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    var functions: std.ArrayList(Function) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;

    for (stacks) |stack| {
        seen.clearRetainingCapacity();
        for (stack.frames, 0..) |frame, position| {
            const name = try names.of(frame);
            const entry = try index.getOrPut(arena, name);
            if (!entry.found_existing) {
                entry.value_ptr.* = functions.items.len;
                try functions.append(arena, .{
                    .name = name,
                    .module = module_of(frame),
                    .self = 0,
                    .total = 0,
                });
            }
            const function = &functions.items[entry.value_ptr.*];
            const self = if (position == 0) stack.samples else 0;
            function.self += self;
            const first = !name_seen(seen.items, name);
            const total = if (first) stack.samples else 0;
            if (with_lines) try line_count(arena, function, frame, self, total);
            if (!first) continue;
            try seen.append(arena, name);
            function.total += stack.samples;
            if (frame.inlined) function.inlined += stack.samples;
        }
    }
    if (with_lines) for (functions.items) |*function| hot_line_pick(function);
    std.mem.sortUnstable(Function, functions.items, {}, function_more);
    return functions.items;
}

fn line_count(
    arena: std.mem.Allocator,
    function: *Function,
    frame: Frame,
    self: u64,
    total: u64,
) !void {
    const file = frame.file orelse return;
    const line = frame.line orelse return;
    const key = try std.fmt.allocPrint(arena, "{s}:{d}", .{ std.fs.path.basename(file), line });
    const entry = try function.lines.getOrPut(arena, key);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    entry.value_ptr.self += self;
    entry.value_ptr.total += total;
}

fn hot_line_pick(function: *Function) void {
    var best: ?LineCount = null;
    var entries = function.lines.iterator();
    while (entries.next()) |entry| {
        const count = entry.value_ptr.*;
        const better = if (best) |old|
            count.self > old.self or (count.self == old.self and count.total > old.total)
        else
            true;
        if (better) {
            best = count;
            function.hot = entry.key_ptr.*;
        }
    }
}

fn name_seen(seen: []const []const u8, name: []const u8) bool {
    for (seen) |other| {
        if (same(other, name)) return true;
    }
    return false;
}

fn function_more(_: void, a: Function, b: Function) bool {
    if (a.self != b.self) return a.self > b.self;
    if (a.total != b.total) return a.total > b.total;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn functions_write(
    w: *Writer,
    style: Style,
    functions: []const Function,
    samples: u64,
    top: usize,
) !usize {
    var running: usize = 0;
    while (running < functions.len and functions[running].self > 0) running += 1;
    const shown = functions[0..@min(running, top)];
    try w.print("\n  {s}Top functions{s}", .{ style.on(term.bold), style.off() });
    try w.print("  {s}by self time, {d} of {d} that ran{s}\n", .{
        style.on(term.dim),
        shown.len,
        running,
        style.off(),
    });
    try w.print("    {s}{s:<17}  {s:<17}  {s}{s}\n", .{
        style.on(term.dim),
        "SELF",
        "TOTAL",
        "FUNCTION",
        style.off(),
    });
    for (shown) |function| {
        try w.writeAll("    ");
        try share_write(w, style, function.self, samples, true);
        try w.writeAll("  ");
        if (function.module == null and function.name[0] == '[') {
            try w.print("{s}     \u{2013}{s}           ", .{ style.on(term.dim), style.off() });
        } else {
            try share_write(w, style, function.total, samples, true);
        }
        try w.writeAll("  ");
        try term.text_cut_write(w, function.name, name_width_max);
        if (function.module) |module| {
            try w.print("  {s}{s}{s}", .{ style.on(term.dim), module, style.off() });
        }
        if (function.hot) |hot| {
            try w.print("  {s}{s}{s}", .{ style.on(term.dim), hot, style.off() });
        }
        if (function.inlined * 2 >= function.total and function.inlined > 0) {
            try w.print("  {s}inlined{s}", .{ style.on(term.cyan), style.off() });
        }
        try w.writeByte('\n');
    }
    return 3 + shown.len;
}

const Tree = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayList(Node),

    const Node = struct {
        name: []const u8,
        module: ?[]const u8,
        total: u64 = 0,
        self: u64 = 0,
        recursive: bool = false,
        inlined: bool = false,
        children: std.ArrayList(u32) = .empty,
    };

    const incomplete = "[walk stopped]";

    fn build(arena: std.mem.Allocator, names: *Names, stacks: []const server.SymbolStack) !Tree {
        var tree = Tree{ .arena = arena, .nodes = .empty };
        try tree.nodes.append(arena, .{ .name = "", .module = null });
        for (stacks) |stack| try tree.add(names, stack);
        for (tree.nodes.items) |*node| {
            std.mem.sortUnstable(u32, node.children.items, &tree, child_more);
        }
        return tree;
    }

    fn add(tree: *Tree, names: *Names, stack: server.SymbolStack) !void {
        var current: u32 = 0;
        tree.nodes.items[0].total += stack.samples;
        if (!stack.complete) {
            const marker = if (go_switch(stack)) go_marker else incomplete;
            current = try tree.step(current, marker, null, stack.samples);
        }

        var position = stack.frames.len;
        while (position > 0) {
            position -= 1;
            const frame = stack.frames[position];
            const name = try names.of(frame);
            if (current != 0 and same(tree.nodes.items[current].name, name)) {
                tree.nodes.items[current].recursive = true;
                continue;
            }
            current = try tree.step(current, name, module_of(frame), stack.samples);
            if (frame.inlined) tree.nodes.items[current].inlined = true;
        }
        tree.nodes.items[current].self += stack.samples;
    }

    fn step(tree: *Tree, parent: u32, name: []const u8, module: ?[]const u8, samples: u64) !u32 {
        const child = for (tree.nodes.items[parent].children.items) |child| {
            if (same(tree.nodes.items[child].name, name)) break child;
        } else child: {
            const index: u32 = @intCast(tree.nodes.items.len);
            try tree.nodes.append(tree.arena, .{ .name = name, .module = module });
            try tree.nodes.items[parent].children.append(tree.arena, index);
            break :child index;
        };
        tree.nodes.items[child].total += samples;
        return child;
    }

    fn child_more(tree: *const Tree, a: u32, b: u32) bool {
        return tree.nodes.items[a].total > tree.nodes.items[b].total;
    }

    fn write(tree: *const Tree, w: *Writer, style: Style, samples: u64, cutoff_tenths: u64) !void {
        try w.print("\n  {s}Call tree{s}", .{ style.on(term.bold), style.off() });
        try w.print("  {s}outermost frame first, hiding branches under {d}.{d}%{s}\n", .{
            style.on(term.dim),
            cutoff_tenths / 10,
            cutoff_tenths % 10,
            style.off(),
        });
        const context = Context{ .w = w, .style = style, .samples = samples };
        try tree.children_write(&context, 0, "", cutoff_tenths);
    }

    const Context = struct { w: *Writer, style: Style, samples: u64 };

    fn children_write(
        tree: *const Tree,
        context: *const Context,
        parent: u32,
        prefix: []const u8,
        cutoff_tenths: u64,
    ) !void {
        const children = tree.nodes.items[parent].children.items;
        var shown: usize = 0;
        var hidden_samples: u64 = 0;
        for (children) |child| {
            if (tenths(tree.nodes.items[child].total, context.samples) >= cutoff_tenths) {
                shown += 1;
            } else {
                hidden_samples += tree.nodes.items[child].total;
            }
        }
        const hidden = children.len - shown;
        const branches = shown + @intFromBool(hidden > 0) > 1;

        for (children[0..shown], 0..) |child, position| {
            const last = position + 1 == shown and hidden == 0;
            const head = if (!branches) "" else if (last) tee_last else tee;
            const rest = if (!branches) "" else if (last) "   " else bar_vertical;
            try tree.node_write(context, child, parent, prefix, head);
            const deeper = try std.mem.concat(tree.arena, u8, &.{ prefix, rest });
            try tree.children_write(context, child, deeper, cutoff_tenths);
        }
        if (hidden > 0) {
            const w = context.w;
            try w.writeAll("  ");
            try share_write(w, context.style, hidden_samples, context.samples, false);
            try w.print("  {s}{s}{s}\u{2026} {d} more{s}\n", .{
                context.style.on(term.dim),
                prefix,
                if (branches) tee_last else "",
                hidden,
                context.style.off(),
            });
        }
    }

    const tee = "\u{251c}\u{2500} ";
    const tee_last = "\u{2514}\u{2500} ";
    const bar_vertical = "\u{2502}  ";

    fn node_write(
        tree: *const Tree,
        context: *const Context,
        index: u32,
        parent: u32,
        prefix: []const u8,
        head: []const u8,
    ) !void {
        const w = context.w;
        const style = context.style;
        const node = &tree.nodes.items[index];
        try w.writeAll("  ");
        try share_write(w, style, node.total, context.samples, false);
        try w.writeAll("  ");
        if (prefix.len + head.len > 0) {
            try w.print("{s}{s}{s}{s}", .{ style.on(term.dim), prefix, head, style.off() });
        }
        try term.text_cut_write(w, node.name, name_width_max);
        if (node.recursive) try w.print(" {s}\u{21bb}{s}", .{ style.on(term.cyan), style.off() });
        if (node.inlined) try w.print(" {s}inlined{s}", .{ style.on(term.cyan), style.off() });
        if (node.self > 0 and node.children.items.len > 0) {
            const share = tenths(node.self, context.samples);
            try w.print("  {s}self {d}.{d}%{s}", .{
                style.on(term.dim),
                share / 10,
                share % 10,
                style.off(),
            });
        }
        const parent_module = tree.nodes.items[parent].module;
        if (node.module) |module| {
            const changed = parent_module == null or !std.mem.eql(u8, parent_module.?, module);
            if (changed) try w.print("  {s}{s}{s}", .{ style.on(term.dim), module, style.off() });
        }
        try w.writeByte('\n');
    }
};

const Gap = struct { module: []const u8, unnamed: u64 = 0, no_lines: u64 = 0 };

/// What the profile cannot show: stacks cut short, code with no name or no line.
fn quality_write(
    w: *Writer,
    style: Style,
    arena: std.mem.Allocator,
    profile: *const Profile,
) !void {
    var incomplete: u64 = 0;
    var switched: u64 = 0;
    var unnamed: u64 = 0;
    var gaps: std.StringArrayHashMapUnmanaged(Gap) = .empty;
    for (profile.stacks) |stack| {
        if (go_switch(stack)) {
            switched += stack.samples;
        } else if (!stack.complete) {
            incomplete += stack.samples;
        }
        if (stack.frames.len > 0 and stack.frames[0].function == null) unnamed += stack.samples;
        try gaps_count(arena, &gaps, stack);
    }
    const samples = profile.samples;
    try w.print("\n  {s}Quality{s}\n", .{ style.on(term.bold), style.off() });
    if (incomplete == 0) {
        try quality_line(w, style, true, "every stack is whole, out to the program's start", .{});
    } else {
        const share = tenths(@min(incomplete, samples), samples);
        const text = "{d}.{d}% of samples have a stack cut short: " ++
            "the unwinder could not go further, their callers are missing";
        try quality_line(w, style, false, text, .{ share / 10, share % 10 });
    }
    if (switched > 0) {
        const share = tenths(@min(switched, samples), samples);
        const text = "{d}.{d}% of samples stop where Go switches to its system stack: " ++
            "following it needs the binary's DWARF (it was built with -ldflags=-w?)";
        try quality_line(w, style, false, text, .{ share / 10, share % 10 });
    }
    if (unnamed == 0) {
        try quality_line(w, style, true, "every sample ran in code with a name", .{});
    } else {
        const share = tenths(@min(unnamed, samples), samples);
        try quality_line(w, style, false, "{d}.{d}% of samples ran in code with no name", .{
            share / 10,
            share % 10,
        });
    }
    if (profile.samples_lost == 0) try quality_line(w, style, true, "no samples lost", .{});
    try gaps_write(w, style, gaps.values(), samples);
}

fn gaps_count(
    arena: std.mem.Allocator,
    gaps: *std.StringArrayHashMapUnmanaged(Gap),
    stack: server.SymbolStack,
) !void {
    var counted_names: [8][]const u8 = undefined;
    var lined: [8][]const u8 = undefined;
    var names_count: usize = 0;
    var lined_count: usize = 0;
    for (stack.frames) |frame| {
        if (frame.kernel) continue;
        const module = frame.module orelse continue;
        if (std.mem.eql(u8, module, "[vdso]")) continue;

        if (frame.function) |function| {
            if (seen_in(lined[0..lined_count], module)) continue;
            if (lined_count < lined.len) {
                lined[lined_count] = module;
                lined_count += 1;
            }
            if (frame.file != null or plt_stub(function)) continue;
            const entry = try gaps.getOrPut(arena, module);
            if (!entry.found_existing) entry.value_ptr.* = .{ .module = module };
            entry.value_ptr.no_lines += stack.samples;
        } else {
            if (seen_in(counted_names[0..names_count], module)) continue;
            if (names_count < counted_names.len) {
                counted_names[names_count] = module;
                names_count += 1;
            }
            const entry = try gaps.getOrPut(arena, module);
            if (!entry.found_existing) entry.value_ptr.* = .{ .module = module };
            entry.value_ptr.unnamed += stack.samples;
        }
    }
}

fn plt_stub(function: []const u8) bool {
    return std.mem.endsWith(u8, function, "@plt") or std.mem.eql(u8, function, "[plt]");
}

fn seen_in(list: []const []const u8, module: []const u8) bool {
    for (list) |other| if (std.mem.eql(u8, other, module)) return true;
    return false;
}

fn gaps_write(w: *Writer, style: Style, gaps: []Gap, samples: u64) !void {
    std.mem.sortUnstable(Gap, gaps, {}, gap_more);
    var shown: usize = 0;
    for (gaps) |gap| {
        const names = gap.unnamed > 0;
        const count = if (names) gap.unnamed else gap.no_lines;
        if (tenths(@min(count, samples), samples) < 5 or shown == 8) continue;
        shown += 1;
        const share = tenths(@min(count, samples), samples);
        try w.print("    {s}{s}{s}  no {s} on {d}.{d}% of samples: {s}\n", .{
            style.on(term.bold),
            std.fs.path.basename(gap.module),
            style.off(),
            if (names) "names" else "line info",
            share / 10,
            share % 10,
            if (names)
                "install its debug package (-dbgsym), set DEBUGINFOD_URLS, or build it with symbols"
            else
                "install its debug package, or build it with -g",
        });
    }
}

fn gap_more(_: void, a: Gap, b: Gap) bool {
    if (a.unnamed != b.unnamed) return a.unnamed > b.unnamed;
    return a.no_lines > b.no_lines;
}

fn quality_line(
    w: *Writer,
    style: Style,
    ok: bool,
    comptime text: []const u8,
    args: anytype,
) !void {
    const mark = if (ok) "\u{2713}" else "!";
    const color = if (ok) term.cyan else term.yellow;
    try w.print("    {s}{s}{s} " ++ text ++ "\n", .{ style.on(color), mark, style.off() } ++ args);
}

fn tenths(part: u64, whole: u64) u64 {
    assert(whole > 0);
    assert(part <= whole);
    return part * 1000 / whole;
}

fn share_write(w: *Writer, style: Style, part: u64, whole: u64, bar: bool) !void {
    const share = tenths(part, whole);
    try w.writeAll(style.heat(share, 250));
    try percent_write(w, part, whole);
    if (bar) {
        try w.writeByte(' ');
        try term.bar_write(w, share, 10);
    }
    try w.writeAll(style.off());
}

fn percent_write(w: *Writer, part: u64, whole: u64) !void {
    const share = tenths(part, whole);
    try w.print("{d:>3}.{d}%", .{ share / 10, share % 10 });
}

const name_width_max = 72;

const Names = struct {
    arena: std.mem.Allocator,
    labels: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn of(names: *Names, frame: Frame) ![]const u8 {
        if (frame.function) |function| return names.intern(function, function);
        if (frame.kernel) return "[kernel]";
        const module = frame.module orelse return "[unknown]";
        const entry = try names.labels.getOrPut(names.arena, module);
        if (!entry.found_existing) {
            entry.value_ptr.* = try std.fmt.allocPrint(names.arena, "[{s}]", .{
                std.fs.path.basename(module),
            });
        }
        return entry.value_ptr.*;
    }

    fn intern(names: *Names, key: []const u8, label: []const u8) ![]const u8 {
        const entry = try names.labels.getOrPut(names.arena, key);
        if (!entry.found_existing) entry.value_ptr.* = label;
        return entry.value_ptr.*;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return a.ptr == b.ptr and a.len == b.len;
}

fn module_of(frame: Frame) ?[]const u8 {
    if (frame.function == null) return null;
    const module = frame.module orelse return null;
    return std.fs.path.basename(module);
}

pub const go_marker = "[go system stack]";

const go_switches = [_][]const u8{
    "runtime.morestack",
    "runtime.mcall",
    "runtime.systemstack",
    "runtime.nanotime1",
    "runtime.walltime",
    "runtime.sigreturn",
};

/// A Go stack cut short where Go moves to its system stack: the unwinder stops there, as
/// the goroutine's own frames are on another stack.
pub fn go_switch(stack: server.SymbolStack) bool {
    if (stack.complete or stack.frames.len == 0) return false;
    const outermost = stack.frames[stack.frames.len - 1].function orelse return false;
    for (go_switches) |prefix| {
        if (std.mem.startsWith(u8, outermost, prefix)) return true;
    }
    if (!std.mem.eql(u8, outermost, "time.now")) return false;
    for (stack.frames) |frame| {
        const module = frame.module orelse continue;
        if (std.mem.eql(u8, module, "[vdso]")) return true;
    }
    return false;
}

const testing = std.testing;

fn named(function: []const u8) Frame {
    return .{ .address = 1, .kernel = false, .function = function, .module = "/bin/app" };
}

const unnamed_test = Frame{ .address = 0x7f00, .kernel = false, .module = "/usr/lib/libc.so.6" };
const first_test = [_]Frame{ named("leaf"), named("walk"), named("walk"), named("main") };
const second_test = [_]Frame{ unnamed_test, named("main") };
const third_test = [_]Frame{ named("rare"), named("main") };
const fourth_test = [_]Frame{named("lost")};
const stacks_test = [_]server.SymbolStack{
    .{ .samples = 6, .frames = &first_test, .complete = true },
    .{ .samples = 2, .frames = &second_test, .complete = true },
    .{ .samples = 1, .frames = &third_test, .complete = true },
    .{ .samples = 1, .frames = &fourth_test, .complete = false },
};
const profile_test = Profile{
    .sample_hz = 99,
    .samples = 10,
    .samples_lost = 2,
    .windows_rejected = 0,
    .stacks = &stacks_test,
};

fn report_test(arena: std.mem.Allocator, options: Options) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try write(&out.writer, arena, &profile_test, .{
        .pid = 42,
        .name = "app",
        .elapsed_ms = 5040,
        .reason = .duration,
    }, options);
    return out.written();
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "the header and the function table: self and total, recursion counted once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try report_test(arena.allocator(), .{});

    const header = "nusku  app [pid 42] \u{00b7} 5.0 s \u{00b7} 10 samples at 99 Hz";
    try testing.expect(has(text, header));
    try testing.expect(has(text, "duration reached"));
    try testing.expect(has(text, "! 2 samples lost"));
    const six = " 60.0% " ++ "\u{2588}" ** 6 ++ "    ";
    try testing.expect(has(text, six ++ "  " ++ six ++ "  leaf  app\n"));
    try testing.expect(!has(text, "  walk  app\n"));
    try testing.expect(has(text, "4 of 4 that ran"));
    try testing.expect(has(text, "\u{2013}" ++ " " ** 13 ++ "[libc.so.6]\n"));
    try testing.expect(!has(text, "\x1b["));
}

test "the call tree: one column for a path, branches indented, recursion folded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try report_test(arena.allocator(), .{ .cutoff_tenths = 150 });

    try testing.expect(has(text, " 90.0%  \u{251c}\u{2500} main  app\n"));
    try testing.expect(has(text, " 60.0%  \u{2502}  \u{251c}\u{2500} walk \u{21bb}\n"));
    try testing.expect(has(text, " 60.0%  \u{2502}  \u{2502}  leaf\n"));
    try testing.expect(has(text, " 20.0%  \u{2502}  \u{251c}\u{2500} [libc.so.6]\n"));
    try testing.expect(has(text, " 10.0%  \u{2502}  \u{2514}\u{2500} \u{2026} 1 more\n"));
    try testing.expect(has(text, " 10.0%  \u{2514}\u{2500} \u{2026} 1 more\n"));
}

test "colors when asked, and the folded form for tools" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const colored = try report_test(arena.allocator(), .{ .color = true });
    try testing.expect(has(colored, term.red ++ " 60.0%"));

    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try folded_write(&out.writer, arena.allocator(), &profile_test);
    try testing.expectEqualStrings(
        \\main;walk;walk;leaf 6
        \\main;[libc.so.6] 2
        \\main;rare 1
        \\[incomplete];lost 1
        \\
    , out.written());
}

test "the folded form marks kernel frames, named or not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const frames = [_]Frame{
        .{ .address = 0xffffffff81000100, .kernel = true, .function = "clear_user" },
        .{ .address = 0xffffffff81000200, .kernel = true },
        .{ .address = 0x7100, .kernel = false, .function = "read_loop" },
    };
    const stacks = [_]server.SymbolStack{.{ .samples = 3, .frames = &frames, .complete = true }};
    const profile = Profile{
        .sample_hz = 99,
        .samples = 3,
        .samples_lost = 0,
        .windows_rejected = 0,
        .stacks = &stacks,
    };
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try folded_write(&out.writer, arena.allocator(), &profile);
    try testing.expectEqualStrings("read_loop;[kernel];clear_user_[k] 3\n", out.written());
}

test "a profile with no samples says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const empty = Profile{
        .sample_hz = 99,
        .samples = 0,
        .samples_lost = 0,
        .windows_rejected = 0,
        .stacks = &.{},
    };
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try write(&out.writer, arena.allocator(), &empty, .{ .pid = 1, .reason = .target_exited }, .{});
    try testing.expect(has(out.written(), "No samples"));
}

test "the live view: header and functions, drawn over the last view" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    const summary = Summary{ .pid = 42, .name = "app", .elapsed_ms = 1200, .reason = null };

    const first = try live_write(&out.writer, arena.allocator(), &profile_test, summary, .{}, 0);
    const text = out.written();
    try testing.expect(has(text, "1.2 s"));
    try testing.expect(has(text, "live \u{00b7} Ctrl-C to stop"));
    try testing.expect(has(text, "leaf  app"));
    try testing.expect(!has(text, "Call tree"));
    try testing.expectEqual(std.mem.count(u8, text, "\n"), first);

    out.clearRetainingCapacity();
    _ = try live_write(&out.writer, arena.allocator(), &profile_test, summary, .{}, first);
    var up: [16]u8 = undefined;
    const expected = try std.fmt.bufPrint(&up, "\x1b[{d}F\x1b[J", .{first});
    try testing.expect(std.mem.startsWith(u8, out.written(), expected));
}

test "a binary lacks lines only where its innermost frame has none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lined = named("work");
    lined.file = "app.c";
    var stub = named("strcmp@plt");
    stub.file = null;
    const debug_built = [_]Frame{ lined, named("main"), named("_start") };
    const in_stub = [_]Frame{ stub, lined, named("_start") };
    const stripped = [_]Frame{ named("work"), named("_start") };
    var gaps: std.StringArrayHashMapUnmanaged(Gap) = .empty;
    try gaps_count(arena, &gaps, .{ .samples = 5, .frames = &debug_built, .complete = true });
    try gaps_count(arena, &gaps, .{ .samples = 3, .frames = &in_stub, .complete = true });
    try testing.expectEqual(@as(usize, 0), gaps.count());
    try gaps_count(arena, &gaps, .{ .samples = 2, .frames = &stripped, .complete = true });
    try testing.expectEqual(@as(u64, 2), gaps.get("/bin/app").?.no_lines);
}
