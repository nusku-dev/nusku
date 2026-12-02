<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from "vue";
import { withBase } from "vitepress";

const repo = "https://github.com/nusku-dev/nusku";
const install =
  "git clone https://github.com/nusku-dev/nusku && cd nusku && zig build -Doptimize=ReleaseSafe";
const copied = ref(false);

async function copyInstall() {
  try {
    await navigator.clipboard.writeText(install);
    copied.value = true;
    setTimeout(() => (copied.value = false), 1600);
  } catch {
    copied.value = false;
  }
}

const features = [
  {
    icon: "M4 12h4l3-8 4 16 3-8h2",
    title: "Nothing to change",
    text: "No rebuild, no instrumenting, no frame pointers. Stacks are unwound from the tables every binary already carries.",
  },
  {
    icon: "M5 5h14v14H5zM9 9h6M9 13h6M9 17h3",
    title: "Real names",
    text: "Functions with their file and line, inlined calls, the kernel, the vDSO, and PLT stubs. Debug symbols download on their own.",
  },
  {
    icon: "M3 20h18M5 16h14M7 12h10M9 8h6M11 4h2",
    title: "Live flame graphs",
    text: "Top functions, flame graph and call tree fill in while the program runs. Drag across the CPU chart to zoom into the slow part.",
  },
  {
    icon: "M4 18l5-6 4 3 7-9M15 6h5v5",
    title: "Before and after",
    text: "Save runs, change your code, compare function by function. Anything inside the noise is called noise, not a win.",
  },
  {
    icon: "M12 7v5l3 2M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z",
    title: "Every call, timed",
    text: "Probe one function in a running program: calls per second, p50, p99, the slowest call, and a histogram of all of them.",
  },
  {
    icon: "M12 3l8 4v5c0 5-3.5 8-8 9-4.5-1-8-4-8-9V7z M9 12l2 2 4-4",
    title: "Honest numbers",
    text: "Every profile says how complete it is, and what it could not see. CI checks it against programs with a known profile.",
  },
];

const showcase = [
  {
    kicker: "Live",
    title: "Watch where the time goes, as it goes",
    text: "Attach to a process or launch one. The flame graph colours by kind of code or by self time, and every frame is named, through your code, its libraries and the kernel.",
    image: "/screenshots/flame.png",
    alt: "A flame graph of xz compressing a file, every frame named",
  },
  {
    kicker: "Compare",
    title: "Prove your change made it faster",
    text: "Repeat a run a few times, save it, and compare. Green is less time, red is more, gray is noise. Here a better hash cut CPU time by 71%, and the comparison shows its price: the hash itself costs 50% more.",
    image: "/screenshots/compare.png",
    alt: "Comparing two versions of a word counter, 71% less CPU time",
  },
  {
    kicker: "Probe",
    title: "One function, every call",
    text: "Sampling says how much. A probe says how often and how long each time. Here lzma_code shows two clear groups of calls, which no profile could reveal.",
    image: "/screenshots/probe.png",
    alt: "A probe on lzma_code with calls per second, time per call and a histogram",
  },
];

const steps = [
  {
    n: "01",
    title: "Sample",
    text: "A timer fires 99 times a second on every CPU. eBPF walks the stack right there, in the kernel.",
  },
  {
    n: "02",
    title: "Count",
    text: "The agent groups identical stacks and reports once a second, with the binaries they ran in.",
  },
  {
    n: "03",
    title: "Name",
    text: "The server turns addresses into functions, files and lines, from symbols and DWARF.",
  },
  {
    n: "04",
    title: "Show",
    text: "The terminal, the desktop app and the web page all read from the same profile.",
  },
];

const episodes = [
  { n: 40, title: "Shipping 0.1.0", link: "/devlog/ep40-shipping-0-1-0" },
  {
    n: 39,
    title: "Two bugs found by taking screenshots",
    link: "/devlog/ep39-two-bugs-found-by-taking-screenshots",
  },
  {
    n: 36,
    title: "Following Go off its system stack",
    link: "/devlog/ep36-following-go-off-its-system-stack",
  },
];

