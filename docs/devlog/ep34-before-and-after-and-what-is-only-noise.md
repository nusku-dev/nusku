---
date: 2026-11-23
---

# Ep34: Before and After, and What Is Only Noise

*Two saved runs side by side, function by function. The hard part is not drawing the
difference. It is knowing when a difference is real, and when it is luck that a sampler would
show for any change at all.*

1. [Putting two runs side by side](#1-putting-two-runs-side-by-side)
2. [The trap: every number moves](#2-the-trap-every-number-moves)
3. [Sampling noise](#3-sampling-noise)
4. [The page](#4-the-page)
5. [The noise a sampler can't see](#5-the-noise-a-sampler-cant-see)
6. [Series: running each side more than once](#6-series-running-each-side-more-than-once)
7. [An example](#7-an-example)
8. [What it taught](#8-what-it-taught)

## 1. Putting two runs side by side

Ep33 made a run survive. The next step is the reason to keep one: compare the before with the
after.

Each run is turned into two lists: per function, its **self** time and its **total** time.
Then the two lists are matched. The obvious key is the function's name, but the name alone
is not enough (`main` is in every program), and the full path is too much: a rebuild into
another folder would no longer match. So the key is **function name plus module file name**:
`find_word` in `wordcount`, `strcmp` in `libc.so.6`.

There are two units, and the page says when to use which:

| Unit | Use it when |
|---|---|
| **CPU time** (seconds) | both runs did the same work: a benchmark, a fixed input |
| **Share of run** (%) | the runs lasted different times: a server under live load |

If the runs lasted very different times, a warning says so and suggests the right unit.

## 2. The trap: every number moves

Profile the same program twice, and every function's number changes a little. Profile it
against itself and compare: dozens of functions are "faster" or "slower", by 1%, 3%, 8%.

None of that is real. It's what sampling does. A comparison that colours every one of those
red or green trains you to ignore the colours, and then you miss the one change that matters.

So the first job of a comparison is to say **which changes are only noise**.

## 3. Sampling noise

A profiler samples at 99 Hz. A function seen in `n` samples is uncertain by about `√n`
samples: that is how counting random events behaves. A function seen 100 times might as well
have been seen 90 or 110.

For each function, the comparison computes the uncertainty of both sides together, and a
change counts only when it is larger than **three times** that.

Why three, not two? I tried two first. Comparing a program with **itself** then still flagged
a function or two "by chance" among hundreds. That's what two standard deviations means when
you test many things at once: a few always cross it. At three, comparing a program with
itself says "same" everywhere, as it should.

## 4. The page

- **The totals** at the top: before, after, and the change, in the unit picked.
- **A table of functions by change.** Real changes come first, largest first; the rest say
  `≈ same (within noise)`.
- **A diff flame graph** in the shape of the after run (or the before, one click away):
  **green** where less time was spent, **red** where more, **gray** for noise.
- **Pick a function** to root the graph at it, across all its callers. That shows what
  changed *inside* it.

You start a comparison from Saved runs (tick two, Compare) or from a run's page (Compare
with…). The older run is the before, and Swap flips them.

## 5. The noise a sampler can't see

Sampling noise was not the whole story. Run a benchmark three times on a laptop and the
runs differ by 5–10%, because the machine is doing other things: a browser tab, a build, the
CPU changing its clock. None of that is in `√n`.

One run of each version cannot tell that apart from a real change. A 7% "improvement" could
be your code, or could be that the before ran while your browser was busy.

The only honest way to measure that noise is to **run each version more than once**, and see
how much the runs differ from each other.

## 6. Series: running each side more than once

```sh
sudo nusku prof --exec ./bench --repeat 5 --save "after"
```

`--repeat N` launches and profiles the program N times, and saves each as `after (k/5)`, all
in one **series**. Then it prints each run's CPU time, the mean, the range, and how much the
runs differ:

```
  mean  3.36 s on the CPU   from 3.06 to 3.68 s   runs differ by ±9.2%
```

In the comparison, each side is now a list of runs. A function's value is its **mean** over
the runs, and its uncertainty is the larger of:

- the sampling noise, as before; and
- the **spread of the runs**, divided by `√n`, the usual uncertainty of a mean.

A change still counts past three of those. One run on a side works exactly as before.

A series appears as one row in Saved runs, with its run count, and is picked as a whole.

## 7. An example

This one comes from the screenshots taken for the README a day later (Ep40). It's a word
counter with a weak hash (`h * 3 + c`), against the same program with FNV-1a, three runs of
each:

| | Before | After | Change |
|---|---|---|---|
| **CPU time** | 13.50 s | 3.97 s | **−71%** |
| `__strcmp_avx2` | 7.66 s | 1.23 s | −84% |
| `find_word` | 3.16 s | 764 ms | −76% |
| `hash` | 620 ms | 929 ms | **+50%** |
| `count_words` | 1.22 s | 990 ms | ≈ same (within noise) |

The weak hash put many words in the same slots, so most of the time went into `strcmp`
comparing them. The better hash costs **more** per word: +50%, shown in red. It is still a
huge win overall, because it removes the collisions.

That red line is my favourite part of this feature. A stopwatch says "71% faster" and stops
there. The comparison shows what the speed cost, and where.

## 8. What it taught

- **A comparison's first job is saying "no change".** Without a noise test, every comparison
  looks like a result.
- **Test the test against itself.** Comparing a program with itself is the cheapest way to
  find out whether a noise threshold is honest. Two σ failed it; three passed.
- **Not all noise is in the data.** Sampling noise can be computed from one run. Machine noise
  can only be measured by running again.
- **Small, real costs matter as much as big wins.** The +50% on `hash` is the kind of thing that
  becomes the next optimization.
