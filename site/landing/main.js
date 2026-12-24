'use strict';

// Only the section most in view plays its animation, on a loop: it starts
// from the beginning when it becomes the active one and again each time it
// finishes, after a short pause on its last frame. Every other section
// stays reset (its still picture).

const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;

// A section whose animation is a CSS class on its root: adding the class
// plays it, removing it resets it.
function cssSection(rootId, cls) {
  const root = document.getElementById(rootId);
  return {
    start() { root.classList.remove(cls); void root.offsetWidth; root.classList.add(cls); },
    stop() { root.classList.remove(cls); },
  };
}

// Simulation draws its year cells once, then plays like the others.
(() => {
  const root = document.getElementById('kissly-simulation-minimal');
  root.querySelectorAll('.sm-year').forEach(year => {
    for (let i = 0; i < 20; i++) {
      const cell = document.createElement('i');
      cell.style.setProperty('--cell-delay', (i % 5 * 88 + Math.floor(i / 5) * 22) + 'ms');
      year.appendChild(cell);
    }
  });
})();

// Replay is driven by timers, and its operations can be clicked.
const replay = (() => {
  const root = document.getElementById('kissly-replay-inspectable');
  const blocks = Array.from(root.querySelectorAll('.ri-block'));
  const get = id => root.querySelector('#ri-' + id);
  const values = [['1', '8'], ['2', '7'], ['3', '5'], ['3', '2'], ['1', '2'], ['1', '1'], ['2', '6']];
  let timers = [];
  function select(i) {
    const isFailed = i === 3;
    blocks.forEach((e, j) => e.setAttribute('aria-pressed', String(i === j)));
    root.dataset.selected = isFailed ? 'failed' : 'normal';
    get('cursor').style.left = (i / 6 * 100) + '%';
    get('input').textContent = values[i][0];
    get('state').textContent = values[i][1];
    get('result').textContent = isFailed ? 'Failed' : 'Passed';
  }
  function reveal(i) {
    blocks[i].classList.remove('ri-waiting'); blocks[i].disabled = false; select(i);
  }
  function finish() {
    timers.forEach(clearTimeout); timers = [];
    blocks.forEach(e => { e.classList.remove('ri-waiting'); e.disabled = false; });
  }
  // Clicking an operation stops the loop here, so it stays on what was picked.
  const self = {
    held: false,
    start() {
      finish();
      blocks.forEach(e => { e.classList.add('ri-waiting'); e.disabled = true; });
      const steps = [[0, 0], [1, 360], [2, 720], [3, 1100], [4, 1490], [5, 1710], [6, 1930]];
      steps.forEach(([i, t]) => timers.push(setTimeout(() => reveal(i), t)));
      timers.push(setTimeout(() => select(1), 2520));
      timers.push(setTimeout(() => select(2), 3290));
      timers.push(setTimeout(() => select(3), 3870));
    },
    stop() { self.held = false; finish(); select(3); },
  };
  blocks.forEach((e, i) => e.addEventListener('click', () => { self.held = true; finish(); select(i); }));
  select(3);
  return self;
})();

// Each section with how long one play lasts, in ms (from its CSS or timers).
const sections = new Map([
  ['feature-agents', [cssSection('kissly-agent-feedback', 'af-playing'), 3750]],
  ['feature-replay', [replay, 3900]],
  ['feature-simulation', [cssSection('kissly-simulation-minimal', 'sm-animate'), 2250]],
  ['feature-assertions', [cssSection('kissly-assertions-minimal', 'as-playing'), 2400]],
  ['feature-fuzzing', [cssSection('kissly-fuzzing', 'extra-playing'), 1400]],
  ['feature-patrol', [cssSection('kissly-patrol-orchestrated', 'po-playing'), 1850]],
  ['feature-limits', [cssSection('kissly-fixed-limits', 'extra-playing'), 1100]],
  ['feature-languages', [cssSection('kissly-any-language-extended', 'al-playing'), 1750]],
  ['feature-fast', [cssSection('kissly-fast-comparison', 'fc-playing'), 1000]],
  ['feature-cli', [cssSection('kissly-cli-real', 'cr-playing'), 2450]],
]);
const HOLD = 2200; // pause on the last frame before playing again

if (!reduced) {
  const cells = Array.from(document.querySelectorAll('.feature-cell'));
  const header = document.querySelector('.header');
  let active = null;
  let pending = false;
  let loop = 0;

  function play(cell) {
    const [section, length] = sections.get(cell.id);
    section.start();
    loop = setTimeout(() => { if (!section.held) play(cell); }, length + HOLD);
  }

  // The active section is the one with the largest share of itself on
  // screen, as long as at least half of it (or half the screen) shows.
  function pick() {
    pending = false;
    const top = header.getBoundingClientRect().bottom; // the sticky bar covers what's above
    const vh = innerHeight - top;
    let best = null;
    let bestShare = 0.5;
    for (const cell of cells) {
      const r = cell.getBoundingClientRect();
      const seen = Math.min(r.bottom, innerHeight) - Math.max(r.top, top);
      const share = seen / Math.min(r.height, vh);
      if (share > bestShare) { best = cell; bestShare = share; }
    }
    if (best === active) return;
    clearTimeout(loop);
    if (active) sections.get(active.id)[0].stop();
    active = best;
    if (active) play(active);
  }
  function schedule() {
    if (!pending) { pending = true; requestAnimationFrame(pick); }
  }
  addEventListener('scroll', schedule, { passive: true });
  addEventListener('resize', schedule);
  schedule();
}
