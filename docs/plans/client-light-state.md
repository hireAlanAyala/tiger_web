# The client's light state: `sig`, `{{ }}`, `operation`, and the server's pages

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** A live page's event of one line now holds
65,041 bytes of page.

The browser side of the framework: the state a page holds in the
browser, how a developer writes it, how the server's answers change
it, and how the browser sends. Ruled by the owner on 2026-12-22 ("Lets
try this I like it", "Yes tree sitter", "Yes to all") and by his later
rulings below. Not built in the framework; four throwaway experiments
built parts of it outside the repository. How it was reached, the
experiments and the advisers' rounds are in
`client-light-state-history.md`; the invariant and the parked write
reference are in `draft_client-engine.md`. It follows
`docs/internal/decision-teapot.md`.

Where a rule rests only on the advisers' agreement and the owner has
not ruled on it, it says "advisers agree; not ruled".

## The owner's rulings

All of 2026-12-22 unless dated.

- The server owns everything; client state is ephemeral.
- "it's ok if the client runtime can't have the same guarantees that
  the server provides. Also we don't have to provide every
  correctness guarantee. Only where possible and idomatic to our
  current philosophy and tools".
- "basically no new extra client syntax. Just a light signal api. We
  try to help with the hard part of reactive signals and sse. But
  leave most client side foot guns" unanswered.
- `sig` and `{{ }}` are the syntax ("How about instead of let and
  const we say signal or sig", 2026-12-08). No derived signals.
- Sending: "a global object called Operation that has methods inside
  of it named after every operation in the server, and we invoke it
  like a local function, but underneath the hood it actually makes an
  API call."
- A call is a dispatcher, not a function with a value: "we don't need
  to rely on save note to give us a value it's more of a dispatcher.
  The operation will sse something back into the client. A new signal
  or new ui". Its promise resolves, with no value, once the answer is
  on the page ("Yes").
- When the server cannot reply: "The page will have its own
  programmable client side failure features. Can be a page or toast
  up to the user. Only when the server cannot reply."
- No gate and no queue on calls: "we let that be business logic and
  we default to the ordering design where the client writes clues to
  the order of dispatch so the server knows what the client intended".
- A render's answer comes by separate methods: "We would use
  something closer to datastar. A server method for sending the html
  and a server method for sending the js separately". And "the server
  can also use any js to the client to be ran immediately".
- The server changes a signal only by `signals({...})` ("Yes this
  seems fine"), below; since 2026-12-24 written `page.sig({...})`.
- The engine does no navigation. Whether a read changes the address
  bar and what the back button does: "Maybe this is business logic?"
  Whether the query string is part of a page's identity: "same".
- Every language: "Whatever we do needs to work for all future
  languages".
- Pages are strings in the handler's own language: "I'm leaning
  strings. With ai writing most code syntax ide missing features on
  strings are not a big deal and all languages gave them" (have them).
- Handlers keep the native spelling: "Yes keep on click".
- Large data: "Outside store. Client sends them. There's an unpack
  primitive on the server."
- State per row: "Is there an easy way to do this with the primitive
  we decided on already or should we say at that point you must reach
  out to a server operation with a resource id." Both, below.
- The swap is Datastar's, copied: "We should make as little changes
  as possible to what we copy. For now".
- The page's JavaScript is read by tree-sitter in the framework's Zig
  tool.
- JavaScript is assumed on.
- Ruled with the teapot check: the promise means what the teapot's 200
  means (below), and text typed while a save is in flight is the
  developer's.
- A render writes its answer on `page` (2026-12-24, recorded in
  `docs/internal/decision-render-writes-to-page.md`): "We want a lot
  of flexibility but we don't want to sacrifice order." One render
  may send any number of pieces; "the order you write them in is the
  order they stay in." Of the returned list: "The array with called
  functions inside is just not a pattern seen often, it's confusing."
  "I think page has the best benefit if the methods push to a list
  that is kept in order. And gets rid of the array weirdness." "We
  don't care for many ways to do something as long as there is a
  clear primitive that is powerful." Placement: "We can probably
  assume if users want control over placement relative to html the
  html will be marked somehow before hand with ids classes and such";
  the target is written in query selector syntax.

## What a developer writes in the browser

A note's page, rendered by a read operation in TypeScript. `value` is the encoder for a script; markup is not
escaped in the alpha (`docs/plans/todo.md`, "Escaping in a render:
after the alpha").

```ts
// [render] .get_note
export function render(ctx: RenderContext): string {
  const note = ctx.prefetched.note;
  return `<div id="note">
  <script type="kissly">
    sig noteId = ${value(note.id)};
    sig body = ${value(note.body)};
    sig message = "";
    sig sending = false;
    function left() { return 500 - body.length; }
    async function save() {
      sending = true;
      try { await operation.save_note(noteId, { body }); }
      finally { sending = false; }
    }
  </script>
  <form onsubmit="save()">
    <textarea oninput="body = this.value">{{body}}</textarea>
    <span>{{left()}}</span>
    <button disabled="{{sending || body.length === 0}}">Save</button>
  </form>
  <p id="note-message" role="status">{{message}}</p>
</div>`;
}
```

"Saved" is not written in the browser. The write's render sends it:

```ts
// [render] .save_note
export function render(ctx: RenderContext, page: Page) {
  switch (ctx.status) {
    case "ok": page.sig({ message: "Saved" }); return;
    case "too_long": page.sig({ message: "Too long" }); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
```

- **`sig name = value;`** beside `let` and `const`, which keep their
  meaning. A primitive: a boolean, a number, a string. Its first value
  is a literal or the server's value through the encoder for a script.
- **Read and assigned by its name**, in the script and in native
  `on<event>` handlers.
- **A handler is the function the browser would have made of it.** It
  is an async function only when its own code uses `await` (not a
  function written inside it). A plain handler's `return false` stops
  the event's default, as it does natively; in a handler that awaits
  it would return a promise and stop nothing, so the build refuses it
  and says to call `event.preventDefault()` before the first `await`.
  What a handler throws, at once or after an `await`, is reported the
  same way.
- **On `<body>`, the window's events are the window's**, as natively:
  `onload`, `onresize`, `onhashchange`, `onpopstate` and the rest of
  HTML's set for the body element are listened for on the window, and
  `this` in them is the window. Which events those are is asked of
  the browser when the engine loads (the body element's `on<event>`
  properties that set the window's handler), not kept as a list. The
  handler is given the event
  (`window.onerror`'s five arguments are not), and `beforeunload`
  asks to stay by `event.preventDefault()`.
- **An image's or a frame's `onload` and `onerror` always run.** One
  that fires before the page's first fill, when no handler can run
  yet, or inside an answer's step (a frame fires its load as the swap
  inserts it), is kept and run right after the fill or the step (at
  most 256 are kept); the event is by then past its dispatch, so
  `event.currentTarget` is null and `this` is the element. Every
  other event before the first fill runs nothing: the page is hidden
  until then.
- **No event reaches an element before its handler is wired.** An
  element is wired when the engine sees it, which can be after its
  first event: a frame fires its load inside its own insertion, a
  control focused at once fires its focus in the same task. So the
  engine also listens on the document in the capture phase, from
  before the page has a body, for every event a handler of the build
  names, and wires an element on the event's way that is not yet
  wired; its listener then runs where the browser's would.
- **`{{expr}}`** in text and in an attribute's value, worked out again
  whenever a signal it reads changes. `this` in it is the element the
  expression is on (for text, the element that holds it), as in a
  handler. For a formula used more than once, an ordinary function.
- **`operation.<name>(id, data)`**: lowercase, generated from the
  server's operations a browser may call, shaped as the server's own.
  It dispatches. Its promise resolves, with no value, when an answer
  has been applied to the page, whatever the answer says: the
  framework's failure page is an answer. It rejects only when no
  answer came; nothing is sent again. There is no status in the
  browser to branch on.
- **`genId()`**: a new id for a record the page is about to create, in
  the shape a route takes one (`operation.add_item(genId(), { name })`).
- **What follows from an outcome is the render's to send.** After
  `await` goes only what is true of any answer, such as a button
  enabled again.
- **A native `<form>`** is kept for Enter, autofill, password managers
  and the browser's validation; the engine stops the browser's own
  submit.
- **Everything else is the developer's JavaScript**, as written. Not
  ours: drag and drop, touch, charts, widgets.

## What a render writes

A render is given `page`, its second parameter, and returns nothing.
Each call on `page` pushes one piece onto one ordered list, and the
browser applies the list in the order written
(`docs/internal/decision-render-writes-to-page.md`):

- `page.html(markup)`: markup put in place by its elements' ids,
  through the copied swap; a whole document is `page.html(document)`;
- `page.html(markup, { append | prepend | before | after: selector })`:
  new markup placed beside the one element the selector names, and
  `page.remove(selector)`: that element removed (the owner's ruling on
  placement, above; the option's form and the names are chosen, the
  owner's to change);
- `page.run(code, values)`: JavaScript the browser runs when its turn
  in the answer comes;
- `page.sig({ name: value, ... })`: new values for signals.

The list is made fresh for each CALL and sealed when the render
returns: a later call throws. A render that writes nothing, or returns
a value, fails its request. The names `html`, `run` and `sig` are
chosen, the owner's to change (`sig` was `set` until the owner
preferred it, 2026-12-24). Because each method's argument is the
text to read, the build need not take every string of a handler file
for a page. (Before 2026-12-24 a render returned a string or a list of
`html(...)`, `js(...)` and `signals(...)`.)

A write that adds a message to a list and scrolls to it:

```ts
// [render] .post_message
export function render(ctx: RenderContext, page: Page) {
  switch (ctx.status) {
    case "ok": {
      const rows = ctx.prefetched.messages
        .map((m) => `<li id="message-${m.id}">${m.body}</li>`)
        .join("");
      page.html(`<ul id="messages">${rows}</ul>`);
      page.run("document.getElementById(id).scrollIntoView()",
        { id: `message-${ctx.id}` });
      page.sig({ draft: "" });
      return;
    }
  }
  throw new Error("unreachable: " + ctx.status);
}
```

The code of `page.run` is text fixed in the source, read and compiled by
the build as a handler's is: under the policy the browser runs nothing
else. So a server value never goes into the code; it goes beside it,
in `values`, whose keys are bare names in the code.

## How the server changes a signal

- `sig x = ...` sets the value once: when the signal first appears,
  again after it went and came back, or in a new document.
- After that, a page that arrives never changes it. The server changes
  it only by `page.sig({ x: ... })` in a render.
- The browser assigns it whenever it likes, with no trip to the
  server: that is what it is for.
- A read's render may not send a signal that the browser's code
  assigns (refused by the build): a live page's re-render would undo
  what the person did. A write's render may (`page.sig({ body: "" })`
  from the status that saved).

What this gives up: a value that both the person and the server move
(a wizard's step an approver moves) is written by hand, in about four
lines, where it is needed. A `sig` marked to follow the server can be
added later without changing what today's code means.

## Staying in the browser

A signal changes with no trip to the server, and the page redraws from
it at once. For a thing that should feel instant: change the signal
first, dispatch second, and do not send that value back from the
write's own render (two fast presses would show the first answer's
number for a moment).

The engine does no navigation of its own. A link is the browser's: a
new document, every signal anew. A read by `operation` puts its answer
in place and touches no address. A developer who wants the address to
follow writes `history.pushState` in their own code.

## State per row of a list

"Which one row" (the open one, the selected one, the one being edited)
is one signal on the list holding a row's id, and the row carries its
id as data from the server:

```ts
return `<ul id="orders">
  <script type="kissly">sig open = "";</script>
  ${orders.map((o) => `<li id="order-${o.id}" data-id="${o.id}">
    <button onclick="open = this.closest('li').dataset.id">Details</button>
    <div hidden="{{open !== this.closest('li').dataset.id}}">...</div>
  </li>`).join("")}
</ul>`;
```

State of each row apart is a native control's own (kept across a swap
by the element's id) or the server's: an operation called with the
row's id.

## Signals by name

A signal is known by the build in the file that declares it. In the
browser a page has one set of signals by name. A second declaration
of a name on one page is refused at load in development. No element
needs an id for it, and nesting means nothing. A signal lives while a
script that declares it is on the page; one that returns starts anew
from its `sig`.

## The first load

- The page carries everything at once, and its markup is rendered on
  the server: the document is the render's `page.html(document)`, the
  page the browser loads and shows. Its `page.sig` and `page.run`
  pieces are inert data in the document's answer script, which the
  engine applies once it has read the page, in their written order,
  after all the markup (all of a document's markup is in place before
  any code of the page runs). Settled 2026-12-24 this way, which keeps
  server-side rendering, over sending the pieces in order after an
  empty document (`docs/internal/decision-render-writes-to-page.md`,
  "The first load").
- The engine's file is loaded by a script element the build writes
  into the head; the developer writes none. Its address holds
  the digest of its bytes. It runs before the body is read, hides the
  page until the first fill, and shows an error if that fails.
- The browser fills every `{{ }}`; the server never runs the page's
  JavaScript.
- A true-or-false attribute is present or absent, by HTML's own list,
  which the build holds: it says so in the attribute's entry of the
  table (`b`), and the engine keeps no list.
- A `{{ }}` in text where a browser keeps no text (straight in a
  table, a table's body or row, a select, the head) is refused by the
  build when the element and the `{{ }}` are in one literal. When the
  element opens in another literal only the document knows, and in
  development the engine reports the `{{ }}` and the element.
- For `value="{{s}}"`, `checked="{{s}}"` and a textarea, the page
  carries the signal's server value in the control, and the engine
  writes the property, never the attribute.
- Without the engine, a signal whose first value is a literal shows
  it; one whose first value comes from the server, and an expression,
  show nothing; no handler runs. (The build's rewrite cannot put the
  server's value in two places; the sixth experiment.)

## When an answer arrives

By a navigation, as the answer to a call, or over a live page's
stream. A call's answer and a live event have the same format. How
each travels, and the reasons, are in `client-travel.md`; the rules:

0. **What it carries.** A stamp, `<build> <sum>`: the digest of the
   engine's file and a checksum of the answer's list. No commit
   number and no mark of the server's start reach the browser: the
   second review showed that neither can order two answers (a write's
   markup shows what its prefetch read; two reads of one commit
   differ; a restart is another server, not a later one). No address:
   the engine does no navigation, so an answer is always for the
   document that asked.
1. **A stream's events are applied in the order they arrive.**
2. **What a stream draws, a call does not touch.** A call's markup
   for an element a stream drew, one inside it or one around it, is
   not applied. On
   a live page a write's render says what happened with `page.sig`,
   `page.run` and elements outside the live part. Chosen, the owner's to
   change.
3. **Of two calls of one read operation, an answer to the earlier is
   ignored whole** once a later one's has been applied.
4. **Every other answer is applied whole, when it arrives.** A
   write's answer is never dropped.
5. **Within an answer, the pieces in the order the render wrote
   them**: after each markup piece the page is read again, after each
   piece it is redrawn, then the promise resolves. A piece that cannot
   be applied stops the rest (chosen, the owner's to change;
   `docs/internal/decision-render-writes-to-page.md`). It resolves for
   an answer that was ignored too. (Before 2026-12-24: markup first,
   then the `signals` and `js`.)
6. **A stream's event identical to the last from that stream is
   skipped**, by `sum`: the first event after a navigation repeats
   nothing, and `page.run`'s code does not run again at each reconnect.
7. **Signals.** A signal not yet live is made with its `sig` value. A
   live one is changed only by `page.sig(...)`. A signal no script on
   the page declares any more ends.
8. **One uninterrupted step.** Reading the answer, the swap, the
   signals, filling the new markup's `{{ }}` and the redraw are one
   step. Compiled handlers raised inside it are dropped, not queued,
   but for an image's or a frame's `load` and `error`, run after the
   step; a listener the developer added with `addEventListener` is not
   covered.

What this leaves, for the guide: on a page with no stream, a read
sent before a write and answered after it shows the older state until
something asks again.

The swap is the copied morph, unchanged. A form control follows the
copy: what a person typed is kept unless the server's value for it
changed between the two pages. A control that mirrors a signal
(`value="{{body}}"`) has one owner: its attribute's text is the same
on every page, so the swap never touches it, and the engine alone
writes its value from the signal.

A signal's assignment redraws at once the bindings that read it, so
the page is redrawn before the next line runs. Advisers agree; not
ruled.

## The order of dispatch

There is no gate and no queue: a call is sent when it is made, and two
writes in flight may cross. What they do to each other is the
application's. Each call carries where it stands in the order its page
dispatched them: the page's instance and a counter. The server has it
in the CALL, the failure record and the call records (not the
write-ahead log, which records writes), for the application's own rule
(an older draft arriving after a newer one). Nothing of the
framework's acts on it: whether a later arrival is dropped or applied
depends on the operation (a replaced text, an added one), which only
its author knows.

It travels in the CALL, as `ctx.dispatch` (a placeholder; null for a
worker, a cron and a re-render), so the failure record holds it and
replay stays exact. It is a visitor's
claim, never authority, and it orders one tab only.

## Failures

By the teapot, every answer means the server produced an answer, not
that the operation succeeded; the page says whether it did.

- **The server answered that it failed.** Its answer is the
  framework's failure page, applied like any answer, and the promise
  resolves. The notice goes into the element with the id
  `kissly-failure` (the engine keeps one at the end of the body unless
  the page has its own), replaced, never appended again. A page of
  another build, and an address no route takes, are answered the same
  way, each with its own notice.
- **No answer came.** The promise rejects with an `Error` named
  `"NoReply"`. What the page shows then is the developer's code in the
  browser ("a page or toast"): a `catch`, or one `unhandledrejection`
  listener. The engine gives up when the connection fails or no
  response has begun within 30 seconds.

## Markup, the policy and the build's rewrite

**Pages are strings** in the handler's own language, in every
language.

**The build reads each language's literals and rewrites them.** The
owner, 2026-12-23: "We can rewrite files." It finds, in the project's
string literals, three things: a signals script, an `on<event>="..."`
attribute and a `{{...}}`. It compiles each and writes one file,
served at an address that holds its digest: the engine and the
compiled functions. In the copy of the handlers that runs, a handler
attribute is an inert `data-` attribute and a `{{ }}` is a marker,
each naming its function; a rewrite stays on its line. It refuses a
server value inside a handler or a `{{ }}`. An adapter for another
language needs what it needs for SQL already, finding the string
literals, and a way to run the copy.

**Each language's SDK gives two encoders**, one for markup and one for
a script, nothing else. The markup encoder still escapes both `{` and
`}`, so that without the engine a visitor's braces read as they do
with it; safety no longer rests on it, since only what the build
marked is a binding.

**The server reads no markup.** The pass of the fourth experiment (a
tokenizer in the server, over every answer) was designed while a
rewrite of source was thought ruled out by "every language"; it is
not built. Markup that is in no literal of the project is shown and
runs nothing.

**The engine ties markers to code in the browser.** At load, and in
the one step when an answer arrives, it reads each signals script's
element for the first values the server sent, listens on each `data-`
handler with its compiled function, and fills each marker with its
compiled function. A marker the build never wrote has no function: it
does nothing, and in development the page says so. Only code the build
read ever runs.

**The policy.** The framework sends a strict content security policy
on every page: no inline script, no code made at run time. Before the
engine binds a handler, the browser itself refuses to run it.

**The signals script does not reach the browser.** The developer
writes `<script type="kissly">`; its `sig` declarations come first,
each `sig name = <literal or the encoder's hole>;`, and functions
follow. The build takes all of it out of the page: the names, the
literal first values and the compiled code go in the table under the
script's number N, and the page keeps one inert element in its place,
`<script type=application/json data-k-s=N>[...]</script>`, whose text
is the JSON list of the first values the server sends, in the names'
order (`[]` when every first value is a literal). The engine reads
that list with `JSON.parse` and reads nothing else of a script: it has
no reader of `sig`s, and the build has no copy of one. `value` writes
each value with every `<` escaped, so no data ends the element or
changes how a browser reads it (checked by another parser,
`packages/client/test/pages_test.js`).

The engine refuses a page, and refuses an answer whole before any of
its markup is in place, when an element names no script of the table,
a script is there twice, its list is not JSON, is longer than 256 KiB,
has not as many values as the table says the server sends or holds
anything but a boolean, a finite number or a string, or two scripts
declare one signal or one function. An answer is applied whole or not
at all. The build's side: each N is given once (`Project.put`,
asserted when the table is written), the number of values a list
holds is the table's (the count of `null`s in `first`), and the text
the build writes between the server's values is `[`, `,` and `]`
only.

**What it asks of the developer's markup:** data through the encoder,
in quoted attribute values; handlers quoted; a signals script before
the place that shows its value; each signals script opening and closing
in one literal; each handler's value and each `{{ }}` in one literal
with no hole in it. A page may otherwise be glued from as many pieces,
conditions and helpers as the developer likes.

## What the build refuses

In the build's format (`build_diagnostic.zig`).

1. **A `sig` whose first value reads a signal.** A `sig` is a value,
   set once. Help: `{{quantity * price}}`, or a function.
2. **A `sig` whose first value is neither a literal nor a call of the
   encoder for a script** (`sig t = Date.now()`, or any other hole).
3. **A server value in client code:** a hole inside a handler, a
   `{{ }}` or a script's code. Help: "put it in a `sig` or in a
   `data-` attribute and read `this.dataset`". In TypeScript a
   backtick or `${` of the client code's own ends the string or makes
   a hole, and is refused by this rule by name.
4. **A signals script not closed in its literal.**
5. **A backslash in client code inside a string**, which the server's
   language would eat in silence (`\S` becomes `S`).
6. **The same text compiled two ways.** `{{message}}` in two files is
   one function when `message` is a signal in both; if a name is a
   signal in one file and an ordinary name in another within the same
   text, the build says which two.
7. **A signal's name declared again** (a local, a parameter, a name in
   a pattern) in client code of the file that declares it. With this
   the build needs no analysis of scopes: each use of the name is, by
   its kind in the tree, a reference (compiled), a declaration
   (refused) or a property (left).
8. **An input whose handler assigns a signal from `this.value` or
   `this.checked` and whose value is not `{{thatSignal}}`.** What goes
   through a helper or `event.target` is not checked.
9. **`operation`**: a name the server does not have, where the call is
   a literal; `operation[name]`; a call inside `{{ }}` (it would send
   at every redraw).
10. **A read's render that sends a signal the browser's code assigns.**
11. **In client code**: `document.write`, `document.currentScript`,
    `with`.

12. **A `{{ }}` that reads no signal and no function of any signals
    script in the project.** It would show nothing, and it is most
    often braces meant for another program (a mail's merge tag, a
    template shown as an example). Help: declare the signal; for braces
    a browser shows as text, write `&#123;&#123;` and `&#125;&#125;`;
    for braces another program must find as they are (a mail's merge
    tag, where a character reference would break the tag), keep them
    in a string of their own with no tag in it, which the build leaves
    as it is, and join it to the markup. A `{{ }}` alone does not make a project the client's:
    only a signals script or a handler attribute in markup does, and a
    string with no tag in it (SQL, a command) is never either.
13. **A tagged template that holds a piece.** Its tag function may do
    anything with its parts, so the build compiles nothing in it; its
    server values are still held to every rule of place.
    `String.raw` is read as the template it is.
14. **What a browser's tree builder reads two ways** (2026-12-23). The
    standard lets the tree builder change the tokenizer in two ways: an
    element's content is raw text or it is markup (`<style>`,
    `<script>`, `<textarea>`, `<title>`, `<xmp>`, `<iframe>`,
    `<noembed>`, `<noframes>`, `<noscript>`: text in most places,
    markup inside svg and math, in a select, where no script runs), and
    `<![CDATA[` opens a section or a comment. The build models no tree
    to guess which: the content of every such element must be safe
    read both ways, wherever it stands (no handler, script or marker
    in it; every tag, comment and quote closed in it; a server value
    in its text or a quoted value), and `<![CDATA[`, every other
    `<!...>` or `<?...>` that is neither a comment nor the doctype, and
    `<plaintext>` are refused outright. An svg is otherwise markup
    like any other, and may be glued from pieces.
15. **`value(...)` outside a `sig`**, and **anything in `srcdoc`** (a
    server value or a `{{ }}`: its value is a document of its own).
16. **A text `{{ }}` directly inside `table`, `tbody`, `thead`,
    `tfoot`, `tr`, `colgroup`, `select` or `head`**: a browser moves
    text out of them, and the marker with it. Help: put it in a cell.
17. **In a signals script**: a `sig` whose number is not finite
    (`1e999`), a `return` outside a function, a type that is not
    exactly `kissly`. Its code is never in the page, so `a<b`, a `<`
    in a string and `<!--` are written as in any JavaScript; the
    script ends at its first `</script>`.
18. **`return false` in a handler that awaits** (above).
19. **An import the build cannot follow to a file it reads.** The
    build reads the handler files and every file they import by a
    relative path, and the copy that runs holds those files and no
    other code. Refused at the specifier: a path outside the project,
    into `node_modules/` or `tigerweb/`; one that finds no file; a file
    that is not TypeScript or JavaScript (`.tsx`, `.jsx`, `.json`); an
    alias (`#name`, an absolute path, a URL); an `import()` or
    `require()` of anything but one plain string; and `paths` or
    `baseUrl` in `tsconfig.json`. A package's name is the one import
    not followed. A handler file no render imports (a worker's, and
    the mail template it imports) is read for its imports and never as
    a page.
20. **Code a browser refuses.** The client file is parsed by node as
    a module on every build, and a refusal is reported at its piece in
    the parser's words. A build that cannot run node stops and says
    so.

21. **A `{{ }}` in a `<template>`'s content**, where the literals show
    it: nothing there is part of the page.
22. **An attribute the build marks, twice on one tag** (a handler, a
    bound attribute): in one literal, and where a tag goes on in the
    literals of its holes (`<p onclick="a" ${c ? ` onclick="b"` :
    ``}>`). Two literals in one hole are alternatives and are not
    refused.

23. **A server value in the text of a script that is not a signals
    script**: a plain script's text is code and a data script's is
    parsed by its reader, and the markup encoder writes neither. Found
    by the pages in parse5 once they held scripts with content.

Refused by the engine in every mode: a marker that is not where the
build wrote it (client-travel.md, "A marker is the build's only where
the build wrote it"), and a page or an answer whose signals scripts
cannot stand together (above).

A name declared as a signal twice on one page is refused in every
mode, at load and before an answer is put in place. Not checked: a bare name that nothing declares (it needs the
scopes tree-sitter does not give).

## Large data

A body is at most 4 KiB by default and never 64 KiB, `data` is JSON, and a call has no progress,
so a file cannot be sent today. The design is a claim check, a design
of its own, after the engine.

- The owner: the bytes go to an outside store, the browser sends them,
  and the server has `unpack`.
- From the architecture chat's history (2026-04-26 and 2026-05-03, the
  owner's decisions paraphrased there, not his words): no upload API
  and no publish API of its own; `pack(data)` exists and any operation
  call carries packed data (`operation.image_upload(id, { image:
  pack(file) })`); the reference is a URL; `unpack(url)` and
  `unpack(url).stream`, called in a worker; the handle does not read
  the bytes, it dispatches a worker and the render says "loading";
  messages handled in a tick stay bounded; the browser owns a retry by
  hand; data too large that is not packed is a build error.
- Suggested by the chat then, not known to be approved: packing does
  no I/O and the call uploads; the bytes are durable in the store
  before the operation is acknowledged; the browser writes with a
  signed, one-use permission; packed bytes never change (named by
  their content), so a replay finds the same bytes; only a worker may
  unpack; unattached bytes end by a time to live.
- Never settled: what the reference holds beyond a URL; who signs and
  when; what the browser may write; whether the server checks the
  bytes are there before the handle runs; how the store is set up and
  where its secret is kept; how a file is shown to a visitor and who
  may see it; bytes nobody attached; the failure record and replay;
  every limit.

## Left to the developer, and said in the guide

- A new record's id is the developer's. Made once when the form is
  rendered, a second press after no answer came sends the same id and
  is safe; made at each press, it makes a second record.
- An id read from the page is a string; a row's id is its record's,
  never its position.
- After `await` goes only what is true of any answer; what follows
  from an outcome is the render's to send.
- Text typed while a save is in flight is the developer's. An explicit
  `page.sig({ body: "" })` means that and nothing less. Either empty
  the box in the handler as the call is made
  (`operation.send_message(id, { body }); body = ''`: the call took its
  data) or wait for the server's confirmation, knowing what each loses.
- Change the signal first and dispatch second for a thing that should
  feel instant; do not send that value back from the write's own
  render.
- A draft that saves by itself does not send the next until the last
  is answered. The order of dispatch orders one tab only: a draft
  across tabs needs a row's version.
- A draft is lost when its record is deleted or changed by another: a
  tombstone; the version taken at the first keystroke, not at the
  save.
- A value both the person and the server move is written by hand.
- A signal keeps its value across every page that arrives: a dialog
  stays open unless a handler closes it or a write's render sends
  `page.sig(...)`.
- The address follows a read only by the developer's
  `history.pushState`.
- No list in the browser: a repeating group is the server's rows;
  dependent options are all rendered and hidden, and Safari does not
  hide an `<option>`.
- Presence needs a table and a cron.
- A live page's event holds at most 65,095 bytes, which limits the
  pattern of every row's details rendered hidden.
- Client code inside a string uses `+` or escapes for a backtick or
  `${` of its own, and no backslash.
- Compiled client code is not a script written in place: strict mode;
  nothing lands on `window` unless assigned there; a handler does not
  find its form's members by a bare name (`this.form.reset()`, not
  `reset()`).
- The server works out again anything it commits; a value the browser
  worked out is never trusted.
- The markers are not secrets. Markup that reaches a page with its
  `data-` attributes or comments kept (a sanitiser that lets them
  through, a visitor's text written without the encoder) can name one
  of the page's own compiled handlers or texts, never code of its
  own. A sanitiser for visitors' markup drops `data-k-` attributes
  and comments.
- Everything a handler does beyond signals and `operation`.

## Measured

The fourth experiment (the server's pass, run in headless Chromium,
outside the repository in `kissly-light-state-experiment-4`):

- No policy violation and no console error under the strict policy,
  at load and at every arriving page. With no engine and no policy,
  nothing ran natively.
- A visitor's `{{x}}` stayed their text in nine hostile spellings in
  thirteen places each. With the encoder escaping `{` alone, 7 of
  1,500 generated fragments turned a visitor's text into an
  expression; with both braces, none.
- In 4,500 generated fragments and 70 named attacks, the browser had
  no handler and no binding the pass did not make. Harmless
  disagreements: inside `<noscript>`, an unclosed HTML child of
  `foreignObject`, duplicate attributes.
- A 1,020-element page arriving again: 5 to 6 ms with the copied morph
  unchanged. The pass: 0.6 ms in node, 9% more bytes, 1.6% gzipped.
  The engine: 6.6 KB gzipped.
- Not run: the html5lib tokenizer tests, the strict subset (this pass
  follows foreign content where the subset would refuse it), Firefox,
  Safari, SSE.

The third experiment (pages as strings in real TypeScript renders,
`kissly-light-state-experiment-3`): the engine's first pass on 1,020
elements, 290 bindings and 144 handlers took 1.6 ms. Not run there:
select, radio, `<details>`.

Writing 33 features of three kinds of app against the design (syntax
only, nothing run): each refusal fired on first drafts, 37 times in
all, every one a real mistake.

## Chosen (2026-12-22)

The owner: "I think redirects can be plain js sent to the client.
Unless there's good reason for a new primitive. Choose the rest of the
decisions and start this work". So, chosen by the session, the
owner's to change:

- **Redirects** are `page.run("location.assign(url)", { url })` from
  a render. No primitive.
- **A render's methods** were `html`, `js` and `signals`, returned in
  a list; since 2026-12-24 (the owner's ruling, above) they are
  `page.html`, `page.run` and `page.sig`, names chosen, the owner's to
  change.
- **The signals script** is `<script type="kissly">`.
- **The encoder for a script** is `value`: `sig body =
  ${value(note.body)};`. Markup has no encoder in the alpha (`esc` was
  removed, 2026-12-24).
- **`page.run(code, values)`** (then `js`): the keys of `values` are bare names in the
  code. The object is written in place with literal keys, so the
  build knows the names it compiles the code with.
- **The order of dispatch** is `ctx.dispatch`: `{ page, order }`, or
  null when no page dispatched the operation.
- **No reply** is the promise's rejection, with an `Error` whose
  `name` is `"NoReply"`. The page's own feature is JavaScript's:
  `try`/`catch` around a call, or one `unhandledrejection` listener
  for the page. Nothing of ours.
- **An operation with no record** is called with `null` for its id:
  `operation.search_products(null, { q })`. One shape for every call.
- **Where the advisers agreed and nothing was ruled**, their answer is
  taken: the first load folds the list into the document; a redraw
  at once; the order of dispatch in the CALL; the failure notice in
  one place, replaced. "Older judged per element" was taken and then
  withdrawn after the second review; the rules above replace it.

## Open

Answered by `client-travel.md` since this list was first written: the
deadline on a whole request, the build's mark and what an old page is
told, how a live page's stream is opened and kept to its filter, the
order within one answer, and which literals the build reads (the
arguments of `page.html` and `page.run`).

1. **owner**: how a project lists its own files (a library, a
   stylesheet, an image) and names them in markup.
2. **design**: the words of the rewrite's refusals (listed in
   `client-travel.md`, Open 3).
3. **design**: Firefox, Safari, the stream through a real proxy;
   select, radio, `<details>`.
4. **design**: the example's `create_collection` refuses an empty
   name in its route, to be fixed: validation that needs a message is
   `handle`'s, with a status.
5. **design**: an answer made for another session (a sign-out in
   another tab). The engine does no navigation; today a stream ends
   when its visitor's session changes, and a call is answered as the
   new session.
6. **design**: whether the signals script may hold `let` and
   statements, and when they run; whether `event` is there in a
   handler.
7. **design**: the same top-level function name in two scripts glued
   onto one page (the build sees files, not pages).
8. **design**: the policy refuses the inline `<script>` the example's
   pages have today; they move to the signals script or a listed
   file.
9. **design**: the cost of working out every `{{ }}` again on a large
   page, measured on one page only.
10. **design**: tree-sitter in the tool: its generated parser is
    fetched by hash; a syntax error has a place and no message.

## Next

`client-travel.md` holds the travel design and the order of work. Its
first step is a browser experiment that settles how an answer is
applied, before the wire format is fixed.
