// The order within an answer, in a document and in an event: page.html(A),
// page.run(B), page.html(C), page.sig(D), and the edges of the wire.
import { pagePushUnchecked } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

const orderCode = 'window.__order = (window.__order || []).concat([[document.getElementById("c") ? document.getElementById("c").textContent : null, kissly.debug.value("d")]])'
const edgeCode = 'window.__edge = (window.__edge || []).concat([s])'

export function render(ctx, page) {
  const { shape, n } = ctx.prefetched
  if (shape === 'split') {
    page.html(`<!DOCTYPE html><html><head>${engineElement}<meta charset="utf-8"><title>Items</title></head><body><div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`)
    page.run(orderCode, {})
    page.html(`<div id="c">C${n}</div></body></html>`)
    page.sig({ d: 'after' + n })
    return
  }
  if (shape === 'edges') {
    page.html(`<b id="x1">1-${n}</b>`)
    page.html(`<b id="x2">2-${n}</b>`)
    page.html('')
    page.html(`<p id="x3">t${n}</p>\n`)
    page.html(`<textarea id="x4">a${n}\r\nb\rc</textarea>`)
    page.run(edgeCode, { s: ctx.prefetched.hostile })
    // Another SDK's JSON, with the two line separators written raw.
    pagePushUnchecked(page, 'js', JSON.stringify({ code: edgeCode, values: { s: 'raw\u2028and\u2029' } }))
    page.html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`)
    page.sig({ d: 'edge' + n })
    return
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
    page.html(`<div id="c"><p id="inner"><script type=application/json data-k-s=5>["n1","x"]</script></p></div>`)
    page.html(`<p id="inner"><script type=application/json data-k-s=5>["n2","y"]</script>inner${n}</p>`)
    page.sig({ d: 'replaced' + n })
    return
  }
  if (Object.hasOwn(refused, shape)) {
    page.html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>CHANGED</span></div>`)
    page.html(refused[shape])
    page.sig({ d: 'no' })
    return
  }
  page.html(`<div id="a"><script type=application/json data-k-s=1>[]</script><span>A${n}</span></div>`)
  page.run(orderCode, {})
  page.html(`<div id="c">C${n}</div>`)
  page.sig({ d: 'after' + n })
}
