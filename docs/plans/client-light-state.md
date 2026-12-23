# The client's light state: `sig`, `{{ }}`, `operation`, and the server's pages

The design, ruled by the owner on 2026-12-22 ("Lets try this I like
it", "Yes tree sitter", "Yes to all"). Not built in the framework; two
throwaway experiments built it outside the repository. How it was
reached, the experiments' measurements and the advisers' rounds are
in `client-light-state-history.md`; the invariant and the parked
write reference are in `draft_client-engine.md`.

## The owner's rulings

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
- State per row: "Is there an easy way to do this with the primitive
  we decided on already or should we say at that point you must reach
  out to a server operation with a resource id." Both, below.
- The swap is Datastar's, copied: "We should make as little changes
  as possible to what we copy. For now".
- The page's JavaScript is read by tree-sitter in the framework's Zig
  tool.
- JavaScript is assumed on.

## What a developer writes

```html
<div id="note">
  <script>
    sig body = ${note.body};
    sig message = "";
    function left() { return 500 - body.length; }
    async function save() {
      const status = await operation.save_note(noteId, { body });
      if (status === "ok") message = "Saved";
    }
  </script>

  <form onsubmit="save()">
    <textarea id="note-body" oninput="body = this.value">{{body}}</textarea>
    <span>{{left()}}</span>
    <button disabled="{{body.length === 0}}">Save</button>
  </form>
  <p role="status">{{message}}</p>
</div>
```

- **`sig name = value;`** beside `let` and `const`, which keep their
  meaning. A primitive: a boolean, a number, a string. Its first
  value is a literal or a value of the server's, which the build
  encodes for a script by itself.
- **Read and assigned by its name**, in the script and in native
  `on<event>` handlers.
- **`{{expr}}`** in text and in an attribute's value, worked out
  again whenever any signal changes. `this` in it is the element the
  expression is on (for text, the element that holds it), as in a
  handler. For a formula used more than once, an ordinary function.
- **`operation.<name>(id, data)`**: lowercase, generated from the
  server's operations a browser may call, shaped as the server's own.
  It returns a promise of the status and never throws: one of the
  operation's statuses, or `"failed"` (the server said so),
  `"unknown"` (no answer came; nothing is sent again), `"busy"`
  (another write of this page is unanswered; refused, not queued).
- **The page after a write is the developer's to ask for**, by a read
  operation; a live page updates by itself. A message such as
  "Saved" is a signal the developer sets.
- **A new record's id is the developer's.** For the guide: made once
  when the form is rendered, a second press after `"unknown"` sends
  the same id and is safe; made at each press, it makes a second
  record.
- **A native `<form>`** is kept for Enter, autofill, password
  managers and the browser's validation; the engine stops the
  browser's own submit.
- **Everything else is the developer's JavaScript**, as written. Not
  ours: drag and drop, touch, charts, widgets.

## State per row of a list

A declaring element is never repeated: compiled code is the same for
every request. "Which one row" (the open one, the selected one, the
one being edited) is one signal on the list holding a row's id, and
the row carries its id as data from the server:

```html
<ul id="orders">
  <script>sig open = "";</script>
  <li id="order-${o.id}" data-id="${o.id}">
    <button onclick="open = this.closest('li').dataset.id">Details</button>
    <div hidden="{{open !== this.closest('li').dataset.id}}">...</div>
  </li>
</ul>
```

State of each row apart is a native control's own (kept across a swap
by the element's id) or the server's: an operation called with the
row's id. For the guide: an id read from the page is a string, and a
row's id is its record's, never its position.

## What the build refuses

In the build's format (`build_diagnostic.zig`).

1. **A `sig` whose first value reads a signal.** A `sig` is a value,
   set once. Help: `{{quantity * price}}`, or a function.
2. **A `sig` whose first value is neither a literal nor the
   server's** (`sig t = Date.now()`).
3. **A declaring element with no id; a name declared twice in one
   element; a nested declaration that hides an outer one; a `sig`
   script in a loop.**
4. **A signal's name declared again** (a local, a parameter, a name
   in a pattern) in its declaring element's code. With this the build
   needs no analysis of scopes: each use of the name is, by its kind
   in the tree, a reference (compiled), a declaration (refused) or a
   property (left).
