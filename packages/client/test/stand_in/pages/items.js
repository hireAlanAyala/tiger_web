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
      html(`<!DOCTYPE html><html><head>${engineElement}<meta charset="utf-8"><title>Items</title></head><body><div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`),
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
      html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`),
      signals({ d: 'edge' + n }),
    ]
  }
  // Answers whose signals scripts cannot stand with the page's: each brings
  // markup that could be applied before the item that cannot, and a signal.
  const refused = {
    'script-twice': `<div id="c"><script type=application/json data-k-s=1>[]</script>twice</div>`,
    'name-twice': `<div id="c"><script type=application/json data-k-s=6>[]</script>name</div>`,
    'unknown': `<div id="c"><script type=application/json data-k-s=99>[]</script>unknown</div>`,
    'count': `<div id="c"><script type=application/json data-k-s=5>["n1"]</script>count</div>`,
    'not-json': `<div id="c"><script type=application/json data-k-s=5>["n1",first]</script>json</div>`,
    'not-a-value': `<div id="c"><script type=application/json data-k-s=5>["n1",{"a":1}]</script>value</div>`,
    // One answer whose later item replaces what its earlier item brought:
    // the script is there once when all of it is in place, so it applies.
    'replaced-in-answer': null,
  }
  if (shape === 'replaced-in-answer') {
    return [
      html(`<div id="c"><p id="inner"><script type=application/json data-k-s=5>["n1","x"]</script></p></div>`),
      html(`<p id="inner"><script type=application/json data-k-s=5>["n2","y"]</script>inner${n}</p>`),
      signals({ d: 'replaced' + n }),
    ]
  }
  if (Object.hasOwn(refused, shape)) {
    return [
      html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>CHANGED</span></div>`),
      html(refused[shape]),
      signals({ d: 'no' }),
    ]
  }
  return [
    html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`),
    js(orderCode, {}),
    html(`<div id="c">C${n}</div>`),
    signals({ d: 'after' + n }),
  ]
}
