---
date: 2026-11-27
---

# Ep38: Three Programs, and a CI That Runs as Root

*Getting ready to ship meant one build that makes everything, and tests that run somewhere
other than my laptop. The build was the easy part. Running the tests on GitHub's machines
turned up three failures, and in all three Nusku was measuring correctly. The tests had
assumed my machine.*

1. [One build, three programs](#1-one-build-three-programs)
2. [nusku-web](#2-nusku-web)
3. [Bugs found while testing the build](#3-bugs-found-while-testing-the-build)
4. [CI, root included](#4-ci-root-included)
5. [Failure one: a newer kernel's vDSO](#5-failure-one-a-newer-kernels-vdso)
6. [Failure two: a clock that costs more](#6-failure-two-a-clock-that-costs-more)
7. [Failure three: two CPUs](#7-failure-three-two-cpus)
8. [What it taught](#8-what-it-taught)

## 1. One build, three programs

Until now the app had its own build in `app/`, which pulled in the rest of the repository
as a dependency. Building everything meant two builds, and the binaries landed in two
places.

Now `zig build` at the root makes all three, in `zig-out/bin/`:

| Program | What it is | Linked with |
|---|---|---|
| `nusku-cli` (was `nusku`) | the command line | musl, fully static: runs on any x86_64 Linux |
| `nusku-app` | a desktop window with the UI built in | glibc |
| `nusku-web` | the same UI, served to a browser | glibc |

Why two C libraries? The app and the web version load things at run time, a browser window
through WebUI and `libdebuginfod` for downloading debug symbols, and that needs glibc's
dynamic loader. The CLI loads nothing, so it can be one static file you copy anywhere. The
price is that the CLI can't download debug symbols. The app and the web version can.

The modules (agent, server, client, shared) are built once for each C library. A small
change made that work: the agent's and server's build files now take an *optional* test
step, so the second copy builds the code without running every test twice.

Two options:
- `-Dapp=false` builds only the CLI, with no npm needed. `make check` uses it.
- `-Ddev` loads the UI from Vite, for hot reloading while you work on it.

And a fresh clone builds without any setup: the UI step runs `npm ci` first when
`node_modules` is missing.

## 2. nusku-web

`nusku-web` is the app without the window: it serves the UI and the same backend over HTTP,
on port 80 by default.

```sh
sudo nusku-web                 # http://localhost
nusku-web --port 8080          # or NUSKU_PORT=8080
nusku-web --public             # listen beyond this machine
```

`--public` prints a warning, because it's true: anyone who reaches that port can profile this
machine, and there is no password yet.

On my laptop port 80 turned out to be taken already, by an nginx. `nusku-web` now says so
plainly, instead of a stack trace:

```
nusku-web: cannot serve on port 80: in use, or not allowed
nusku-web: a port under 1024 needs root or CAP_NET_BIND_SERVICE; or pick another with --port 8080
```

The second line appears only to a user who isn't root, because telling root to "use root" is
noise.

## 3. Bugs found while testing the build

I drove `nusku-web` from a headless Chrome over its DevTools protocol, clicking through the
pages the way a person would, without touching anything on my desktop. Testing it that way
found three bugs:

- **Dead windows.** Ending `nusku-app` with Ctrl-C or `kill` left its window open, frozen,
  saying "Backend offline". Closing the window ended the app; a signal didn't close the
  window. Now the app catches SIGINT, SIGTERM and SIGHUP, closes its windows, then exits.
- **`sudo nusku-web` saw no saved runs.** The CLI saves runs into the home of the user behind
  `sudo` (Ep33), but the app opened root's home. Now both use the same rule, and share runs.
- **"Compare with…"** started with an empty string as its value, which matched no item. Now
  it starts with no value, which shows its placeholder.

## 4. CI, root included

Most of Nusku's tests need root: eBPF programs only load with `CAP_BPF` and `CAP_PERFMON`.
That sounds like a reason to skip them in CI. It isn't, because GitHub's Ubuntu runners give
the job passwordless `sudo` and a kernel with BTF. eBPF runs there.

Every push now runs:

1. lint and type checks for the UI;
2. `zig fmt`, then the build of all three programs;
3. the tests without root;
4. **the tests as root** (`sudo zig build test -Dapp=false`);
5. **`make check`**: the C, Go, Zig and threads apps profiled and checked;
6. a ReleaseSafe build, uploaded as a downloadable artifact.

The root step uses `-Dapp=false` for a practical reason: building the UI as root would leave
root-owned build files in `app/ui`, and the next step, running as the normal user, would fail
on them.

The first run failed. So did the second.

## 5. Failure one: a newer kernel's vDSO

```
'unwind.test.this process: the vDSO gets a table, with a row for nearly every byte of its code' failed
    try testing.expect(covered * 10 >= text.size * 9);
```

The test expected unwind rows for 90% of the vDSO's code. On my 6.8 kernel, that's true.
GitHub's runners run a newer kernel, and the vDSO there has more in it. Since 6.11 it also
carries `vgetrandom`, whose ChaCha routine is hand-written assembly with no CFI annotations.
I can't check that runner's vDSO from here, but it's the likeliest reason the share dropped.

The share of `.text` with rows was measuring the **kernel**, not the agent. The new test checks
what the agent is responsible for:

- every byte the vDSO's own `.eh_frame` describes must get a row (99%);
- the exported clock functions must have rows.

It also prints the numbers, so the next failure on a new kernel will explain itself:

```
vdso: .text 2221 bytes, 2150 described by its CFI, 2150 with a row
```

## 6. Failure two: a clock that costs more

```
== zig app
  FAIL  self main.hot_leaf                43.4%  (expected 50% +-5)
```

The Zig test app's `hot_leaf` does a round of arithmetic, then reads the clock to see if its
time is up. Where did 7% go?

Into the clock. LLVM makes that loop very fast: 4096 rounds in 0.37 µs. A clock read takes
17 ns on my machine, which is already about 4% of each round. On GitHub's VMs, which run on
Hyper-V, reading the clock costs more, so it took about 7%. Nusku correctly counted that time
under `__vdso_clock_gettime`, not under `hot_leaf`.

The C version does the same work more slowly, so its clock share was too small to notice.

The fix was in the test app, not in Nusku: 65 536 rounds between clock reads (5.3 µs a round)
keep the clock under 1%. `hot_leaf` now measures **49.6%**.

## 7. Failure three: two CPUs

```
== threads app
  FAIL  samples per second                195.0  (expected 247.5 +-6%)
```

The threads app keeps **2.5 cores** busy: one thread spinning, one busy half the time, one
reading `/dev/zero` in the kernel. The runner has **2** CPUs. The threads competed for them,
the half-busy one lost (12.8% of samples instead of 20%), and the total was capped at about
2 × 99 = 198 samples a second.

Nusku measured 195. That's right, for a machine that can't run the test as designed.

So an app's `expect.txt` can now say what it needs:

```
cpus  3        # 2.5 busy cores: with 2, the threads compete for them
```

On a smaller machine, the check says so and skips, instead of failing:

```
  skip  needs 3 CPUs to run as designed; this machine has 2
```

## 8. What it taught

- **A test that passes on one machine has only been tested on one machine.** All three
  failures were assumptions about my laptop, written as if they were facts.
- **When a test fails, ask what it measured first.** Each time, Nusku was right and the
  expectation was wrong. The fix belonged in the test.
- **Make failures explain themselves.** The new vDSO test prints its numbers. Next time I
  won't have to guess.
- **Root in CI is possible, so do it.** The most important tests are the ones that load real
  eBPF programs. Skipping them in CI would have meant not testing the product.
