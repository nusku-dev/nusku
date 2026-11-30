<p align="center">
  <img src="app/ui/public/nusku.png" alt="Nusku" width="140">
</p>

<h1 align="center">Nusku</h1>

<p align="center">
  <b>See where your program's time actually goes.</b><br>
  A CPU profiler for Linux, built on eBPF and written in Zig.<br>
  Point it at any process: no rebuild, no code changes, no frame pointers needed.
</p>

<p align="center">
  <img alt="Linux x86_64" src="https://img.shields.io/badge/Linux-x86__64-f5a623">
  <img alt="Zig 0.16" src="https://img.shields.io/badge/Zig-0.16-f7a41d">
  <img alt="eBPF" src="https://img.shields.io/badge/eBPF-powered-2b5797">
  <img alt="License: Apache 2.0" src="https://img.shields.io/badge/license-Apache%202.0-blue">
</p>

<p align="center">
  <img src="docs/public/screenshots/live.png" alt="Nusku profiling xz live: the top functions, a flame graph and the CPU of the run">
</p>

---

Your program is slow. You run `top` and see it's at 100% CPU. That tells you nothing about
**why**.

Nusku shows you why. It watches your program while it runs and tells you, function by
function, where the CPU time goes. You get the real names, down to the file and line, through
your code, the libraries it uses and the kernel. And you can see that it got faster after your
change, not just guess that it did.

## What you can do with it

### 🔥 See where the time goes, live

Attach to a running process, or launch one through Nusku. The top functions, the flame graph
and the call tree fill in while the program runs. Drag across the CPU chart to look at just
the slow part of the run.

<p align="center">
  <img src="docs/public/screenshots/flame.png" alt="A flame graph of xz compressing a file, with every frame named">
</p>

### ⚖️ Prove your change made it faster

Save a run, change your code, and run it again. Nusku compares the two function by function:
what got faster in green, what got slower in red. Anything smaller than the runs' own
run-to-run noise is labelled as noise, so you don't celebrate a fluke. Repeat a run a few
times to measure that noise well.

<p align="center">
  <img src="docs/public/screenshots/compare.png" alt="Comparing two versions of a word counter: 71% less CPU time, strcmp 84% less, the new hash 50% more">
</p>

> In this example, a better hash function cut the CPU time by 71%. The comparison also shows
> the price: the new hash itself costs 50% more. That's the kind of thing a stopwatch can't
> tell you.

### ⏱️ Time every call of one function

Put a probe on a single function in a running program. Nusku counts every call and times it:
calls per second, the average, p50 and p99, the slowest, and a histogram of all of them. No
restart and no rebuild.

<p align="center">
  <img src="docs/public/screenshots/probe.png" alt="A probe on lzma_code: calls per second, time per call and a histogram with two clear groups">
</p>

### 💻 Or stay in the terminal

```console
$ sudo nusku-cli prof --exec ./c-app -- 3

  nusku  c-app [pid 78520] · 3.2 s · 297 samples at 99 Hz · process exited

  Top functions  by self time, 6 of 9 that ran
    SELF               TOTAL              FUNCTION
     49.4% ████▉        50.1% █████       hot_leaf  c-app
     29.2% ██▉          29.6% ██▉         recurse  c-app
     11.1% █            19.8% █▉          msort_with_tmp.part.0  libc.so.6  qsort.c:233
      7.0% ▋             7.0% ▋           compare  c-app
```

## Why Nusku

- **Nothing to change.** No recompiling, no instrumenting, no frame pointers. Nusku unwinds
  stacks with the unwind tables every binary already carries.
- **Real names.** Functions with their source file and line, including inlined ones. The app
  and the web page download debug symbols for system libraries on their own (through
  `debuginfod`).
- **Honest numbers.** It tells you how complete each profile is, which stacks it couldn't
  finish, and which changes are only noise. Every push checks it against programs with a
  known CPU profile.
- **Sampling, not tracing.** 99 samples a second per CPU, with the stack walk done in the
  kernel. Nothing is added to your program.
- **Your choice of screen.** A terminal tool, a desktop app, or a web page, all the same
  profiler underneath, sharing the same saved runs.

Tested on every change with programs in **C, Zig and Go**: Go with its own unwind tables,
even when stripped.

## Get started

