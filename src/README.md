# src: nusku-cli

The command-line program. It is a thin front end: the commands come from the
[`cli`](../cli/README.md) framework, every profile comes from the [`client`](../client/README.md),
and what is left here is reading flags and drawing results on a terminal.

## Commands

| | |
|---|---|
| `nusku-cli prof` | profile a running process (`--pid`) or launch one (`--exec`): the top functions live while it runs, then the top functions, the call tree and what the profile could not see. `--save` keeps it as a saved run, `--repeat N` runs it N times as one series, `--folded` writes stacks for flame graph tools |
| `nusku-cli ps` | every process of the machine with its CPU and memory, the busiest first, redrawn every second |
| `nusku-cli watch` | a session that keeps profiling in the background: `prof`, `launch`, `watch <id>` to look at one live, `stop`, `quit` |
| `nusku-cli probe` | count and time every call of one function in a running process |

`nusku-cli <command> --help` has the whole story of each. All of them take `--log-level`
(or `NUSKU_LOG_LEVEL`) and `--log-format` (`text`, `logfmt`, `json`). Logs go to stderr, so
results can be piped.

The binary is static (musl): it runs on any x86_64 Linux without installing anything. The one
thing it cannot do is load `libdebuginfod`, so it does not download debug symbols; the app and
web builds do.

## Architecture

```mermaid
flowchart TD
    M["main.zig<br/>argv, writers, logger"] --> CMD["cmd/<br/>one file per command"]
    CMD --> V["view/<br/>what is printed"]
    CMD --> CL["client<br/>(the profiles)"]
    V --> T["term/<br/>colours, bars, size"]
    CMD --> T
```

| Layer | What it gives |
|---|---|
| `cmd/` | the commands: `prof.zig` (and `prof_repeat.zig` for `--repeat`), `ps.zig`, `watch.zig`, `probe.zig`. `flags.zig` holds the flags more than one command reads, and `interrupt.zig` turns Ctrl-C and SIGTERM into `client.stop()` |
| `view/` | what the commands print, as text: a profile (`profile.zig`), the processes table, a probe's report. A view writes to any `std.Io.Writer` and returns how many lines it drew, so a live view can erase itself and draw again |
| `term/` | what the views share to draw on a terminal: colours, bars, its size, erasing lines |

A command never talks to the server, the agent or the terminal directly. It reads its flags,
calls the client, and gives the result to a view. A layer imports only the layers below it.

## Adding a command

1. `cmd/<name>.zig`: a `pub const cmd: cli.Command` with its flags and a `run`.
2. Add it to `subcommands` in `cmd/cmd.zig`.
3. If it prints something new, give it a view in `view/` and export it from `view/view.zig`.

## Tests

`zig build test` from the repository's root. The views are tested on fixed profiles, and the
commands end to end by `testing/` (`make check`).
