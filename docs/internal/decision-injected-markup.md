# Decision: injected markup is stopped at the door, not made safe after

Owner, 2026-12-24, of the position below: "Mark this as our position".
Before it: "The hole we have is this something we have to go crazy
solving? What would other framework say?"

## The position

Markup an attacker gets onto a page is a lost page, in every framework.
The fix is that it does not get there: **what a render interpolates is
escaped by default.** That one piece of work closes this hole and the
others with it. We do not try to prove a page safe against markup
already placed on it.

So:

- **Escaping by default is the fix.** It is deferred past the alpha
  (`docs/plans/todo.md`, "Escaping in a render: after the alpha"). The
  alpha escapes nothing, and says so in its guide. No page is in
  production, so the gap costs nothing (owner: "No pages are in prod so
  there's no risk").
- **The engine refuses its own markers in markup the build did not
  write.** Small hardening, built with the escaping work, not before
  it. Nothing depends on it.
- **Nothing else.** No sanitiser, no sandbox, no second policy layer.

## The hole, as it is

The page's policy (`script-src 'self'`, no `eval`) stops an injected
`<script>` and an injected inline handler: the engine never evaluates
code out of markup that arrives, because the build compiles every
handler and binding ahead. Signals are values and are never evaluated.

What is left: the engine runs a compiled handler for any element that
carries the build's marker for it (`data-k-h-click="N"`), with that
element as `this`. Injected markup cannot write code, but it can run a
real handler, and so a real `action` call, with data the attacker
chose. Researchers call this a script gadget.

And what no engine can close: injected markup can show a false form,
point a real form elsewhere, or take over an id the engine places
markup by. Only escaping stops those.

## What other frameworks say

The same thing.

- React, Svelte, Vue: escaped by default; the unsafe door
  (`dangerouslySetInnerHTML`, `{@html}`, `v-html`) is the developer's
  to answer for.
- htmx: injected `hx-post` fires real requests. Its answer is to escape
  user content, with one attribute (`hx-disable`) to fence an area of
  untrusted markup.
- Stimulus, Alpine, Angular: injected `data-action`, `x-on` or template
  syntax runs code. Script gadgets were found in nearly every popular
  framework, with or without a content security policy (Lekies et al.,
  2017).
- Datastar: its attributes hold code that is evaluated as it arrives,
  and the page must allow `eval` for it. One reason it is being
  replaced.

Our place among them is ordinary, and a little better: no code is read
out of arriving markup.