You need Linux on x86_64 (kernel 5.11 or newer), [Zig 0.16](https://ziglang.org/download/),
and Node.js to build the UI.

```sh
git clone https://github.com/nusku-dev/nusku-example.git nusku
cd nusku
zig build -Doptimize=ReleaseSafe
```

That gives you three programs in `zig-out/bin/`:

| Program | What it is |
|---|---|
| `nusku-cli` | The command line. One static binary that runs on any x86_64 Linux. |
| `nusku-app` | A desktop app with everything inside. Nothing else to start. |
| `nusku-web` | The same app in your browser, to watch a machine from another one. |

### Your first profile

```sh
sudo zig-out/bin/nusku-cli prof --exec ./my-app             # launch and profile a program
sudo zig-out/bin/nusku-cli prof --pid 1234 --duration 30    # or attach to one that's running
```

Profiling needs root, because eBPF does. To use the app, or to run the CLI without `sudo`,
give the binary the rights it needs once (and again after each rebuild):

```sh
sudo setcap cap_bpf,cap_perfmon,cap_syslog,cap_checkpoint_restore+ep zig-out/bin/nusku-app
zig-out/bin/nusku-app
```

### More things to try

With the binaries on your `PATH` (and `setcap` or `sudo`):

```sh
nusku-cli prof --exec ./bench --save "before"             # keep a run to compare later
nusku-cli prof --exec ./bench --repeat 5 --save "after"   # 5 runs, to measure the noise
nusku-cli probe --pid 1234 --function parse_request       # time every call of a function
nusku-cli ps                                              # what's running, busiest first
nusku-cli watch                                           # profile several things at once
nusku-web --port 8080                                     # the app, in a browser
```

Every command has `--help`. Nusku never stops or kills a process it attaches to. A program it
launched is stopped when profiling ends, unless you pass `--keep-running`.

## How it works

```mermaid
flowchart LR
    P["Your program<br/>running on a CPU"] -- "99 times a second" --> K["eBPF in the kernel<br/>walks the stack"]
    K -- "raw stacks" --> A["Agent<br/>counts stacks,<br/>sends symbols"]
    A -- "reports" --> S["Server<br/>names every address:<br/>function, file, line"]
    S --> C["nusku-cli"]
    S --> D["nusku-app"]
    S --> W["nusku-web"]
```

1. **Sample.** A timer fires 99 times a second on every CPU. When it catches your program, a
   small eBPF program walks its stack right there in the kernel.
2. **Count.** The agent groups identical stacks and reports once a second.
3. **Name.** The server turns addresses into function names, source files and lines, using
   each binary's symbols and debug info.
4. **Show.** The terminal, the app and the web page all read from the same server.

Want the details? Each part has its own README:

| | |
|---|---|
| [`agent/`](agent/README.md) | Samples a process with eBPF and walks its stacks |
| [`server/`](server/README.md) | Keeps the samples and puts names on them |
| [`client/`](client/README.md) | The API the CLI and the app use: profiles, sessions, saved runs |
| [`shared/`](shared/README.md) | The protocol between agent and server |
| [`src/`](src/README.md) | `nusku-cli` |
| [`app/`](app/README.md) | `nusku-app` and `nusku-web` |
| [`cli/`](cli/README.md), [`logger/`](logger/README.md) | The command-line framework and the logger |
| [`testing/`](testing/README.md) | How we check that the numbers are right |

## Is it accurate?

We don't just hope so. [`testing/`](testing/README.md) has programs in C, Zig and Go that
burn CPU in a pattern known ahead of time: 50% here, 30% there, through these exact call
paths. On every push, CI profiles each one and checks that Nusku reports exactly that pattern,
the sampling rate, how many stacks were complete, and the kernel frames.

```sh
zig build test                    # unit tests
sudo zig build test -Dapp=false   # including the ones that need root
cd testing && make check          # profile the known programs and check the reports
```

## Today and tomorrow

Nusku measures **CPU time** today. Coming next:

- **Waiting time:** threads stuck on a lock, a disk or the network, and for how long
- **Memory:** what allocated it, and where
- **Remote machines:** run the agent on a server, and watch it from your laptop

Current limits: x86_64 Linux only. JIT-compiled code (Java, Node.js, Python) shows up
without names. Go binaries built without DWARF (`-ldflags=-w`) stop at Go's system stack.

## License

[Apache 2.0](LICENSE).

---

<sub>Why I built this: this is me practicing Zig and systems programming, for real. I'm challenging myself to see how far I can take this. No AI generated slop, no shortcuts, just me, textbooks, and the Linux kernel docs, Back to old days :)</sub>
