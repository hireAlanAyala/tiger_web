// A page with its own place for the failure notice, and the pages of
// 1,020 elements the timings are taken on.
import { html } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

export function render() {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Own failure place</title></head>
<body>
<header id="top">Top</header>
<div id="kissly-failure" class="mine"></div>
<main id="main"><p id="para">Body</p></main>
</body>
</html>`
}

// 255 rows of four elements.
function grid(n) {
  let rows = ''
  for (let i = 0; i < 255; i++) rows += `<div class="row" id="r-${i}"><span>${i}</span><b>${(i * 7 + n) % 97}</b><i><!--k:2-->0<!--/k--></i></div>`
  return `<div id="grid" data-n="${n}">${rows}</div>`
}

export function renderBig() {
  return `<!DOCTYPE html><html><head>${engineElement}<meta charset="utf-8"><title>Big</title></head><body>
<script type=application/json data-k-s=2>[]</script>
${grid(0)}
</body></html>`
}

export function renderGrid(ctx) {
  return [html(grid(ctx.prefetched.n))]
}

export function renderLiveBig(ctx) {
  return [html(`<!DOCTYPE html><html><head>${engineElement}<meta charset="utf-8"><title>Live big</title></head><body>
<script type=application/json data-k-s=2>[]</script>
<input id="typed" value="">
${grid(ctx.prefetched.big.version)}
</body></html>`)]
}
