# The client's light state: `sig`, `{{ }}`, `operation`, and the server's pages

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
  seems fine"), below.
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

## What a developer writes in the browser

A note's page, rendered by a read operation in TypeScript. `esc` is the
markup encoder the example has today; `value` is the encoder for a
script.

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
export function render(ctx: RenderContext) {
  switch (ctx.status) {
    case "ok": return [signals({ message: "Saved" })];
    case "too_long": return [signals({ message: "Too long" })];
  }
  throw new Error("unreachable: " + ctx.status);
}
```

- **`sig name = value;`** beside `let` and `const`, which keep their
  meaning. A primitive: a boolean, a number, a string. Its first value
  is a literal or the server's value through the encoder for a script.
- **Read and assigned by its name**, in the script and in native
  `on<event>` handlers.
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
- **What follows from an outcome is the render's to send.** After
  `await` goes only what is true of any answer, such as a button
  enabled again.
- **A native `<form>`** is kept for Enter, autofill, password managers
  and the browser's validation; the engine stops the browser's own
  submit.
- **Everything else is the developer's JavaScript**, as written. Not
  ours: drag and drop, touch, charts, widgets.

## What a render returns

A string, or a list of:

- `html(markup)`: markup put in place by its elements' ids, through
  the copied swap;
- `js(code, values)`: JavaScript the browser runs when the answer is
  applied;
- `signals({ name: value, ... })`: new values for signals.

A render does nothing by side effect: what reaches the browser is what
it returns. The names are placeholders. Because each method's argument
is the text to read, the build need not take every string of a handler
file for a page.

A write that adds a message to a list and scrolls to it:

```ts
// [render] .post_message
export function render(ctx: RenderContext) {
  switch (ctx.status) {
    case "ok": {
      const rows = ctx.prefetched.messages
        .map((m) => `<li id="message-${esc(m.id)}">${esc(m.body)}</li>`)
        .join("");
      return [
        html(`<ul id="messages">${rows}</ul>`),
        js("document.getElementById(id).scrollIntoView()",
          { id: `message-${ctx.id}` }),
        signals({ draft: "" }),
      ];
    }
  }
  throw new Error("unreachable: " + ctx.status);
}
```

The code of `js` is text fixed in the source, read and compiled by
the build as a handler's is: under the policy the browser runs nothing
else. So a server value never goes into the code; it goes beside it,
in `values`, whose keys are bare names in the code.

## How the server changes a signal

- `sig x = ...` sets the value once: when the signal first appears,
  again after it went and came back, or in a new document.
- After that, a page that arrives never changes it. The server changes
  it only by `signals({ x: ... })` in a render's list.
- The browser assigns it whenever it likes, with no trip to the
  server: that is what it is for.
- A read's render may not send a signal that the browser's code
  assigns (refused by the build): a live page's re-render would undo
  what the person did. A write's render may (`signals({ body: "" })`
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
  ${orders.map((o) => `<li id="order-${esc(o.id)}" data-id="${esc(o.id)}">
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

- The page carries everything at once: the render's list is folded
  into the one document, its signals as first values and its `js` as
  inert data the engine runs once loaded. Advisers agree; not ruled.
- `/kissly.js` is loaded by an ordinary script element in the head,
  written by the developer as Datastar's is today. It runs before the
  body is read, hides the page until the first fill, and shows an
  error if that fails. In development the server says when a page
  holds client pieces and does not load it.
- The browser fills every `{{ }}`; the server never runs the page's
  JavaScript.
- A true-or-false attribute is present or absent, by HTML's own list.
- For `value="{{s}}"`, `checked="{{s}}"` and a textarea, the page
  carries the signal's server value in the control, and the engine
  writes the property, never the attribute.
- Without the engine, a bare signal and a control show the server's
  value, an expression shows nothing, and no handler runs.

## When an answer arrives

By a navigation, as the answer to a call, or over SSE on a live page.
A call's answer and a live event have the same format.

