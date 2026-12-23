// A note's form, the shape client-light-state.md opens with: a signals
// script with functions, a native form whose submit calls an operation, a
// textarea that mirrors a signal, a true-or-false attribute and an
// attribute of text and an expression; the write's render answers with
// signals alone.
import { signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

export function render() {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Note</title></head>
<body>
<div id="note">
  <script type="kissly">
    sig noteId = "n1";
    sig body = "first";
    sig message = "";
    sig sending = false;
    function left() { return 20 - body.length; }
    async function save() {
      sending = true;
      try { await operation.save_note(null, { body }); }
      finally { sending = false; }
    }
  </script>
  <form id="note-form" data-k-h-submit="10">
    <textarea id="body" data-k-h-input="11" data-k-a-10=1 >first</textarea>
    <span id="left"><!--k:10-->15<!--/k--></span>
    <button id="save" data-k-a-11=1 >Save</button>
    <a id="view" data-k-a-12=1 href="/n/n1/view">View</a>
  </form>
  <p id="note-message" role="status"><!--k:11--><!--/k--></p>
</div>
</body>
</html>`
}

export function renderSave(ctx) {
  return [signals({ message: 'Saved: ' + ctx.prefetched.saved, body: '' })]
}

// Handlers as the build compiles them: plain ones and one that awaits,
// the window's events named on <body>, and an image that loads and one
// that fails before the first fill.
export function renderEvents() {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Events</title></head>
<body data-k-h-load="21" data-k-h-resize="20" data-k-h-hashchange="22">
<script type="kissly">sig seen = "";</script>
<img id="ok" alt="" src="data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==" data-k-h-load="23">
<img id="bad" alt="" src="data:image/gif;base64,AAAA" data-k-h-error="24">
<button id="plain" data-k-h-click="25">Plain</button>
<button id="later" data-k-h-click="26">Later</button>
<a id="stay" href="/board" data-k-h-click="27">Stay</a>
<p id="seen"><!--k:20--><!--/k--></p>
</body>
</html>`
}

// A `{{ }}` straight in a table's body and in a select, as a page has them
// when the element opens in one literal and the `{{ }}` is in another: the
// build marks them, and the parser moves the table's text out.
export function renderTable() {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Table</title></head>
<body>
<script type="kissly">sig seen = "";</script>
<table id="rows"><tbody><!--k:20-->first<!--/k--><tr><td>cell <!--k:20--><!--/k--></td></tr></tbody></table>
<select id="pick"><!--k:20-->second<!--/k--><option>one <!--k:20--><!--/k--></option></select>
<p id="fine"><!--k:20--><!--/k--></p>
</body>
</html>`
}
