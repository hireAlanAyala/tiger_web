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
    <textarea id="body" data-k-h-input="11" data-k-a-10>first</textarea>
    <span id="left"><!--k:10-->15<!--/k--></span>
    <button id="save" data-k-a-11>Save</button>
    <a id="view" data-k-a-12 href="/n/n1/view">View</a>
  </form>
  <p id="note-message" role="status"><!--k:11--><!--/k--></p>
</div>
</body>
</html>`
}

export function renderSave(ctx) {
  return [signals({ message: 'Saved: ' + ctx.prefetched.saved, body: '' })]
}
