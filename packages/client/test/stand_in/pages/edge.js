// The pages and answers of the edges the tenth review found (the browser
// test's sections L to P): markup whose names shadow the DOM's own, forms,
// answers no SDK would write, and streams that fail.
import { esc } from '../../../../ts/src/types.ts'
import { pagePushUnchecked } from '../../../../ts/src/items.ts'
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

// A page of small things, and answers no SDK would write (`pagePushUnchecked`: the
// stand-in sends them unchecked, as a server that is not the framework's
// could).
export function renderEdge(ctx, page) {
  page.html(`<!DOCTYPE html>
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
<section id="places"><ul id="list"><li id="l1">one</li></ul><p class="twin">a</p><p class="twin">b</p></section>
</body>
</html>`)
}
const edgeAnswers = {
  'plain-form': (page) => {
    page.html('<form id="ef" action="/edge-submitted"><button id="ef-go">go</button></form>')
  },
  'js-null': (page) => {
    pagePushUnchecked(page, 'js', 'null')
    pagePushUnchecked(page, 'signals', 'null')
    pagePushUnchecked(page, 'signals', '[1]')
    pagePushUnchecked(page, 'js', '{"values":{}}')
    page.set({ message: 'after them' })
  },
  'bad-signal': (page) => {
    pagePushUnchecked(page, 'signals', '{"message":{"a":1},"q":"good"}')
  },
  'set-q': (page) => {
    page.set({ q: 'good' })
  },
  'gen-id': (page) => {
    page.run('window.__jsIds = (window.__jsIds || []).concat([genId()])', {})
  },
  'click-in-step': (page) => {
    page.run('document.getElementById(id).click()', { id: 'eb' })
    page.set({ message: 'clicked' })
  },
  'drop-script': (page) => {
    page.html('<div id="box"><p id="extra-text">no script</p></div>')
  },
  'remove-then-target': (page) => {
    page.html('<div id="parent"></div>')
    page.html('<p id="child">new</p>')
  },
  'bring-then-target': (page) => {
    page.html('<div id="parent"><p id="child">old</p><p id="brought">first</p></div>')
    page.html('<p id="brought">second</p>')
  },
  // The pieces in the order written: each js piece records the message as
  // the page draws it and whether markup written after it is there yet.
  'order': (page) => {
    page.set({ message: 'one' })
    page.run(seenCode)
    page.html(laterMarkup)
    page.run(seenCode)
    page.set({ message: 'two' })
    page.run(seenCode)
  },
  'throw-middle': (page) => {
    page.set({ message: 'before' })
    page.run('throw new Error(why)', { why: 'planted' })
    page.set({ message: 'after' })
    page.html('<div id="parent"><p id="child">new</p></div>')
  },
  'not-compiled-middle': (page) => {
    page.set({ message: 'before' })
    page.run('notCompiled()')
    page.set({ message: 'after' })
  },
  // Placement and removal (protocol 23), each at its turn among the rest.
  'place-each': (page) => {
    page.html('<li id="l2">two</li>', { append: '#list' })
    page.run(listCode)
    page.html('<li id="l0">zero</li>', { prepend: '#list' })
    page.html('<p id="lb">before</p>', { before: '#list' })
    page.html('<p id="la">after</p>', { after: '#list' })
    page.remove('#l1')
    page.run(listCode)
  },
  'place-none': (page) => {
    page.set({ message: 'before' })
    page.html('<li>x</li>', { append: '#nothing' })
    page.set({ message: 'after' })
  },
  'place-two': (page) => {
    page.set({ message: 'before' })
    page.html('<b>x</b>', { after: '.twin' })
    page.set({ message: 'after' })
  },
  'remove-none': (page) => {
    page.set({ message: 'before' })
    page.remove('#gone')
    page.set({ message: 'after' })
  },
  'place-duplicate': (page) => {
    page.set({ message: 'before' })
    page.html('<div><p id="child">a second</p></div>', { append: '#places' })
    page.set({ message: 'after' })
  },
  'place-unread': (page) => {
    page.set({ message: 'before' })
    page.html('<b>x</b>', { append: 'ul >' })
    page.set({ message: 'after' })
  },
  'place-then-target': (page) => {
    page.html('<li id="l9">placed</li>', { append: '#list' })
    page.html('<li id="l9">replaced by id</li>')
  },
  // On the clobber page, whose live part a stream draws: rule 2.
  'place-live': (page) => {
    page.html('<span id="pl">x</span>', { append: '#live-part' })
    page.remove('#lqty')
    page.html('<p id="pl2">beside</p>', { after: '#named' })
    page.set({ message: 'went on' })
  },
  'rejects': (page) => {
    page.run('return Promise.reject(new Error(why))', { why: 'later' })
    page.set({ message: 'after the promise' })
  },
}
const listCode = 'window.__lists = (window.__lists || []).concat([[...document.getElementById("places").querySelectorAll("li, p")].map((e) => e.textContent)])'
const seenCode = 'window.__seen = (window.__seen || []).concat([[document.getElementById("e-message").textContent, document.getElementById("later") !== null]])'
const laterMarkup = '<div id="parent"><p id="child">old</p><p id="later">later</p></div>'
export const renderMade = (ctx, page) => {
  page.set({ message: 'made ' + ctx.prefetched.made })
}
export const renderEdgeAnswer = (ctx, page) => edgeAnswers[ctx.prefetched.which](page)

export const renderClobber = (ctx, page) => {
  page.html(clobberDocument(ctx, 'old', 'Clobber'))
}
export const renderClobberDocument = (ctx, page) => {
  page.html(clobberDocument(ctx, 'doc', 'Clobber doc'))
}
export const renderClobberSwap = (ctx, page) => {
  page.html(clobberForm(ctx.prefetched.clobber.form, 'new'))
  page.set({ message: 'swapped' })
}
export const renderClobberLive = (ctx, page) => {
  page.html(livePart(ctx.prefetched.shape, ctx.prefetched.clobber.qty))
}
export const renderClobberWrite = (ctx, page) => {
  page.html(`<span id="lqty">${ctx.prefetched.qty} (the write's)</span>`)
}
