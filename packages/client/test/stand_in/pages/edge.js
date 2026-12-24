// The pages and answers of the edges the tenth review found (the browser
// test's sections L to P): markup whose names shadow the DOM's own, forms,
// answers no SDK would write, and streams that fail.
import { esc } from '../../../../ts/src/types.ts'
import { html, js, signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

// The shop's signals script, as the build leaves it in a page.
const script = `<script type=application/json data-k-s=3>[]</script>`

// A form with a control named for each of `names`: every one of them
// shadows the form's own property of that name.
function clobberForm(names, value) {
  return `<form id="cf" action="/clobber-submitted" data-k-h-submit="30" data-k-a-20=1 class="">` +
    names.map((name) => `<input type="hidden" name="${esc(name)}" value="x">`).join('') +
    `<span id="cf-v">${value}</span><button id="cf-go">go</button></form>`
}

// The live part: a stream's element that is a form holding a control named
// `id`, or an element that holds such a form.
function livePart(shape, qty) {
  const inside = `<input type="hidden" name="id" value="7"><span id="lqty">${qty}</span>`
  return shape === 'form' ? `<form id="live-part">${inside}</form>` :
    `<div id="live-part"><form id="lf">${inside}</form></div>`
}

function clobberDocument(ctx, value, title) {
  const { clobber, shape, root } = ctx.prefetched
  return `<!DOCTYPE html>
<html${root === '' ? '' : ` id="${esc(root)}"`}>
<head>${engineElement}<meta charset="utf-8"><title>${title}</title></head>
<body>
${script}
<div id="named">${clobber.document.map((name) => `<img name="${esc(name)}" alt="">`).join('')}</div>
${clobberForm(clobber.form, value)}
<p id="c-message"><!--k:3--><!--/k--></p>
${livePart(shape, clobber.qty)}
</body>
</html>`
}

// A page of small things, and answers no SDK would write (`raw`: the
// stand-in sends them unchecked, as a server that is not the framework's
// could).
export function renderEdge(ctx) {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Edge</title></head>
<body>
${script}
<div id="box"><script type=application/json data-k-s=7>[]</script><p id="extra-text"><!--k:31--><!--/k--></p></div>
<form id="ef" action="/edge-submitted" data-k-h-submit="30"><button id="ef-go">go</button></form>
<button id="eb" data-k-h-click="31">b</button>
<button id="make" data-k-h-click="32">make</button>
<p id="e-message"><!--k:3--><!--/k--></p>
<p id="e-q"><!--k:33--><!--/k--></p>
${ctx.prefetched.assign ? '<p id="assign"><!--k:30--><!--/k--></p>' : ''}
<div id="parent"><p id="child">old</p></div>
</body>
</html>`
}
const raw = (kind, text) => ({ kind, text, raw: true })
const edgeAnswers = {
  'plain-form': () => [html('<form id="ef" action="/edge-submitted"><button id="ef-go">go</button></form>')],
  'js-null': () => [raw('js', 'null'), raw('signals', 'null'), raw('signals', '[1]'), raw('js', '{"values":{}}'), signals({ message: 'after them' })],
  'bad-signal': () => [raw('signals', '{"message":{"a":1},"q":"good"}')],
  'set-q': () => [signals({ q: 'good' })],
  'gen-id': () => [js('window.__jsIds = (window.__jsIds || []).concat([genId()])', {})],
  'click-in-step': () => [js('document.getElementById(id).click()', { id: 'eb' }), signals({ message: 'clicked' })],
  'drop-script': () => [html('<div id="box"><p id="extra-text">no script</p></div>')],
  'remove-then-target': () => [html('<div id="parent"></div>'), html('<p id="child">new</p>')],
  'bring-then-target': () => [html('<div id="parent"><p id="child">old</p><p id="brought">first</p></div>'), html('<p id="brought">second</p>')],
  // The pieces in the order written: each js piece records the message as
  // the page draws it and whether markup written after it is there yet.
  'order': () => [signals({ message: 'one' }), js(seenCode), html(laterMarkup), js(seenCode),
    signals({ message: 'two' }), js(seenCode)],
  'throw-middle': () => [signals({ message: 'before' }), js('throw new Error(why)', { why: 'planted' }),
    signals({ message: 'after' }), html('<div id="parent"><p id="child">new</p></div>')],
  'not-compiled-middle': () => [signals({ message: 'before' }), js('notCompiled()'), signals({ message: 'after' })],
  'rejects': () => [js('return Promise.reject(new Error(why))', { why: 'later' }), signals({ message: 'after the promise' })],
}
const seenCode = 'window.__seen = (window.__seen || []).concat([[document.getElementById("e-message").textContent, document.getElementById("later") !== null]])'
const laterMarkup = '<div id="parent"><p id="child">old</p><p id="later">later</p></div>'
export const renderMade = (ctx) => [signals({ message: 'made ' + ctx.prefetched.made })]
export const renderEdgeAnswer = (ctx) => edgeAnswers[ctx.prefetched.which]()

export const renderClobber = (ctx) => clobberDocument(ctx, 'old', 'Clobber')
export const renderClobberDocument = (ctx) => [html(clobberDocument(ctx, 'doc', 'Clobber doc'))]
export const renderClobberSwap = (ctx) =>
  [html(clobberForm(ctx.prefetched.clobber.form, 'new')), signals({ message: 'swapped' })]
export const renderClobberLive = (ctx) => [html(livePart(ctx.prefetched.shape, ctx.prefetched.clobber.qty))]
export const renderClobberWrite = (ctx) => [html(`<span id="lqty">${ctx.prefetched.qty} (the write's)</span>`)]
