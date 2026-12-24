// The pages and answers of the edges the tenth review found (the browser
// test's sections L to P): markup whose names shadow the DOM's own, forms,
// answers no SDK would write, and streams that fail.
import { esc } from '../../../../ts/src/types.ts'
import { html, signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

// The shop's signals script, to the character: the build keys a script's
// compiled code by its text.
const script = `<script type="kissly">
  sig message = "";
  sig resultsFor = "";
  sig q = "";
</script>`

// A form with a control named for each of `names`: every one of them
// shadows the form's own property of that name.
function clobberForm(names, value) {
  return `<form id="cf" action="/clobber-submitted" data-k-h-submit="20" data-k-a-20 class="">` +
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

export const renderClobber = (ctx) => clobberDocument(ctx, 'old', 'Clobber')
export const renderClobberDocument = (ctx) => [html(clobberDocument(ctx, 'doc', 'Clobber doc'))]
export const renderClobberSwap = (ctx) =>
  [html(clobberForm(ctx.prefetched.clobber.form, 'new')), signals({ message: 'swapped' })]
export const renderClobberLive = (ctx) => [html(livePart(ctx.prefetched.shape, ctx.prefetched.clobber.qty))]
export const renderClobberWrite = (ctx) => [html(`<span id="lqty">${ctx.prefetched.qty} (the write's)</span>`)]
