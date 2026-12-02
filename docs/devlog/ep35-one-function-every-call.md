---
date: 2026-11-24
---

# Ep35: One Function, Every Call

*Sampling tells you what share of the time a function takes. It can't tell you how often the
function is called, or how long one call takes. For that, every call has to be timed: a probe
on the way in and a probe on the way out, with no change to the program.*

1. [What sampling can't answer](#1-what-sampling-cant-answer)
2. [Two probes and a stack per thread](#2-two-probes-and-a-stack-per-thread)
3. [Attaching without the kernel's help](#3-attaching-without-the-kernels-help)
4. [Finding the function by name](#4-finding-the-function-by-name)
5. [Percentiles, honestly](#5-percentiles-honestly)
6. [In the terminal and in the app](#6-in-the-terminal-and-in-the-app)
7. [Bugs on the way](#7-bugs-on-the-way)
8. [What it taught](#8-what-it-taught)

## 1. What sampling can't answer

A profile says `parse_request` takes 30% of the CPU. That is true, and it leaves the most
useful question open. Is it called 10 times a second and slow each time, or 100 000 times a
second and fast each time? The fix for one is the opposite of the fix for the other.

Sampling can't tell those apart: 99 samples a second see where the CPU is, not where calls
begin and end. Timing every call needs a different tool: **uprobes**, the kernel's way of
running a small eBPF program when a process reaches a given instruction.

## 2. Two probes and a stack per thread

One program runs on the function's **entry**, another on its **return**:

| Probe | What it does |
|---|---|
| entry | pushes the time on a small stack kept **per thread** |
| return | pops it, and adds the call to per-CPU totals: calls, timed, total time, slowest, and a histogram |

Per thread, so that two threads calling the function at once are timed apart. A stack, so
that **recursion** works: `f` calling `f` calling `f` pushes three start times, and each return
pops its own.

The stack is 16 deep. Deeper calls are counted but not timed, rather than timed wrong. The
root tests pin the edges:

- 1000 calls give 1000 calls and 1000 timed;
- a recursive function 4 deep, called 100 times, times all 400 calls;
- 20 deep, called 10 times, times 160 and counts the other 40 as untimed.

**Calls already running when the probe arrives** are a subtle case. Their return fires, but
their entry happened before the probe existed. They are counted as *unmatched*, and the
report says how many, instead of timing them from some unrelated start.

The histogram has 64 buckets, one per power of two of nanoseconds, so it covers everything
from 1 ns to centuries with the same few bytes.

## 3. Attaching without the kernel's help

The kernel can open a uprobe through `perf_event_open`, using a PMU type it publishes in
sysfs: `/sys/bus/event_source/devices/uprobe/type`, and a bit for "this is the return probe"
in `/sys/bus/event_source/devices/uprobe/format/retprobe`. Both are read at run time, not
hard-coded.

The kernel limits the event to one process, so the probe never fires for other programs that
use the same library. And **the return probe is attached first**: attached the other way
round, an entry could be seen without its return, and its start time would sit on the stack
forever.

## 4. Finding the function by name

A person knows a function by its name, from a profile, not by a file offset. So the agent
looks the name up in the files the process maps:

1. its `.symtab`, else its `.dynsym`, else its debug package on disk;
2. turns the address into an offset in the file, which is what uprobes want;
3. matches `memcpy@GLIBC_2.14` when you ask for `memcpy`;
4. asks for `--module` when the same name is in more than one file.

Two cases are refused, with a sentence instead of an error code:

- **Inlined functions** have no call to probe. The message says so, and suggests the names the
  profile shows.
- **Go programs.** The Go runtime moves goroutine stacks around when it grows them, and
  return probes work by rewriting the return address on the stack. The two don't mix, and the
  result is a crashed program, so Nusku refuses rather than risk it.

## 5. Percentiles, honestly

The histogram counts calls in buckets: 1–2 µs, 2–4 µs, 4–8 µs, and so on. From that, a
percentile can only be known to within its bucket.

So Nusku shows percentiles as **bounds**: `p99 ≤ 8.39 ms` means "99% of calls took at most
8.39 ms". It does not invent a precise number between bucket edges. A bound looks less
impressive than `p99 = 7.12 ms`, but it's true.

Two notes appear when the numbers can't be trusted:

- **Calls under 10 µs** are mostly the probe's own cost: entering and leaving the kernel for
  each call takes a few microseconds.
- **More than 10 000 calls a second** means the probe itself is slowing the program down.

## 6. In the terminal and in the app

```sh
sudo nusku probe --pid 1234 --function parse_request
```

It shows calls, calls a second, mean, p50/p90/p99, the slowest call, total time inside, the
histogram and the notes, live, and a final report at the end.

In the app, the natural moment comes while looking at a profile. A function looks expensive,
so you open its details and press **Track calls**. The probe page updates every second:

- tiles for the numbers, with the bounds;
- calls per second over time;
- time per call over time: the mean, and the p99 bound as a **step line**, because a bound
  jumps between buckets and a smooth line would suggest values that never happened;
- the histogram of the whole run, and a table view.

Later, while taking screenshots for the README (Ep40), probing `lzma_code` while `xz`
compressed a file showed something the profile never could:
about 400 calls a second, in **two clear groups**. Some calls took about 2 µs, the rest
2–4 ms: quick calls that just pass data along, and calls that do the real compression work.

## 7. Bugs on the way

- **The loader refused the program.** It allows one function per section, with no shared
  `.text` and no read-only data. A helper `ours()` landed in `.text`, and a constant map key
  in `.rodata`. The fixes: helpers are `inline`, and keys are `var`s on the stack.
- **A histogram index overflowed** for a call longer than the top bucket. It is clamped to
  63 now.
- **A test hung forever** when attaching failed, because its child process waited to be
  probed. The child is now killed on any error.
- **"Permission denied" in the app**, with the capabilities that sampling needs. On this kernel
  a uprobe needs `CAP_SYS_ADMIN`; `CAP_PERFMON` is not enough. I proved it with a small script
  that tried each capability alone. The messages and the README say so. The documented
  `setcap` line leaves it out, because `CAP_SYS_ADMIN` is close to root, and that should be
  your choice.

## 8. What it taught

- **Sampling and tracing answer different questions.** "How much" is a sample's question,
  "how often, and how long each time" is a trace's. A profiler needs both.
- **Order matters when attaching.** Return first, then entry: otherwise the very first calls
  leave garbage behind.
- **Don't show precision you don't have.** A bound is less exciting than a number, and it
  is the truth.
- **Prove permission problems by trying.** Reading the kernel source said one thing. A
  five-line script that tried each capability settled it.
