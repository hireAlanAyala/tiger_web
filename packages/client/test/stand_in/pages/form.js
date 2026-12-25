// A note's form, the shape client-light-state.md opens with: a signals
// script with functions, a native form whose submit calls an action, a
// textarea that mirrors a signal, a true-or-false attribute and an
// attribute of text and an expression; the write's render answers with
// signals alone.
import { engineElement } from './head.js'

export function render(_ctx, page) {
  page.html(`<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Note</title></head>
<body>
<div id="note">
  <script type=application/json data-k-s=5>["n1","first"]</script>
  <form id="note-form" data-k-h-submit="10">
    <textarea id="body" data-k-h-input="11" data-k-a-10=1 >first</textarea>
    <span id="left"><!--k:10-->15<!--/k--></span>
    <button id="save" data-k-a-11=1 >Save</button>
    <a id="view" data-k-a-12=1 href="/n/n1/view">View</a>
  </form>
  <p id="note-message" role="status"><!--k:11--><!--/k--></p>
</div>
</body>
</html>`)
}

export function renderSave(ctx, page) {
  page.sig({ message: 'Saved: ' + ctx.prefetched.saved, body: '' })
}

// Handlers as the build compiles them: plain ones and one that awaits,
// the window's events named on <body>, and an image that loads and one
// that fails before the first fill.
export function renderEvents(_ctx, page) {
  page.html(`<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Events</title></head>
<body data-k-h-load="21" data-k-h-resize="20" data-k-h-hashchange="22">
<script type=application/json data-k-s=4>[]</script>
<img id="ok" alt="" src="data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==" data-k-h-load="23">
<img id="bad" alt="" src="data:image/gif;base64,AAAA" data-k-h-error="24">
<button id="plain" data-k-h-click="25">Plain</button>
<button id="later" data-k-h-click="26">Later</button>
<a id="stay" href="/board" data-k-h-click="27">Stay</a>
<p id="seen"><!--k:20--><!--/k--></p>
</body>
</html>`)
}

// Events that reach an element before the engine has seen it: a frame
// fires its load as it is inserted, in the same task, whoever inserts it
// (the parser, a handler's own code, an answer's swap), and a control
// focused at once fires its focus there too. A handler copies the frame
// and the field into the page and focuses the copy; an answer brings
// another frame and an image. Each handler says its event and element.
export function renderArrivals(_ctx, page) {
  page.html(`<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Arrivals</title></head>
<body>
<script type=application/json data-k-s=4>[]</script>
<iframe id="frame" title="frame" data-k-h-load="40"></iframe>
<input id="field" data-k-h-focus="41">
<button id="copy" data-k-h-click="42">Copy</button>
<button id="bring" data-k-h-click="43">Bring</button>
<div id="place"></div>
<p id="seen"><!--k:20--><!--/k--></p>
</body>
</html>`)
}

export function renderArrivalsBring(_ctx, page) {
  const ok = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=='
  page.html(`<div id="place"><iframe id="frame-brought" title="brought" data-k-h-load="40"></iframe>` +
    `<img id="image-brought" alt="" src="${ok}" data-k-h-load="44"></div>`)
}

// Markers where the build did not write them, as markup that is not the
// build's would carry them (a server value sent unencoded, a page of
// another program): a handler's on another element or for another event
// than its entry's, a bound attribute's on another element, a text's
// marker of an attribute's part, two markers for one attribute. And the
// build's own, which run: the image's handler 24 is `error` on an <img>.
// The part (`?part=1`) is an answer whose markers the browser drops.
export function renderMarkers(ctx, page) {
  const bad = 'data:image/gif;base64,AAAA'
  const ok = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw=='
  if (ctx.prefetched.part === '1') {
    page.html(`<div id="part"><caption data-k-h-click="25">dropped</caption>` +
      `<template><p><!--k:20--><!--/k--></p><b data-k-a-11=1 >x</b></template>` +
      `<button id="part-ok" data-k-h-click="25">kept</button></div>`)
    return
  }
  page.html(`<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Markers</title></head>
<body>
<script type=application/json data-k-s=4>[]</script>
<img id="own" alt="" src="${bad}" data-k-h-error="24">
<img id="other-handler" alt="" src="${bad}" data-k-h-error="25" data-id="victim-42">
<img id="other-event" alt="" src="${ok}" data-k-h-load="24">
<button id="other-element" data-k-h-click="27">27 is an a's</button>
<input id="other-attribute" title="as written" data-k-a-16=1 >
<p id="own-attribute" title="as written" data-k-a-16=1 >bound</p>
<p id="part-as-text"><!--k:21-->as written<!--/k--></p>
<a id="twice-two" href="/as-written" data-k-a-12=1 data-k-a-15=1 >two markers</a>
<p id="seen"><!--k:20--><!--/k--></p>
<div id="part"></div>
</body>
</html>`)
}

// A `{{ }}` straight in a table's body and in a select, as a page has them
// when the element opens in one literal and the `{{ }}` is in another: the
// build marks them, and the parser moves the table's text out.
export function renderTable(_ctx, page) {
  page.html(`<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Table</title></head>
<body>
<script type=application/json data-k-s=4>[]</script>
<table id="rows"><tbody><!--k:20-->first<!--/k--><tr><td>cell <!--k:20--><!--/k--></td></tr></tbody></table>
<select id="pick"><!--k:20-->second<!--/k--><option>one <!--k:20--><!--/k--></option></select>
<p id="fine"><!--k:20--><!--/k--></p>
</body>
</html>`)
}
