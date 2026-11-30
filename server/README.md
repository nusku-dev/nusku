# Server

The server keeps what the agents report and turns it into profiles people can read. It holds
the last windows of each target, builds a symbol table for every binary the agents send, and
names each address in a stack: function, source file and line, inlined calls included. It also
runs the jobs (a profile, the processes watch, a function probe), each on a thread of its own.

For now the server and its agents live in one process: the [`client`](../client/README.md)
starts both, and `Controller` runs each agent on a thread and feeds the server directly.
Nothing goes over a network yet. The agent and server meet only through the types in
`shared/protocol`, so a transport can go between them later without changing either.

## Public API

Everything is in `root.zig`.

**`Controller`: run jobs.** This is what the client uses.

```zig
const server_lib = @import("server");

var server: server_lib.Server = undefined;
try server.init(gpa, .{});                 // starts the symbols builder thread: keep `server` in place
defer server.deinit();

var controller: server_lib.Controller = undefined;
try controller.init(gpa, &server, .{});
defer controller.deinit();

const started = try controller.start(.{ .profile = .{ .pid = pid, .interval_ms = 1000 } });
// ... later, any number of times while it runs:
var arena = std.heap.ArenaAllocator.init(gpa);
const profile = try server.profile(arena.allocator(), .{ .target = started.target.? }, .all_built);
// ...
const done = try controller.stop(started.job);    // or controller.wait(job) for a duration
```

| | |
|---|---|
| `Controller.start(spec)` | starts a job and returns `Started`: its `job`, plus its `pid` and `target` (a profile) or `probe` (a probe) |
| `Spec` | `.profile` (a pid, or a program for the agent to launch; metrics, interval, duration), `.processes` (interval, duration), `.probe` (pid, function, module, interval, duration) |
| `stop(job)` / `wait(job)` | end it now, or wait for it to end; either returns why it ended (`Done`) |
| `running(job)`, `interrupt()` | is it still going; stop every job (safe from a signal handler) |

The controller lives as long as its process, so it reaps the programs its agents launched,
kept running or not, as they end: whenever it starts a job or is asked about one.

**`Server`: ask what was kept.**

| | |
|---|---|
| `profile(arena, query, names)` | a target's windows named and merged into a `Profile`: stacks of `Frame`s (function, file, line, module, inlined) with their sample counts. The `Query` picks a time range; `stacks = false` gives only the counts, cheap enough for every second. `names = .all_built` waits for the binaries still being built |
| `processes(arena)` | the latest frame of the processes watch |
| `probe(arena, id)` | what a function probe has reported so far, one point per interval |
| `feed(pid)`, `probe_feed()`, `watch_take(event)` | how an agent's events come in. `Feed.take(event)` returns the `Answer` to give the agent back (want the binary, not needed, later, resend). The `Controller` does this for you |

A `Profile` is allocated in the arena you pass, and stays valid until you free it.

## Architecture

```mermaid
flowchart TD
    C["control/<br/>Controller: the jobs"] --> SV["server/<br/>Server"]
    SV --> N[naming]
    SV --> W[windows]
    SV --> SY[symbols]
    SV --> PR[processes]
    SV --> PB[probes]
    N --> W
    N --> SY
    W --> OS[os]
    SY --> OS
    PR --> OS
    PB --> OS
```

Each layer is a folder whose facade is `name/name.zig`. A layer imports only those below it,
never one beside it.

| Layer | What it gives |
|---|---|
| `os/` | a lock and a condition the server's threads share |
| `windows/` | the reports of each target, a ring of the last windows per target, bounded in count and bytes |
| `symbols/` | a symbol table per binary, built on its own thread from what the agent sent: `.symtab`/`.dynsym`, then DWARF for source lines and inlined calls |
| `naming/` | a target's windows turned into a profile: each address placed in its file, named, and equal call paths merged |
| `processes/` | the latest frame of every process |
| `probes/` | each function probe's points |
| `server/` | `Server`, which holds the layers above and gives the calls in the API |
| `control/` | `Controller`: each job's agent on a thread, its events fed to the server |

### Where names come from

1. When a binary first appears in a stack, the agent offers it. The server answers whether
   it already has it, by build ID.
2. For a new binary, the agent sends its symbol and debug sections in chunks
   (`symbols/upload.zig`).
3. On the builder thread, `symbols/builder.zig` makes a `SymbolTable` from them. A stripped
   binary's missing symbols and DWARF come from its debug file:
   - the agent sends them with the binary, when the debug file is installed on the profiled
     machine (under `/usr/lib/debug/.build-id/`). The server never reads its own disk: it may
     not be that machine;
   - otherwise from debuginfod, when `DEBUGINFOD_URLS` is set and `libdebuginfod` can be
     loaded. That sends the binary's build ID to that server.
4. `naming/` looks up every address: function, inlined calls, and source file and line.

A profile asked for while a table is still being built shows those frames by module and
offset. `names_generation` goes up when a table is added, so a client knows when to ask
again.

The static `nusku-cli` cannot load `libdebuginfod`, so it names what the binaries and the
debug files the agent found hold. `nusku-app` and `nusku-web` can download debug symbols.

## Tests

```sh
zig build test                    # from the repository's root
sudo zig build test -Dapp=false   # with the end-to-end ones: a real program profiled and named
```

`testing/` has a CPU burner to profile and a hand-made symbol table for the naming tests.