type Line = { text: string; kind: "cmd" | "dim" | "head" | "row" };
const script: Line[] = [
  { text: "$ sudo nusku-cli prof --exec ./c-app -- 3", kind: "cmd" },
  { text: "", kind: "dim" },
  {
    text: "  nusku  c-app [pid 78520] · 3.2 s · 297 samples at 99 Hz · process exited",
    kind: "head",
  },
  { text: "", kind: "dim" },
  { text: "  Top functions  by self time, 6 of 9 that ran", kind: "dim" },
  { text: "    SELF               TOTAL              FUNCTION", kind: "dim" },
  {
    text: "     49.4% ████▉        50.1% █████       hot_leaf  c-app",
    kind: "row",
  },
  {
    text: "     29.2% ██▉          29.6% ██▉         recurse  c-app",
    kind: "row",
  },
  {
    text: "     11.1% █            19.8% █▉          msort_with_tmp.part.0  libc.so.6  qsort.c:233",
    kind: "row",
  },
  {
    text: "      7.0% ▋             7.0% ▋           compare  c-app",
    kind: "row",
  },
];
const shown = ref<Line[]>([]);
const typed = ref("");
const terminal = ref<HTMLElement | null>(null);
let timers: ReturnType<typeof setTimeout>[] = [];
let observer: IntersectionObserver | null = null;

function play() {
  const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  if (reduced) {
    shown.value = script;
    return;
  }
  const command = script[0].text;
  for (let i = 0; i <= command.length; i++) {
    timers.push(
      setTimeout(() => (typed.value = command.slice(0, i)), 300 + i * 38),
    );
  }
  const start = 300 + command.length * 38 + 500;
  script.slice(1).forEach((line, index) => {
    timers.push(setTimeout(() => shown.value.push(line), start + index * 160));
  });
}

onMounted(() => {
  if (!terminal.value) return;
  observer = new IntersectionObserver(
    (entries) => {
      if (entries.some((entry) => entry.isIntersecting)) {
        observer?.disconnect();
        play();
      }
    },
    { threshold: 0.35 },
  );
  observer.observe(terminal.value);
});

onBeforeUnmount(() => {
  observer?.disconnect();
  timers.forEach(clearTimeout);
  timers = [];
});
</script>

