---
date: 2026-11-28
---

# Ep39: Two Bugs Found by Taking Screenshots

*I needed good screenshots for the README, so I profiled a small demo program and looked
closely at the result. Two things were wrong: a third of a short program had no names, and
some time was blamed on a function that wasn't running. Both were real accuracy bugs.*

1. [Looking closely](#1-looking-closely)
2. [Bug one: the program was already gone](#2-bug-one-the-program-was-already-gone)
3. [The fix: open it ourselves, if it's the same file](#3-the-fix-open-it-ourselves-if-its-the-same-file)
4. [Bug two: time in _init](#4-bug-two-time-in-_init)
5. [What a PLT stub is](#5-what-a-plt-stub-is)
6. [The fix: name every stub](#6-the-fix-name-every-stub)
7. [What it taught](#7-what-it-taught)

## 1. Looking closely

For the README's comparison screenshot I wrote a small word counter, in two versions with
different hash functions, and profiled each a few times. The comparison was right, but two
rows were not:

| Function | Before | After |
|---|---|---|
| `[libc.so.6]` | 3.4 ms | **320 ms** |
| `_init  wordcount` | **155 ms** | 3.4 ms |

`[libc.so.6]` means "code in libc we couldn't name". libc *always* has names. And `_init` is a
tiny function that runs once, when the program starts. It can't have taken 155 ms.

A screenshot meant for strangers is a good reason to look at every row.

## 2. Bug one: the program was already gone

The "after" version was fast: about **one second** per run. Profiling it with debug logs
showed the cause in one line:

```
DEBUG agent: binary not sent: it cannot be opened path=/usr/lib/x86_64-linux-gnu/libc.so.6 cause=Unreadable
```

Since Ep32, a binary's symbols are sent after the binary first appears in a sample, not up
front. The kernel's symbols go first, which is 10 MB. By the time it was libc's turn, the
program had **already exited**.

That mattered because of how the agent opens a binary:

1. through `/proc/<pid>/root/<path>`, so a program in a container is read from *its* files,
   not ours;
2. or, failing that, through `/proc/<pid>/map_files/`, which still works for a file that was
   deleted or rebuilt while the program ran (Ep32).

Both paths live under `/proc/<pid>`. Once the process exits, `/proc/<pid>` is gone, and both
fail. A program that runs for a second, like most command-line tools and many benchmarks,
lost the names of its libraries.

## 3. The fix: open it ourselves, if it's the same file

When both ways fail, the agent now opens the path **as it sees it**. But a path is only a
name, and the file behind it may not be the one the program ran: it might have been rebuilt,
or replaced by a package upgrade, or be a different file in another container.

So the file is taken only if it is **provably the same**:

- the same **inode** as the mapping the program had; and
- the same **build ID**, which was already checked for every binary.

Otherwise it's refused, as before. A new test runs a process, lets it exit, and checks that
its mapping still opens by path when the inode matches, and is refused when the inode differs
or is unknown.

On the one-second demo, libc is now named down to the line:

```
     37.6% ███▊         37.6% ███▊        __strcmp_avx2  libc.so.6  strcmp-avx2.S:995
```

## 4. Bug two: time in _init

With libc named, the second row still stood out: `_init`, between 2% and 6% of the samples,
in a program that calls `_init` exactly once.

Looking at the binary:

```
  [12] .init       0x1000   size 0x1b     ← _init lives here
  [13] .plt        0x1020   size 0xa0
  [14] .plt.got    0x10c0   size 0x10
  [15] .plt.sec    0x10d0   size 0x90
  [16] .text       0x1160                 ← main starts here
```

And the symbol table:

```
0000000000001000      T _init         ← no size
0000000000001160 24e  T main
```

`_init` has **no size**. When a symbol has no size, the server assumes it lasts until the next
symbol, and that rule is usually right. Here the next symbol is `main`, so `_init` was assumed
to cover everything up to it, including the whole PLT. Every sample in the PLT was named
`_init`.

## 5. What a PLT stub is

When `wordcount` calls `strcmp`, it doesn't jump into libc directly. It doesn't know where
libc was loaded. It calls a tiny **stub** in its own PLT, the procedure linkage table, and
the stub jumps on to wherever the dynamic loader put `strcmp`.

The stub is a few instructions, so each call spends a little time there. A program that calls
`strcmp` hundreds of millions of times spends real time there: 5.8% in the demo. That time
is real, and it deserves the right name, `strcmp@plt`, which is how `perf` shows it.

The stubs have no symbols, but everything needed to name them is in the binary:

- `.rela.plt` has one relocation per stub, in stub order, each pointing to the symbol it
  jumps to;
- `.dynsym` and `.dynstr` hold those symbols' names;
- `.plt.sec` (or `.plt`, on binaries built without CET) holds the stubs, 16 bytes each.

## 6. The fix: name every stub

The agent already has the whole file when it sends a binary. So it now builds a small symbol
table for the stubs:

| Address | Name |
|---|---|
| each stub in `.plt.sec` | `strcmp@plt`, `malloc@plt`, … |
| the lazy-binding part of `.plt`, and `.plt.got` | `[plt]` |

It's written in the standard ELF symbol format and sent to the server as two new sections.
The server adds them to the binary's own symbols. `_init` now ends where the first stub
begins.

One more detail: the server cuts every name at its first `@`, because `memcpy@@GLIBC_2.14`
is just `memcpy`. That would have turned `strcmp@plt` into `strcmp`, which is worse than
`_init`: it looks like the real function, in the wrong library. A name ending in `@plt` now
keeps it.

```
     55.9% █████▌       55.9% █████▌      __strcmp_avx2  libc.so.6  strcmp-avx2.S:326
     25.2% ██▌          89.7% ████████▉   find_word  slow  wordcount.c:27  inlined
      5.8% ▌             5.8% ▌           strcmp@plt  slow
```

Two tests pin it. On `/bin/sh`, every stub gets a `name@plt` inside a PLT section. And a
synthetic table with a sizeless `_init`, a stub and `main` names each address correctly.

## 7. What it taught

- **Look at your own output as a stranger would.** Both bugs had been there for a while. It
  took preparing something for other people to read every row.
- **Short programs are a different world.** Everything that happens "after the first
  sample" may happen after the program is gone. The fallback had to work without `/proc`.
- **A path is a name, not a file.** Opening by path is only safe with proof it's the same
  file: the inode and the build ID.
- **"Lasts until the next symbol" is a guess.** It's a good one, until the next symbol is far
  away and something unnamed sits in between. Naming the gap is better than stretching the
  guess.
