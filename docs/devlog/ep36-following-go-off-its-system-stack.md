---
date: 2026-11-25
---

# Ep36: Following Go Off Its System Stack

*Go stacks kept stopping at the same few runtime functions. First I gave those stops a name,
so they stopped looking like failures. Then I followed Go across its stack switch to the
goroutine's own frames, inside the 512 bytes of stack that eBPF allows.*

1. [Stacks that stopped in the same places](#1-stacks-that-stopped-in-the-same-places)
2. [Step one: name what you can't follow yet](#2-step-one-name-what-you-cant-follow-yet)
3. [Where Go writes down its place](#3-where-go-writes-down-its-place)
4. [Reading the layout, not guessing it](#4-reading-the-layout-not-guessing-it)
5. [Following it in eBPF](#5-following-it-in-ebpf)
6. [512 bytes](#6-512-bytes)
7. [The result](#7-the-result)
8. [What it taught](#8-what-it-taught)

## 1. Stacks that stopped in the same places

Go stacks unwound well (Ep16), except for about 1.4% of samples on a quiet machine, and up
to 6% under load. Those stopped short, and always at the same few functions:

| Function | When Go runs it |
|---|---|
| `runtime.morestack` | a goroutine's stack is full and must grow |
| `runtime.mcall`, `runtime.systemstack` | the scheduler, or runtime work that needs a big stack |
| `runtime.nanotime1`, `runtime.walltime`, `time.now` | reading the clock through the vDSO |

All of these **switch stacks**. A goroutine runs on a small stack of its own. Some work can't
run there, so Go moves to the thread's system stack (`g0`) to do it. Unwinding from the
system stack, you reach the switch, and the next frame isn't there: it's on another stack
entirely.

## 2. Step one: name what you can't follow yet

Before following them, I made these stops honest. They were counted as stacks the
unwinder **lost**, which was wrong twice over:

- it made Go profiles look less trustworthy than they were;
- it made the Go accuracy check fail now and then, when a busy machine pushed the share over
  5%.

So a stack cut short whose outermost known frame is one of those functions is now a **Go
system stack stop**, with its own line in the quality section:

```
  stopped at the Go system stack     1.4%
```

The call tree and the folded output mark it `[go system stack]`, and it no longer counts
against "Profile looks complete". `make check` checks it on its own line, kept under 5%,
while "complete" counts only real losses.

That was honest, but those samples still had no callers. Next, I made the stack walk continue
past the switch.

## 3. Where Go writes down its place

Go has to come back to the goroutine after the switch, so it writes down where the goroutine
was. Every thread runs with the current goroutine `g` in register `r14`, and from there:

```
g (r14) ──► g.m ──► m.curg ──► curg.sched   { sp, pc, bp }   (morestack, mcall, systemstack)
                └─► m.vdsoSP, m.vdsoPC                         (the clock, through the vDSO)
```

- For `morestack`, `mcall` and `systemstack`, `curg.sched` holds the goroutine's stack
  pointer, program counter and frame pointer at the moment it left.
- For the clock, Go saves the goroutine's place in `m.vdsoSP` and `m.vdsoPC` before calling
  into the vDSO.

With those, the walk can pick up on the goroutine's stack and keep going.

## 4. Reading the layout, not guessing it

The catch is that these are **offsets inside Go's runtime structures**, and Go does not
promise to keep them where they are. Hard-coding them would work until the next Go release.

And it would have broken: **Go 1.26 moved `gobuf.bp`**. So the agent reads the layout from
the binary's own DWARF debug info, which Go writes by default and compresses:

```
go layout: g.m 48, g.sched 56, m.curg 184, m.vdsoSP 896, m.vdsoPC 904, gobuf.bp 40
```

That meant the agent needed a DWARF reader. The server already had one (Ep29), so the form
reader and section decompression moved to `shared/`, and both now use the same code.

The unwind table rows for those runtime functions get a new rule:
- **morestack, mcall and systemstack:** go on from `curg.sched`.
- **The clock functions:** go on from `m.vdsoPC/SP`.

A binary without DWARF (built with `-ldflags=-w`) has no layout to read. Its stacks stop at the
switch as before, and the quality note now says exactly why.

## 5. Following it in eBPF

The walk happens inside the BPF program, at sampling time. When it reaches a row that says
"switch":

1. It keeps the frame it's at, so `runtime.morestack` still appears in the stack.
2. It reads `g` from the sampled `r14`, then `g → m → curg.sched` (or `m.vdso*`): each one a
   checked read of the process's memory.
3. It carries on with the goroutine's `pc`, `sp` and `bp`, on the goroutine's stack.

At most two switches per stack, so a corrupt pointer can't loop forever. And when `m.curg`
is null, the scheduler has already let the goroutine go: nothing is waiting below. That
stack ends there and counts as **complete**, because it is.

## 6. 512 bytes

eBPF programs get a 512-byte stack, and the verifier counts every byte.

My first version followed the switch inline, for each frame of the walk, and the program went
past the limit. The second version still did. What worked was **deferring the switch**: the
walk notes "a switch is pending" in its state, which lives in a map, not on the stack. Then,
at the start of its next step, before anything else, it follows the switch once.

The scratch values (`g`, `m`, the word just read, how many switches so far) all live in that
per-CPU state too. The program's stack went from 232 bytes to **248**, well inside the limit.

## 7. The result

A root test runs a Go program that reads the clock in a loop and grows its stacks on
purpose. Samples taken inside the vDSO and inside `runtime.newstack` must be whole, and must
reach the program's own `main.work`. Both do.

And the accuracy check on the Go test app:

| | Before | After |
|---|---|---|
| Stopped at the Go system stack | 1.4% (up to 6% under load) | **0.0%** |

Complete stacks: **100%**.

## 8. What it taught

- **Name a gap before you close it.** Calling the stops what they were made the profile
  honest immediately, and showed exactly where the next fix had to go.
- **Read the layout; never hard-code a runtime's internals.** Go moved a field in the very
  version I was testing with.
- **Move work out of the loop when the verifier says no.** The fix for the stack limit was to
  do the switch once per step instead of inline per frame.
- **Share code across layers by moving it down.** The agent needed DWARF, and the server had a
  reader. It went to `shared/` instead of being copied.