<template>
  <div class="landing">
    <section class="hero">
      <div class="glow" aria-hidden="true" />
      <div class="hero-text">
        <span class="pill"
          ><span class="dot" />v0.1.0 · Linux · eBPF · Zig</span
        >
        <img
          class="hero-logo"
          :src="withBase('/logo.png')"
          alt=""
          width="88"
          height="90"
        />
        <h1>See where your program's time <span>actually goes.</span></h1>
        <p class="lead">
          Nusku is a CPU profiler for Linux. Point it at any process and see,
          function by function, where the time goes, live. No rebuild, no code
          changes, no frame pointers needed.
        </p>
        <div class="actions">
          <a class="btn primary" :href="withBase('/documentation/')"
            >Get started</a
          >
          <a class="btn" :href="repo" target="_blank" rel="noreferrer">
            <svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">
              <path
                fill="currentColor"
                d="M12 .5a11.5 11.5 0 0 0-3.64 22.41c.58.1.79-.25.79-.56v-2c-3.2.7-3.88-1.37-3.88-1.37-.53-1.33-1.28-1.69-1.28-1.69-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.7 1.26 3.36.96.1-.75.4-1.26.73-1.55-2.55-.29-5.24-1.28-5.24-5.69 0-1.26.45-2.29 1.19-3.09-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.17 1.18a11 11 0 0 1 5.77 0c2.2-1.49 3.17-1.18 3.17-1.18.63 1.59.23 2.76.11 3.05.74.8 1.19 1.83 1.19 3.09 0 4.42-2.69 5.39-5.26 5.68.41.36.78 1.06.78 2.14v3.17c0 .31.21.67.8.56A11.5 11.5 0 0 0 12 .5z"
              />
            </svg>
            GitHub
          </a>
          <a class="btn ghost" :href="withBase('/devlog/')"
            >Read the devlog →</a
          >
        </div>
        <button
          class="install"
          type="button"
          @click="copyInstall"
          :aria-label="'Copy: ' + install"
        >
          <span class="prompt">$</span>
          <code>zig build -Doptimize=ReleaseSafe</code>
          <span class="copy">{{ copied ? "Copied" : "Copy install" }}</span>
        </button>
      </div>
      <figure class="window hero-shot">
        <div class="window-bar">
          <i /><i /><i /><span>nusku-app · xz, live</span>
        </div>
        <img
          :src="withBase('/screenshots/live.png')"
          alt="Nusku profiling xz live: top functions, a flame graph and the CPU of the run"
        />
      </figure>
    </section>

    <section class="stats" aria-label="Nusku in numbers">
      <div>
        <strong>99 Hz</strong
        ><span>on every CPU, stacks walked in the kernel</span>
      </div>
      <div><strong>0</strong><span>lines of your code to change</span></div>
      <div><strong>3</strong><span>programs: CLI, desktop app, web</span></div>
      <div>
        <strong>C · Zig · Go</strong
        ><span>checked for accuracy on every push</span>
      </div>
    </section>

    <section class="block">
      <header class="block-head">
        <span class="kicker">Why Nusku</span>
        <h2>A profiler that tells you the truth</h2>
        <p>
          <code>top</code> says your program is at 100% CPU. It doesn't say why.
          Nusku does.
        </p>
      </header>
      <div class="features">
        <article
          v-for="feature in features"
          :key="feature.title"
          class="feature"
        >
          <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true">
            <path
              :d="feature.icon"
              fill="none"
              stroke="currentColor"
              stroke-width="1.8"
              stroke-linecap="round"
              stroke-linejoin="round"
            />
          </svg>
          <h3>{{ feature.title }}</h3>
          <p>{{ feature.text }}</p>
        </article>
      </div>
    </section>

    <section
      v-for="(item, index) in showcase"
      :key="item.title"
      class="show"
      :class="{ flip: index % 2 === 1 }"
    >
      <div class="show-text">
        <span class="kicker">{{ item.kicker }}</span>
        <h2>{{ item.title }}</h2>
        <p>{{ item.text }}</p>
      </div>
      <figure class="window">
        <div class="window-bar"><i /><i /><i /></div>
        <img :src="withBase(item.image)" :alt="item.alt" loading="lazy" />
      </figure>
    </section>

    <section class="block terminal-block">
      <header class="block-head">
        <span class="kicker">Terminal</span>
        <h2>Or never leave the shell</h2>
        <p>
          <code>nusku-cli</code> is one static binary. Profile, save, repeat,
          probe, all from a script.
        </p>
      </header>
      <div
        ref="terminal"
        class="terminal"
        role="img"
        aria-label="nusku-cli profiling a program and printing its top functions"
      >
        <div class="window-bar"><i /><i /><i /><span>bash</span></div>
        <pre><span class="cmd">{{ typed }}</span><span v-if="shown.length === 0" class="caret" /><template v-for="(line, index) in shown" :key="index">
<span :class="line.kind">{{ line.text }}</span></template></pre>
      </div>
    </section>

    <section class="block">
      <header class="block-head">
        <span class="kicker">How it works</span>
        <h2>From a CPU interrupt to a line of code</h2>
      </header>
      <ol class="steps">
        <li v-for="step in steps" :key="step.n">
          <span class="num">{{ step.n }}</span>
          <h3>{{ step.title }}</h3>
          <p>{{ step.text }}</p>
        </li>
      </ol>
    </section>

    <section class="block devlog">
      <div class="devlog-text">
        <span class="kicker">Built in the open</span>
        <h2>40 episodes, from an empty folder to 0.1.0</h2>
        <p>
          Every piece was written by hand to understand how it works: the BPF
          loader, stack unwinding from DWARF inside the kernel, the symbol
          tables. The devlog explains each step, and every bug.
        </p>
        <a class="btn" :href="withBase('/devlog/')">All episodes →</a>
      </div>
      <ul class="episodes">
        <li v-for="episode in episodes" :key="episode.n">
          <a :href="withBase(episode.link)">
            <span class="ep">Ep{{ episode.n }}</span>
            <span>{{ episode.title }}</span>
          </a>
        </li>
      </ul>
    </section>

    <section class="cta">
      <img :src="withBase('/logo.png')" alt="" width="64" height="66" />
      <h2>Stop guessing why it's slow.</h2>
      <p>Linux on x86_64, kernel 5.11 or newer, and Zig 0.16.</p>
      <div class="actions">
        <a class="btn primary" :href="withBase('/documentation/')"
          >Get started</a
        >
        <a class="btn" :href="repo" target="_blank" rel="noreferrer"
          >Star on GitHub</a
        >
      </div>
    </section>
  </div>
