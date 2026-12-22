'use strict';

// Only the section most in view plays its animation. It starts from the
// beginning each time it becomes the active one; every other section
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
  blocks.forEach((e, i) => e.addEventListener('click', () => { finish(); select(i); }));
  select(3);
  return {
    start() {
      finish();
      blocks.forEach(e => { e.classList.add('ri-waiting'); e.disabled = true; });
      const steps = [[0, 0], [1, 360], [2, 720], [3, 1100], [4, 1490], [5, 1710], [6, 1930]];
      steps.forEach(([i, t]) => timers.push(setTimeout(() => reveal(i), t)));
      timers.push(setTimeout(() => select(1), 2520));
      timers.push(setTimeout(() => select(2), 3290));
      timers.push(setTimeout(() => select(3), 3870));
    },
    stop() { finish(); select(3); },
  };
})();

const sections = new Map([
  ['feature-agents', cssSection('kissly-agent-feedback', 'af-playing')],
  ['feature-replay', replay],
  ['feature-simulation', cssSection('kissly-simulation-minimal', 'sm-animate')],
  ['feature-assertions', cssSection('kissly-assertions-minimal', 'as-playing')],
  ['feature-fuzzing', cssSection('kissly-fuzzing', 'extra-playing')],
  ['feature-patrol', cssSection('kissly-patrol-orchestrated', 'po-playing')],
  ['feature-limits', cssSection('kissly-fixed-limits', 'extra-playing')],
  ['feature-languages', cssSection('kissly-any-language-extended', 'al-playing')],
  ['feature-fast', cssSection('kissly-fast-comparison', 'fc-playing')],
  ['feature-cli', cssSection('kissly-cli-real', 'cr-playing')],
]);

if (!reduced) {
  const cells = Array.from(document.querySelectorAll('.feature-cell'));
  let active = null;
  let pending = false;

  // The active section is the one with the largest share of itself on
  // screen, as long as at least half of it (or half the screen) shows.
  function pick() {
    pending = false;
    const vh = innerHeight;
    let best = null;
    let bestShare = 0.5;
    for (const cell of cells) {
      const r = cell.getBoundingClientRect();
      const seen = Math.min(r.bottom, vh) - Math.max(r.top, 0);
      const share = seen / Math.min(r.height, vh);
      if (share > bestShare) { best = cell; bestShare = share; }
    }
    if (best === active) return;
    if (active) sections.get(active.id).stop();
    active = best;
    if (active) sections.get(active.id).start();
  }
  function schedule() {
    if (!pending) { pending = true; requestAnimationFrame(pick); }
  }
  addEventListener('scroll', schedule, { passive: true });
  addEventListener('resize', schedule);
  schedule();
}
