//! Three programs from one build: nusku-cli (the command line, static), nusku-app (a window
//! with the UI built in) and nusku-web (the same UI in a browser, on port 80).

const std = @import("std");
const agent = @import("agent/build.zig");
const server = @import("server/build.zig");

/// The Vite dev server the app loads its UI from with -Ddev, and the port it then uses.
const dev_port = 9000;

pub fn build(b: *std.Build) void {
    // musl by default: it is what makes a fully static binary possible.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    });
    const optimize = b.standardOptimizeOption(.{});
    const with_app = b.option(bool, "app", "Build nusku-app and nusku-web (needs npm)") orelse true;
    const dev = b.option(bool, "dev", "The app loads its UI from the Vite dev server") orelse false;

    const test_step = b.step("test", "Run all tests");
    const core = core_add(b, target, optimize, test_step);
    cli_add(b, core, test_step);
    if (with_app) app_add(b, optimize, dev, test_step);
}

const Core = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    cli: *std.Build.Module,
    log: *std.Build.Module,
    shared: *std.Build.Module,
    server: *std.Build.Module,
    client: *std.Build.Module,
};

/// The agent, server, client and shared modules for one target. With a test step their
/// tests are added; without one they are built only, as a second target needs.
fn core_add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_step: ?*std.Build.Step,
) Core {
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const log_mod = b.createModule(.{
        .root_source_file = b.path("logger/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const shared = b.createModule(.{
        .root_source_file = b.path("shared/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const agent_mod = agent.add(b, .{
        .target = target,
        .optimize = optimize,
        .test_step = test_step,
        .log = log_mod,
    });
    const server_mod = server.add(b, .{
        .target = target,
        .optimize = optimize,
        .test_step = test_step,
        .log = log_mod,
        .agent = agent_mod,
    });
    server_mod.addImport("shared", shared);
    agent_mod.addImport("shared", shared);

    const client_mod = b.createModule(.{
        .root_source_file = b.path("client/client.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "server", .module = server_mod },
            .{ .name = "shared", .module = shared },
            .{ .name = "log", .module = log_mod },
        },
    });
    if (test_step) |step| {
        for ([_]*std.Build.Module{ client_mod, shared, cli_mod }) |module| {
            step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        }
    }
    return .{
        .target = target,
        .optimize = optimize,
        .cli = cli_mod,
        .log = log_mod,
        .shared = shared,
        .server = server_mod,
        .client = client_mod,
    };
}

const version: []const u8 = @import("build.zig.zon").version;

fn cli_add(b: *std.Build, core: Core, test_step: *std.Build.Step) void {
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const exe = b.addExecutable(.{
        .name = "nusku-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = core.target,
            .optimize = core.optimize,
            .imports = &.{
                .{ .name = "cli", .module = core.cli },
                .{ .name = "log", .module = core.log },
                .{ .name = "server", .module = core.server },
                .{ .name = "shared", .module = core.shared },
                .{ .name = "client", .module = core.client },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
    });
    build_id_set(exe);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run nusku-cli").dependOn(&run.step);

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
}

/// nusku-app and nusku-web: glibc, not musl, since WebUI opens its window with WebKitGTK and
/// the server fetches debug info with libdebuginfod, both loaded at run time.
fn app_add(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    dev: bool,
    test_step: *std.Build.Step,
) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const core = core_add(b, target, optimize, null);
    const webui = b.dependency("zig_webui", .{
        .target = target,
        .optimize = optimize,
        .enable_tls = false,
        .is_static = true,
    });
    const assets_mod = assets(b, dev);

    for ([_][]const u8{ "nusku-app", "nusku-web" }, [_]bool{ false, true }) |name, web| {
        const options = b.addOptions();
        options.addOption(bool, "dev", dev);
        options.addOption(bool, "web", web);
        options.addOption(u16, "dev_port", dev_port);
        options.addOption([]const u8, "version", version);
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("app/src/main.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "webui", .module = webui.module("webui") },
                    .{ .name = "build_options", .module = options.createModule() },
                    .{ .name = "assets", .module = assets_mod },
                    .{ .name = "client", .module = core.client },
                    .{ .name = "shared", .module = core.shared },
                },
            }),
        });
        build_id_set(exe);
        b.installArtifact(exe);
        if (!web) {
            const tests = b.addTest(.{ .root_module = exe.root_module });
            test_step.dependOn(&b.addRunArtifact(tests).step);
        }
    }
}

/// The UI, built by Vite and turned into Zig source, so the binaries carry it; with -Ddev it
/// comes from the Vite dev server instead.
fn assets(b: *std.Build, dev: bool) *std.Build.Module {
    if (dev) {
        const empty = b.addWriteFiles().add("assets.zig", "pub const files = [_]File{};\n" ++
            "pub const File = struct { path: []const u8, response: []const u8 };\n");
        return b.createModule(.{ .root_source_file = empty });
    }
    const vite = b.addSystemCommand(&.{
        "sh",
        "-c",
        "{ [ -d node_modules ] || npm ci; } 1>&2 && " ++
            "npm run build -- --emptyOutDir --outDir \"$1\" 1>&2",
        "vite",
    });
    vite.setCwd(b.path("app/ui"));
    vite.has_side_effects = true;
    const dist = vite.addOutputDirectoryArg("dist");

    const embed_tool = b.addExecutable(.{
        .name = "embed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("app/tools/embed.zig"),
            .target = b.graph.host,
        }),
    });
    const embed = b.addRunArtifact(embed_tool);
    embed.has_side_effects = true;
    embed.addDirectoryArg(dist);
    const out = embed.addOutputDirectoryArg("assets");
    return b.createModule(.{ .root_source_file = out.path(b, "assets.zig") });
}

/// LLVM and LLD: Zig's own backend in Debug writes no build ID, and nusku names by build ID.
fn build_id_set(exe: *std.Build.Step.Compile) void {
    exe.build_id = .fast;
    exe.use_llvm = true;
    exe.use_lld = true;
}
