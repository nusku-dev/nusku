---
date: 2026-11-26
---

# Ep37: The Kernel's Names in a Tenth of a Second

*Every run started by reading 200 000 kernel symbols, and that took longer than many runs
lasted. It turned out the slow part wasn't our parser at all. The fix was not to read the
kernel's symbols again until they could have changed.*

1. [The second every run paid](#1-the-second-every-run-paid)
2. [Measuring before optimizing](#2-measuring-before-optimizing)
3. [When do kernel symbols change?](#3-when-do-kernel-symbols-change)
4. [The cache](#4-the-cache)
5. [The bug in the first version](#5-the-bug-in-the-first-version)
6. [The result](#6-the-result)
7. [What it taught](#7-what-it-taught)

## 1. The second every run paid

To name kernel frames, the agent reads `/proc/kallsyms`: every function in the kernel and its
loaded modules, about 200 000 lines. Ep32 already had to make a stopping run *wait* for that
read, because a short run could end before it finished.

Every run paid it, and the CLI paid it on every command: `nusku prof` on a two-second
program spent a good share of its time learning kernel names it had learned a minute
earlier.

## 2. Measuring before optimizing

My first instinct was to make the parser faster. I measured first, and it's a good thing I
did:

| | Time to read the kernel's symbols |
|---|---|
| Debug build | 3.6–3.8 s |
| ReleaseSafe build | 1.4–1.6 s |
| `cat /proc/kallsyms > /dev/null` | **1.1 s** |

The kernel itself takes **1.1 seconds** just to write the file out. It formats every line on
demand, under its own locks. Our parsing was the smaller part. Even a perfect parser would
leave that second.

So the question changed from "how do we read it faster?" to "**how do we not read it?**".

## 3. When do kernel symbols change?

Kernel symbols change in exactly two situations:

1. **A reboot.** The kernel is loaded at a new random address (KASLR), so every address moves.
2. **A module is loaded or removed.** Its functions appear or disappear.

Nusku already identifies the running kernel by its build ID and the address of `_text` (Ep17).
That pair changes on every reboot. For modules, `/proc/modules` lists every loaded module, and
reading it is instant.

So the cache key is: **kernel id + a fingerprint of the loaded modules**.

## 4. The cache

After a real read, the parsed symbols are written to `~/.cache/nusku` (or
`$XDG_CACHE_HOME/nusku`):

```
kallsyms-b453d2206a608dc1.bin     10.7 MB, mode 0600
```

- **The header** holds a magic number, the kernel id, the modules fingerprint and the sizes.
  A file is used only if both the id and the fingerprint match what's running now.
- **Written safely.** The file is written to a temporary name, then renamed, so a reader never
  sees half a file.
- **Private.** The folder is `0700` and the file `0600`. Kernel addresses are sensitive: they
  are exactly what KASLR exists to hide.
- **One file kept.** Storing a new one deletes the others: older boots and old module sets.
- **Only real runs use it.** Tests run with made-up kernel ids, and must never leave a wrong
  cache behind for the next real run, so the cache is off unless the run asks for it.

Under `sudo`, the cache lives in root's home, where nothing else reads it.

## 5. The bug in the first version

The first version missed the cache **every time**. I had three runs in a row, all reading
`kallsyms` and all writing a new cache file, each under a different name.

The fingerprint hashed `/proc/modules` whole, and a line of it looks like this:

```
xt_nat 12288 30 - Live 0x0000000000000000
```

The third field, `30`, is the module's **use count**: how many things are using it right now.
That changes all the time, with network connections, devices, anything. The fingerprint
changed with it.

The fix: hash only the name, the size and the address of each module. A unit test pins it:
the same modules with different use counts give the same fingerprint, and one more module
gives a different one.

## 6. The result

Three runs in a row, from a cold cache:

| Run | Kernel symbols from | Time |
|---|---|---|
| 1 | `kallsyms` | 1.6 s |
| 2 | cache | **0.1 s** |
| 3 | cache | **0.1 s** |

Deleting the current cache file sent the next run back to `kallsyms`, which rebuilt it and
removed a stale file I had planted. That is exactly the behaviour you want.

## 7. What it taught

- **Measure the floor before optimizing.** `cat /proc/kallsyms` took 1.1 s. No parser could
  beat that, so a faster parser was never the answer.
- **The fastest work is the work you don't do.** The answer was to work out when the data
  could change, and to read it only then.
- **Fingerprint what defines the thing, not everything near it.** The use count was in the
  same file, and it had nothing to do with which symbols exist.
- **Treat kernel addresses as secrets.** They are what KASLR protects, so the cache is private
  to its user, like an SSH key.