0. **What it carries.** The commit number of the state it read, the
   server's start beside it (the server's counter of commits, in
   memory, starts at zero at each start), and its session. The pass
   writes them onto `<html>`. No address: the engine does no
   navigation, so an answer is always for the document that asked.
1. **One whole answer, applied whole.** Advisers agree; not ruled.
2. **Older is judged per element, not per page.** Each swapped
   element is compared with what is in place by commit number and the
   server's start. A call's `js` and `signals` are never dropped for a
   commit number: they are instructions, not a picture. Advisers
   agree; not ruled. A page's one commit number cannot do it: a
   write's answer and the live re-render of the same commit come over
   two connections in either order; a read of one table would be
   thrown away for a write to another; and after a restart an open
   page would discard everything until the new count passed the old.
3. **Of two reads of one operation from a page, only the later one's
   answer is applied.** Advisers agree; not ruled.
4. **An answer identical to the last applied is skipped**, by a
   checksum of the whole encoded list. A live page's first event then
   repeats nothing of the first load, and `js` does not run again at
   each reconnect. Advisers agree; not ruled.
5. **Signals.** A signal not yet live is made with its `sig` value. A
   live one is changed only by `signals(...)`. A signal no script on
   the page declares any more ends.
6. **One uninterrupted step.** Reading the answer, the signals,
   filling the new markup's `{{ }}`, the swap and the redraw are one
   step. Compiled handlers raised inside it are dropped, not queued; a
   listener the developer added with `addEventListener` is not
   covered.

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
in the log and the failure record, and for the application's own rule
(an older draft arriving after a newer one). Nothing of the
framework's acts on it: whether a later arrival is dropped or applied
depends on the operation (a replaced text, an added one), which only
its author knows.

It travels in the CALL, as `ctx.dispatch` (a placeholder; null for a
worker, a cron and a re-render), so the failure record holds it and
replay stays exact. Advisers agree; not ruled. It is a visitor's
claim, never authority, and it orders one tab only.

## Failures

By the teapot, every answer means the server produced an answer, not
that the operation succeeded; the page says whether it did.

- **The server answered that it failed.** Its answer is the
  framework's failure page, applied like any answer, and the promise
  resolves. Where the notice goes: one place on the page, replaced,
  never appended again (advisers agree; not ruled).
- **No answer came.** The promise rejects with an `Error` named
  `"NoReply"`. What the page shows then is the developer's code in the
  browser ("a page or toast"): a `catch`, or one `unhandledrejection`
  listener. When to give up is open, below.

## Markup, the policy and the server's pass

**Pages are strings** in the handler's own language, in every
language. Nothing in the developer's source is rewritten.

**The build reads each language's literals.** It finds, in the
project's string literals, three things: a signals script, an
`on<event>="..."` attribute and a `{{...}}`. It compiles each and
writes one file, `/kissly.js`: the engine and a table from each
piece's exact text to its compiled function. It also refuses a server
value inside a handler or a `{{ }}`, which the pass cannot see. An
adapter for another language needs only what it needs for SQL already:
finding the string literals.

**Each language's SDK gives two encoders**, one for markup and one for
a script, nothing else. The markup encoder escapes both `{` and `}`:
with `{` alone, a developer's stray `{{` is closed by a visitor's `}}`
and their text becomes an expression.

**The server's pass** runs over the rendered markup before it is sent,
one program for every language. A handler attribute becomes a `data-`
attribute, the developer's `{{ }}` becomes a marker, and the page's
commit number and session are written onto `<html>`. There the bytes
still tell the developer's `{{` from a visitor's (the encoder wrote
that one as an entity), which the browser erases before the engine can
look. A build that only reads cannot tell them apart, and a rewrite of
each language's source is ruled out by "every language".

**The pass is sound only as a real HTML tokenizer over a strict subset
that refuses the rest**, checked against the html5lib tokenizer tests
and by a fuzzer that compares a browser's parse before and after.
Advisers agree; not ruled. Every state of it is bounded.