</template>

<style scoped>
.landing {
  --amber: #f5a623;
  --amber-hi: #ffc04d;
  --ink: #3b2304;
  --panel: var(--vp-c-bg-soft);
  --line: var(--vp-c-divider);
  overflow: hidden;
}

.hero {
  position: relative;
  max-width: 1200px;
  margin: 0 auto;
  padding: 72px 24px 40px;
  text-align: center;
}

.glow {
  position: absolute;
  inset: -120px 0 auto;
  height: 620px;
  background:
    radial-gradient(
      600px 300px at 50% 30%,
      rgba(245, 166, 35, 0.22),
      transparent 70%
    ),
    radial-gradient(
      500px 260px at 70% 60%,
      rgba(235, 104, 52, 0.12),
      transparent 70%
    );
  pointer-events: none;
}

.hero-text {
  position: relative;
  max-width: 820px;
  margin: 0 auto;
}

.pill {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 6px 14px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--panel);
  color: var(--vp-c-text-2);
  font-size: 0.82rem;
  font-weight: 560;
}

.dot {
  width: 7px;
  height: 7px;
  border-radius: 50%;
  background: #22c55e;
  box-shadow: 0 0 0 4px rgba(34, 197, 94, 0.18);
}

.hero-logo {
  display: block;
  margin: 28px auto 8px;
  filter: drop-shadow(0 10px 30px rgba(245, 166, 35, 0.35));
}

h1 {
  margin: 12px 0 0;
  font-size: clamp(2.4rem, 6vw, 4.4rem);
  font-weight: 780;
  line-height: 1.03;
  letter-spacing: -0.045em;
}

h1 span {
  background: linear-gradient(
    100deg,
    var(--amber-hi),
    var(--amber) 45%,
    #eb6834
  );
  -webkit-background-clip: text;
  background-clip: text;
  color: transparent;
}

.lead {
  max-width: 640px;
  margin: 22px auto 0;
  color: var(--vp-c-text-2);
  font-size: 1.15rem;
  line-height: 1.65;
}

.actions {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 12px;
  margin-top: 30px;
}

.btn {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 11px 20px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: var(--panel);
  color: var(--vp-c-text-1);
  font-size: 0.95rem;
  font-weight: 620;
  text-decoration: none;
  transition:
    transform 0.15s ease,
    border-color 0.15s ease,
    background 0.15s ease;
}

.btn:hover {
  border-color: var(--amber);
  transform: translateY(-1px);
}

.btn.primary {
  border-color: var(--amber);
  background: var(--amber);
  color: var(--ink);
  box-shadow: 0 8px 28px rgba(245, 166, 35, 0.3);
}

.btn.primary:hover {
  background: var(--amber-hi);
}

.btn.ghost {
  border-color: transparent;
  background: transparent;
  color: var(--vp-c-text-2);
}

.install {
  display: inline-flex;
  align-items: center;
  gap: 12px;
  margin-top: 26px;
  padding: 10px 12px 10px 16px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: #0d0d10;
  color: #e4e4e7;
  font-family: var(--vp-font-family-mono);
  font-size: 0.86rem;
  cursor: pointer;
}

.install .prompt {
  color: var(--amber);
}

