// A live operation whose render is a whole document. Its head changes with
// the board's version: the title and a stylesheet's address.
import { esc } from '../../../../ts/src/types.ts'
import { html, js, signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

export function render(ctx) {
  const board = ctx.prefetched.board
  const lines = Array.from({ length: 60 }, (_, i) => `<p>line ${i}</p>`).join('')
  const cards = board.cards.map((card) => `<li id="card-${esc(card.id)}">${esc(card.text)}</li>`).join('')
  return [
    html(`<!DOCTYPE html>
<html>
<head>${engineElement}
<meta charset="utf-8">
<title>Board (${board.version})</title>
<link rel="stylesheet" href="/style-${board.version}.css">
</head>
<body data-version="${board.version}">
<script type="kissly">
  sig note = "";
  sig draft = "";
</script>
<h1 id="title" class="v${board.version}">Board ${board.version}</h1>
<details id="more"><summary>More</summary><p id="more-text">Hidden text ${board.version}</p></details>
<details id="more2" data-preserve-attr="open"><summary>More, kept</summary><p>Kept ${board.version}</p></details>
<input id="draft" data-k-h-input="0" value="" data-k-a-0=1 >
<input id="plain" value="">
<textarea id="memo"></textarea>
<div id="scroller" style="height:80px;overflow:auto">${lines}</div>
<ul id="cards">${cards}</ul>
<p id="count">${board.cards.length} cards</p>
<p id="note"><!--k:1--><!--/k--></p>
</body>
</html>`),
    js('window.__liveRuns = (window.__liveRuns || []).concat([v])', { v: board.version }),
  ]
}

export function renderAdd(ctx) {
  return [signals({ note: 'Added ' + ctx.prefetched.added })]
}