**The engine ties text to code in the browser.** At load, and in the
one step when an answer arrives, it reads each signals script for its
first values, listens on each `data-` handler with the compiled
function of its text, and fills each marker with the compiled function
of its text. A text the build never saw has no function: it does
nothing, and in development the page says so. Only code the build read
ever runs.

**The policy.** The framework sends a strict content security policy
on every page: no inline script, no code made at run time. Before the
engine binds a handler, the browser itself refuses to run it.

**The signals script is inert in the browser**, by a type the browser
does not run (`<script type="kissly">`). Its `sig` declarations come
first, each `sig name = <literal or the encoder's hole>;`, so the
engine reads the first values with a few lines and no parser;
functions follow, compiled by the build.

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

Refused at load, in development: a name declared as a signal twice on
one page. Not checked: a bare name that nothing declares (it needs the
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
  `signals({ body: "" })` means that and nothing less. Either empty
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
  `signals(...)`.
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

- **Redirects** are `js("location.assign(url)", { url })` from a
  render. No primitive.
- **A render's methods** are `html`, `js` and `signals`. A render
  returns a string or a list of what they return.
- **The signals script** is `<script type="kissly">`.
- **The encoder for a script** is `value`: `sig body =
  ${value(note.body)};`. The markup encoder stays `esc`.
- **`js(code, values)`**: the keys of `values` are bare names in the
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
  taken: the first load folds the list into the document; one whole
  answer, applied whole; older judged per element; the later of two
  reads applied; an identical answer skipped; a redraw at once; the
  order of dispatch in the CALL; the failure notice in one place,
  replaced; a route that declines stays as it is.

## Open

1. **design**: a deadline on a whole request. Today only a CALL has
   one (5 s). Without it the browser gives up while the server
   commits, and a second press makes a second record. When the
   promise rejects follows from it (the chat: 30 s, provisional; the
   other advisers: derived from the server's bounds).
2. **design**: the build's fingerprint on the page and on each call,
    a mismatch answered with a reload. Today an open page after a
    deploy calls with the old shape and is declined in silence.
3. **design**: a live stream re-renders the request it was opened
    with, so a filter applied by `operation` on a live page is undone
    at the next commit. And how a live page's stream is opened.
4. **design**: what a re-render may know of the page it renders for
    (it carries no order of dispatch).
5. **design**: the pass's strict subset and the html5lib tokenizer
    tests; the fuzzer against a browser's parse, ported with the pass
    to Zig.
6. **design**: Firefox, Safari, SSE; select, radio, `<details>`.
7. **design**: the example's `create_collection` refuses an empty
    name in its route, to be fixed. Advisers agree (not ruled) that a
    route that declines stays as it is, and that validation that needs
    a message is `handle`'s, with a status.
8. **design**: the order in which one answer's `html`, `js` and
    `signals` are applied.
9. **design**: an answer of another session. The first rule made it a
    navigation ending every signal; the engine now does no navigation.
10. **design**: which literals the build reads: every literal of a
    handler file takes a `{{` in an e-mail's text for ours; the
    arguments of a render's methods would not.
11. **design**: whether the signals script may hold `let` and
    statements, and when they run; whether `event` is there in a
    handler.
12. **design**: the same top-level function name in two scripts glued
    onto one page (the build sees files, not pages).
13. **design**: the policy refuses the inline `<style>` and `<script>`
    the example's pages have today.
14. **design**: the cost of working out every `{{ }}` again on a large
    page, measured on one page only.
15. **design**: tree-sitter in the tool: its generated parser is
    fetched by hash; a syntax error has a place and no message.

## Next

The render's answer and the engine are built together. Before them,
the travel path (what an answer carries, how it is compared and
applied, over a call and over SSE) is designed and reviewed. Before
building in the framework: the build order of `audit-build-1.md`.
