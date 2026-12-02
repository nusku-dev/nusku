---
date: 2026-11-22
---

# Ep33: Colour That Means Something, and Runs That Stay

*Two small changes that turn a profile from something you look at once into something you
can work with. The flame graph's colour finally says where time is spent, and a profile can
outlive the session, the app and even the build that made it.*

1. [A flame graph that lied with colour](#1-a-flame-graph-that-lied-with-colour)
2. [Colouring by self time](#2-colouring-by-self-time)
3. [Why a run has to stay](#3-why-a-run-has-to-stay)
4. [What a saved run is](#4-what-a-saved-run-is)
5. [Saving from the terminal](#5-saving-from-the-terminal)
6. [What it taught](#6-what-it-taught)

## 1. A flame graph that lied with colour

Until now, a frame's colour said what kind of code it was: program, library, kernel. Its
shade came from a hash of the function's name, so two frames side by side would not blend
together.

That hash was the problem. A deep orange frame *looked* hot. It meant nothing: the same name
always got the same shade, whether the function took 40% of the run or 0.1%. To find where
time was really spent you had to read widths, and in a deep graph the wide frames are mostly
callers, not the code doing the work.

Colour is the first thing the eye reads in a flame graph. It should be able to say "time is
spent here".

## 2. Colouring by self time

The flame graph's toolbar now has a switch: **Kind | Self time**.

In *Self time*, each frame takes its function's self time across the **whole profile**,
relative to the hottest function:

| Self time | Colour |
|---|---|
| none: the function only calls others | neutral gray |
| a little | pale red |
| the hottest function | deep red |

Three choices made it read well:

- **One hue, pale to deep.** Two colours that mean "more" and "less" invite the eye to compare
  hues. One hue only asks "how much".
- **A square-root scale.** On a linear scale, a function at 2% next to one at 40% is almost
  white. Real costs that are small still deserve to be seen, and the square root keeps them
  visible without making them look big.
- **Same function, same colour, everywhere.** A function called from five places is coloured
  by its total self time, so all five frames light up together. That's often the first hint
  that a helper deep in the tree is the real cost.

*Kind* stays the default, because it answers the first question people ask: is this my code,
a library, or the kernel?

## 3. Why a run has to stay

The question behind most profiling is not "where is the time?" but "**did my change make it
faster?**". That needs a before and an after.

Until now, a profile lived only as long as its session. Close the app and it was gone. And
even keeping the app open was not enough: the "before" was taken from a binary you were about
to rebuild, and rebuilding replaces the file the names come from.

So a saved run has to carry everything it needs to be read again: the profile, every name
already resolved, and enough about where it came from to know what it measured.

## 4. What a saved run is

Each run is two files in `~/.local/share/nusku/runs` (or `$NUSKU_RUNS_DIR`, or
`$XDG_DATA_HOME/nusku/runs`):

| File | What it holds |
|---|---|
| `<id>.meta.json` | small, for listing: label, note, program, command, duration, samples, when |
| `<id>.profile.json` | the profile, in the same compact form the UI already reads |

Both are written to a temporary name and renamed, so a list never sees a run half written.

The profile is saved through a new session call, `profile_whole`: the whole run with **every
name built**. If some symbol tables are still being built when you press Save, it waits for
them. A saved run never has gray boxes waiting for names that will not come, and it no longer
needs the program, its libraries or their debug files.

In the app:

- **Save run** on a session asks for a label and a note ("init v1: sort then dedupe").
- A **Saved runs** page lists them, newest first.
- A saved run opens with the same views as a live one: the top functions, the flame graph and
  the call tree. You can rename, export and delete it.

One thing a saved run does not keep is each second of the run. It keeps the whole profile, so
its timeline shows the run but cannot be cut into ranges. Keeping every window would make
each run much bigger, for a feature nobody had asked for yet.

## 5. Saving from the terminal

Before and after are often measured from a script, not from a window. So the CLI saves into
the same place:

```sh
sudo nusku prof --exec ./bench --save "before" --note "sort then dedupe"
```

Getting this right took three small decisions:

- **One format.** The compact profile moved from the app into `client/`, so a run the CLI
  saves is exactly what the app saves and reads. There is no "CLI format".
- **Runs belong to you, not to root.** Profiling needs `sudo`, and under `sudo` the home
  directory is `/root`. A run saved there would be invisible to the app you run as yourself.
  So under `sudo` the store finds the user who ran it (by `SUDO_UID`, in `/etc/passwd`),
  saves into their home, and gives them every folder and file it makes.
- **Check before profiling.** The label is checked before anything starts: a bad label after a
  ten-minute run would be cruel. The command line is read at the start too, in case the
  process has ended by the time the run is saved. With `--from` and `--to`, the part shown is
  the part saved.

## 6. What it taught

- **Every colour should carry a meaning.** A hash-picked shade is decoration that looks like
  data, and people read it as data.
- **"Did it get faster?" starts with keeping the "before".** Comparing came next (Ep34), and
  it was only possible because a run could now outlive everything that made it.
- **A saved thing must stand on its own.** Resolving every name at save time costs a few
  seconds once, and saves a broken run forever.
- **sudo changes who you are.** Anything a root process writes on behalf of a person must end
  up theirs, or it quietly disappears from their point of view.