5. **An input whose handler assigns a signal from `this.value` or
   `this.checked` and whose value is not `{{thatSignal}}`.** What
   goes through a helper or `event.target` is not checked.
6. **`operation`**: a name the server does not have, where the call
   is a literal; `operation[name]`; a call inside `{{ }}` (it would
   send at every redraw).
7. **In the page's scripts**: the same top-level name in two scripts
   of a page; `document.write`; `document.currentScript`; `with`.

Not checked (two advisers wanted it, and it needs the scopes
tree-sitter does not give): a bare name that nothing declares.

## The page's scripts are one module

For a strict content security policy (no inline script, no code made
at run time), the build moves a page's scripts and handlers into one
static module and replaces each handler by a reference. What differs
from a script written in place, for the guide: strict mode; nothing
lands on `window` unless assigned there; the code runs after the page
is read; a handler no longer finds its form's members by a bare name
(`this.form.reset()`, not `reset()`). A signal's first value travels
in the page as data.

## The first paint

The browser fills every `{{ }}`; the server never runs the page's
JavaScript. At the first load an element that declares signals is not
shown, keeping its room, until it is filled; if the engine fails, an
error is shown there. A true-or-false attribute is present or absent,
by HTML's own list; the build never sends a raw `{{` in an attribute.
For `value="{{s}}"`, `checked="{{s}}"` and a textarea, the page
carries the signal's server value in the control and the engine
writes the property, never the attribute: that is what keeps the
copied swap's comparison, and refusal 5's promise.

## When the server's page arrives

By a navigation, as the answer to a read, or again over SSE on a live
page. The swap is the copy's. For a signal:

0. Each page carries the commit number of the state it read, its
   address (with what names its record) and its session. A page older
   than the last applied is dropped whole. Another address or session
   is a navigation, the browser's own: every signal ends, and nothing
   below applies.
1. Each signal keeps a baseline: the value the last applied page
   declared for it.
2. The new page declares a value equal to the baseline (`Object.is`):
   the client's value is kept.
3. It declares another value: the client's value and the baseline
   become the server's.
4. It declares a signal not yet live: made with the server's value.
5. No element of that id declares that name after the swap: the
   signal ends. One that returns starts anew.
6. Reading the page, rules 2 to 5, filling the new page's `{{ }}`,
   the swap and the redraw are one uninterrupted step. Compiled
   handlers raised inside it are dropped, not queued; a listener the
   developer added with `addEventListener` is not covered.

A form control follows the copy: what a person typed is kept unless
the server's value for it changed between the two pages.

## Left to the developer, and said in the guide

- The page after a write, and any message about it.
- A signal keeps its value across a page that declares it the same:
  a dialog stays open unless the handler closes it.
- A draft is replaced when the data under it changes; whether it
  survives a change and a change back depends on timing.
- Typing after a submit may be replaced by a page that follows.
- The server works out again anything it commits; a value the browser
  worked out is never trusted.
- Two forms on one page wait for each other.
- Everything a handler does beyond signals and `operation`.

## Measured (the second experiment)

The engine 193 lines; the copy 558, unchanged; a browser loads 3.9 KB
minified and gzipped for the engine, the swap and a page's code. 83
checks in headless Chromium and 16 of the build passed, with a parser
from npm in tree-sitter's place.

## Open

1. **Where the markup is.** The build compiles what it can read as a
   literal. The owner, first "Not sure", then, shown the choice
   between string-built renders, template files and a mix: "I'm
   leaning strings. With ai writing most code syntax ide missing
   features on strings are not a big deal and all languages gave
   them" (have them). So: pages stay strings in the handler's own
   language. What that asks of the build (how a signal's script, its
   handlers and its `{{ }}` are tied together when a page is glued
   from pieces; how compiled code reaches a string the developer's
   function returns; JavaScript quoted inside another language's
   string) is not designed. Both experiments read whole pages from
   files.
2. **Two `${ }`**: the server's holes and a developer's own template
   literal in a page's script read the same.
3. The copy's tests are ours, in a browser: `<details>`, select and
   radio, Firefox and Safari are untested.
4. The cost of working out every `{{ }}` again on a large page.
5. tree-sitter in the tool: its generated parser is fetched by hash;
   a syntax error has a place and no message.

## Next

Building it in the framework is not started and waits on the first
open point. Before it: the build order of `audit-build-1.md`.
