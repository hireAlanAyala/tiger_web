// The order within an answer, in a document and in an event: [html(A),
// js(B), html(C), signals(D)], and the edges of the wire.
import { html, js, signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

const orderCode = 'window.__order = (window.__order || []).concat([[document.getElementById("c") ? document.getElementById("c").textContent : null, kissly.debug.value("d")]])'
const edgeCode = 'window.__edge = (window.__edge || []).concat([s])'

export function render(ctx) {
  const { shape, n } = ctx.prefetched
  if (shape === 'split') {
    return [
      html(`<!DOCTYPE html><html><head>${engineElement}<meta charset="utf-8"><title>Items</title></head><body><div id="a"><script type="kissly">sig d = "before";</script><span>A${n}</span></div>`),
      js(orderCode, {}),
      html(`<div id="c">C${n}</div></body></html>`),
      signals({ d: 'after' + n }),
    ]
  }
  if (shape === 'edges') {
    return [
      html(`<b id="x1">1-${n}</b>`),
      html(`<b id="x2">2-${n}</b>`),
      html(''),
      html(`<p id="x3">t${n}</p>\n`),
      html(`<textarea id="x4">a${n}\r\nb\rc</textarea>`),
      js(edgeCode, { s: ctx.prefetched.hostile }),
      // Another SDK's JSON, with the two line separators written raw.
      { raw: true, kind: 'js', text: JSON.stringify({ code: edgeCode, values: { s: 'raw\u2028and\u2029' } }) },
      html(`<div id="a"><script type="kissly">sig d = "before";</script><span>A${n}</span></div>`),
      signals({ d: 'edge' + n }),
    ]
  }
  return [
    html(`<div id="a"><script type="kissly">sig d = "before";</script><span>A${n}</span></div>`),
    js(orderCode, {}),
    html(`<div id="c">C${n}</div>`),
    signals({ d: 'after' + n }),
  ]
}