.install code {
  background: none;
  color: inherit;
  padding: 0;
  white-space: nowrap;
}

.install .copy {
  padding: 4px 10px;
  border-radius: 6px;
  background: #1c1c21;
  color: #a1a1aa;
  font-family: var(--vp-font-family-base);
  font-size: 0.75rem;
  font-weight: 600;
}

.window {
  margin: 0;
  overflow: hidden;
  border: 1px solid #26262b;
  border-radius: 14px;
  background: #0b0b0e;
  box-shadow:
    0 30px 80px rgba(0, 0, 0, 0.45),
    0 0 0 1px rgba(255, 255, 255, 0.02);
}

.window img {
  display: block;
  width: 100%;
  height: auto;
}

.window-bar {
  display: flex;
  align-items: center;
  gap: 7px;
  padding: 11px 14px;
  border-bottom: 1px solid #1f1f24;
  background: #121216;
}

.window-bar i {
  width: 11px;
  height: 11px;
  border-radius: 50%;
  background: #3f3f46;
}

.window-bar i:first-child {
  background: #ef4444;
}

.window-bar i:nth-child(2) {
  background: #eab308;
}

.window-bar i:nth-child(3) {
  background: #22c55e;
}

.window-bar span {
  margin-left: 10px;
  color: #71717a;
  font-size: 0.78rem;
}

.hero-shot {
  position: relative;
  max-width: 1100px;
  margin: 56px auto 0;
  box-shadow:
    0 40px 120px rgba(245, 166, 35, 0.16),
    0 30px 80px rgba(0, 0, 0, 0.5);
}

.stats {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  max-width: 1100px;
  margin: 40px auto 0;
  padding: 0 24px;
  gap: 1px;
}

.stats div {
  display: flex;
  flex-direction: column;
  gap: 6px;
  padding: 22px;
  border-top: 1px solid var(--line);
}

.stats strong {
  font-size: 1.6rem;
  font-weight: 760;
  letter-spacing: -0.03em;
}

.stats span {
  color: var(--vp-c-text-2);
  font-size: 0.9rem;
}

.block {
  max-width: 1100px;
  margin: 0 auto;
  padding: 96px 24px 0;
}

.block-head {
  max-width: 660px;
  margin: 0 auto 40px;
  text-align: center;
}

.kicker {
  color: var(--amber);
  font-size: 0.78rem;
  font-weight: 750;
  letter-spacing: 0.12em;
  text-transform: uppercase;
}

h2 {
  margin: 10px 0 0;
  padding: 0;
  border: 0;
  font-size: clamp(1.8rem, 3.6vw, 2.6rem);
  font-weight: 760;
  line-height: 1.12;
  letter-spacing: -0.035em;
}

.block-head p,
.show-text p,
.devlog-text p {
  margin-top: 14px;
  color: var(--vp-c-text-2);
  font-size: 1.05rem;
  line-height: 1.7;
}

.features {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  gap: 16px;
}

.feature {
  padding: 26px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--panel);
  transition:
    border-color 0.2s ease,
    transform 0.2s ease;
}

.feature:hover {
  border-color: rgba(245, 166, 35, 0.5);
  transform: translateY(-2px);
}

.feature svg {
  padding: 9px;
  width: 40px;
  height: 40px;
  border-radius: 10px;
  background: rgba(245, 166, 35, 0.12);
  color: var(--amber);
}

.feature h3 {
  margin: 16px 0 6px;
  font-size: 1.08rem;
  font-weight: 680;
}

.feature p {
  color: var(--vp-c-text-2);
  font-size: 0.94rem;
  line-height: 1.6;
}

.show {
  display: grid;
  grid-template-columns: 0.8fr 1.2fr;
  align-items: center;
  gap: 56px;
  max-width: 1200px;
  margin: 0 auto;
  padding: 110px 24px 0;
}

.show.flip {
  grid-template-columns: 1.2fr 0.8fr;
}

.show.flip .show-text {
  order: 2;
}

.terminal {
  max-width: 900px;
  margin: 0 auto;
  overflow: hidden;
  border: 1px solid #26262b;
  border-radius: 14px;
  background: #0b0b0e;
  box-shadow: 0 30px 80px rgba(0, 0, 0, 0.45);
}

.terminal pre {
  min-height: 300px;
  margin: 0;
  padding: 22px 24px;
  overflow-x: auto;
  color: #d4d4d8;
  font-family: var(--vp-font-family-mono);
  font-size: 0.84rem;
  line-height: 1.65;
  white-space: pre;
}

.terminal .cmd {
  color: #f4f4f5;
}

.terminal .head {
  color: #fbbf24;
  font-weight: 600;
}

.terminal .dim {
  color: #71717a;
}

.terminal .row {
  color: #e4e4e7;
}

.caret {
  display: inline-block;
  width: 8px;
  height: 1.1em;
  margin-left: 2px;
  vertical-align: text-bottom;
  background: var(--amber);
  animation: blink 1s steps(1) infinite;
}

@keyframes blink {
  50% {
    opacity: 0;
  }
}

.steps {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 16px;
  margin: 0;
  padding: 0;
  list-style: none;
}

.steps li {
  position: relative;
  padding: 26px 22px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--panel);
}

.steps li:not(:last-child)::after {
  content: "→";
  position: absolute;
  top: 50%;
  right: -14px;
  z-index: 1;
  color: var(--amber);
  font-weight: 700;
  transform: translateY(-50%);
}

.num {
  color: var(--amber);
  font-family: var(--vp-font-family-mono);
  font-size: 0.85rem;
  font-weight: 700;
}

.steps h3 {
  margin: 10px 0 6px;
  font-size: 1.1rem;
  font-weight: 700;
}

.steps p {
  color: var(--vp-c-text-2);
  font-size: 0.92rem;
  line-height: 1.6;
}

.devlog {
  display: grid;
  grid-template-columns: 1fr 1fr;
  align-items: center;
  gap: 48px;
}

.devlog .btn {
  margin-top: 22px;
}

.episodes {
  display: grid;
  gap: 12px;
  margin: 0;
  padding: 0;
  list-style: none;
}

.episodes a {
  display: flex;
  align-items: center;
  gap: 14px;
  padding: 18px 20px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--panel);
  color: var(--vp-c-text-1);
  font-weight: 600;
  text-decoration: none;
  transition: border-color 0.15s ease;
}

.episodes a:hover {
  border-color: var(--amber);
}

.ep {
  padding: 3px 9px;
  border-radius: 6px;
  background: rgba(245, 166, 35, 0.14);
  color: var(--amber);
  font-family: var(--vp-font-family-mono);
  font-size: 0.8rem;
}

.cta {
  position: relative;
  max-width: 1100px;
  margin: 110px auto 80px;
  padding: 64px 24px;
  border: 1px solid var(--line);
  border-radius: 20px;
  background:
    radial-gradient(
      500px 220px at 50% 0%,
      rgba(245, 166, 35, 0.16),
      transparent 70%
    ),
    var(--panel);
  text-align: center;
}

.cta img {
  display: block;
  margin: 0 auto 18px;
}

.cta p {
  margin-top: 10px;
  color: var(--vp-c-text-2);
}

@media (max-width: 960px) {
  .features,
  .steps {
    grid-template-columns: repeat(2, 1fr);
  }

  .steps li::after {
    display: none;
  }

  .show,
  .show.flip,
  .devlog {
    grid-template-columns: 1fr;
    gap: 28px;
  }

  .show.flip .show-text {
    order: 0;
  }

  .stats {
    grid-template-columns: repeat(2, 1fr);
  }
}

@media (max-width: 600px) {
  .hero {
    padding-top: 44px;
  }

  .features,
  .steps,
  .stats {
    grid-template-columns: 1fr;
  }

  .install code {
    font-size: 0.78rem;
  }

  .cta {
    margin: 80px 16px 60px;
  }
}

@media (prefers-reduced-motion: reduce) {
  .btn,
  .feature {
    transition: none;
  }

  .caret {
    animation: none;
  }
}
</style>
