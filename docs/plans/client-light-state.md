# The client's light state: `sig`, `{{ }}`, and the server's pages

The design, ruled by the owner on 2026-12-22 ("Lets try this I like
it"). Not built. How it was reached, with the measurements and the
reviews, is `client-light-state-history.md`; the invariant and the
parked write reference are `draft_client-engine.md`.

## The owner's rulings

- The server owns everything; client state is ephemeral.
- "it's ok if the client runtime can't have the same guarantees that
  the server provides. Also we don't have to provide every
  correctness guarantee. Only where possible and idomatic to our
  current philosophy and tools".
- "basically no new extra client syntax. Just a light signal api. We
  try to help with the hard part of reactive signals and sse. But
  leave most client side foot guns" unanswered.
- `sig` and `{{ }}` are the syntax (the owner's design of 2026-12-08:
  "How about instead of let and const we say signal or sig").
- No derived signals ("No derived possible"), after the three
  advisers said the same.
- The swap is Datastar's, copied: "We should make as little changes
  as possible to what we copy. For now".
- JavaScript is assumed on.

## What a developer writes

```html
<div id="cart">
  <script>
    sig quantity = 10;
    sig price = 5;
    function total() { return quantity * price; }
  </script>

  <button onclick="quantity++">Add</button>
  <p>Quantity: {{quantity}}</p>
  <p>Total: {{total()}}</p>
  <p hidden="{{quantity > 0}}">Nothing yet</p>
</div>
```

- **`sig name = value;`** beside `let` and `const`, which keep their
  meaning. A primitive: a boolean, a number, a string.
- **Read and assigned by its name**, in the script and in native
  `on<event>` handlers. No getter, setter or `$`.
- **`{{expr}}`** in text and in an attribute's value shows an
  expression, worked out again whenever any signal changes.
- **Everything else is the developer's JavaScript**, as written: any
  function, any API, any library. The build compiles `sig`, the
  reads and writes of signals' names, and `{{ }}`, and leaves every
  other line alone. No subset, no list of what may be called.
- **Not ours**: drag and drop, touch, charts, widgets. No primitive
  for a gesture, and no guarantee.

## What the build refuses

In the build's format (`build_diagnostic.zig`): the place, why, what
to write instead.

1. **A `sig` whose first value reads a signal** (`sig total =
   quantity * price`). A `sig` is a value, set once; it is not a
   formula, and not a copy taken once in silence. Help: write
   `{{quantity * price}}`, or a function and `{{total()}}`.
2. **A server value written raw into a signal's script** (`sig name
   = ${row.name}`): the text would become code. A first value from
   the server goes through the framework's encoder for a script;
   plain JSON is not enough.
3. **A declaring element with no id; a name declared twice in one
   element; a nested declaration that hides an outer one.** A signal
   is its declaring element's id and its name.
4. **An input whose handler assigns a signal from `this.value` or
   `this.checked` and whose value is not `{{thatSignal}}`.** Else the
   page can show one number and the form send another. What goes
   through a helper function is not checked; the guide says so.

Where the markup is not a literal the build can read, it says which
it could not read; a page as rendered is checked in development (ids
used twice, a declaring element without one).

## When the server's page arrives

A page arrives by a navigation, as the answer to a write, or again
over SSE on a live page. The swap is the copy's. For a signal:

0. Each page carries the commit number of the state it read, and its
   address (with what names its record, and the session). A page
   older than the last applied is dropped whole. Another address, or
   another session, is a navigation: every signal ends, and nothing
   below applies. A stream that delivers after a navigation is
   dropped.
1. Each signal keeps a baseline: the value the last applied page
   declared for it.
2. The new page declares a value equal to the baseline (strictly, the
   type included, `Object.is`): the client's value is kept.
3. It declares another value: the client's value and the baseline
   become the server's.
4. It declares a signal not yet live: made with the server's value.
5. No element of that id declares that name after the swap: the
   signal ends. One that returns later starts anew.
6. Reading the page, the swap, rules 2 to 5 and the redraw are one
   uninterrupted step. Events it raises are not queued or replayed.

A form control follows the copy: what a person typed is kept unless
the server's value for it changed between the two pages. With refusal
4 above, an input and the signal it mirrors fall under the same
comparison, so both are kept or both replaced.

## Left to the developer, and said in the guide

- After a save the page returns with the same declarations, so a
  signal keeps its value: a dialog stays open unless the handler
  closes it or the server's page declares it otherwise.
- A draft is replaced when the data under it changes; whether it
  survives a change and a change back depends on timing.
- A row's id is its record's key, never its position.
- Typing after a submit may be replaced by the page that answers it.
- The server works out again anything it commits; a value the browser
  worked out (a hidden `{{total()}}`) is never trusted.
- Everything a handler does beyond signals.

## How it is built (proposed, not ruled)

- The build reads the script and the handlers with a standard parser
  of JavaScript, at build time only. Compiled code is static and
  loaded as a module; a signal's first value travels in the page as
  data, so no code is made at run time and a strict content security
  policy holds. A handler's attribute is replaced by a reference to
  its compiled function.
- `{{ }}` is found in the source's literals and compiled away, so
  text that merely contains `{{` (a product's name) is never read as
  an expression.
- Every `{{ }}` is worked out again on any signal's change. No
  dependency graph.
- What the copy removes of what the engine set, the redraw sets
  again in the same step.

## What the second experiment found, 2026-12-22

A throwaway build of this design outside the repository
(`sig`, handlers, `{{ }}`, the four refusals, the rule in headless
Chromium with the copied swap, four pages, one of them drag and drop
in the developer's own JavaScript). Its tests were run again here: 16
of the build and 83 checks in the browser pass, the copy unchanged.

Sizes: the build 801 lines over a parser from npm; the engine 193;
the copy 558. A browser loads 3.9 KB minified and gzipped (engine,
swap and one page's code).

It works as designed: closures, nested functions, a timer's callback
and code after an `await` read the live signal; `{quantity}` in an
object is rewritten and `{quantity: 7}` and `obj.quantity` are not;
text from the server holding `{{` stays text; a value holding
`</script>` goes through the encoder; unrestricted JavaScript (the
drag page, `fetch`) runs beside signals.

What the design did not say, and has to:

1. **A declaring element made once per row cannot be built.** Code is
   compiled once and is the same for every request, so an id made
   from a record, or a server value inside a handler, cannot be in
   it. Lists need an answer.
2. **The page's scripts are moved into one module** (a strict content
   security policy forbids inline ones), which changes four things:
   strict mode; nothing lands on `window`; the code runs after the
   page is read, not where it sits; a name at the top of two scripts
   collides. And a native handler's lookup through its element and
   form is lost: `onclick="reset()"` in a form no longer finds the
   form's `reset`.
3. **Two `${ }`.** With the server's holes written `${ }`, a
   developer's own template literal in a page's script must be
   written `\${`.
4. **Refusal 4 holds only by a rule not written above**: for
   `value="{{s}}"`, `checked="{{s}}"` and a textarea, the page
   carries the signal's server value in the control, and the engine
   writes the property, never the attribute. (Writing the attribute
   made the caret jump.)
5. **Refusal 2 is not needed**: the build writes the signal's first
   value as data itself, so it can encode `${row.x}` in a `sig`
   without being asked.
6. **Rule 6**: Chromium raises `blur` inside the swap when a focused
   element is removed. Compiled handlers are dropped during the step;
   a listener the developer added with `addEventListener` runs in the
   middle of it and cannot be stopped.
7. **"A navigation" is the browser's**: the only way to end the old
   page's timers, listeners and streams.
8. A `sig` whose first value is neither a literal nor the server's
   (`Date.now()`) is refused. True-or-false attributes follow HTML's
   own list; others get text (`aria-expanded="true"`).
9. Refusal 4 is got round by `event.target.value` and by a helper.

Not done: the first paint as the advisers later advised (here a
`{{ }}` is empty and Save is live until the engine runs); select and
radio; Firefox and Safari; the cost of redrawing a large page (every
write rescans the document); a rendered page's check in development.

## Which parser reads the page's JavaScript: tree-sitter (the owner)

Ruled 2026-12-22, "Yes tree sitter": tree-sitter in the framework's
Zig tool, with the rule below that a signal's name may not be
declared again. The owner had leaned to the framework's Zig tool. What was read and
measured, 2026-12-22 (Zig 0.14.1, our pin):

| Route | Fits our Zig | Gives | Costs |
|---|---|---|---|
| tree-sitter and its JavaScript grammar (C, MIT) | yes; compiled here for Linux and macOS, both architectures; about 600 KB of object code | every token with its bytes and its kind: a reference, a binding in a pattern, a property are told apart | no scopes; `parser.c` is 2.9 MB and generated, so fetched by hash, not committed; accepts some programs JavaScript refuses; an error has a place and no message; the grammar quiet since 2025-09 |
| A parser written in Zig (Yuku and others, MIT) | no: all need Zig 0.17 or later | the tree, scopes, references resolved, messages; Yuku passes all of test262's parsing | moving the tool to a newer Zig, or porting back |
| oxc (Rust, MIT) | as a linked library | the most proven; tree and scopes | Rust in how the tool is built, and a bridge |
| QuickJS and the like (C) | yes | nothing usable: straight to bytecode, no tree | |
| A scanner of our own in Zig | yes | exact only for a subset the build would have to enforce: a regex against a division, a pattern against an object, an arrow's parameters defeat it | |
| Node and a parser from npm | n/a | exact; what both experiments used | Node at build time for every project, whatever its server's language |

Bun's parser is no longer Zig. `sig` and `let` are both three bytes:
`sig` in declaration position is read as `let`, and every offset,
line and column stays exact.

The session's reading: tree-sitter in the Zig tool, with one rule
that removes the need for scopes: **a signal's name may not be
declared again** (a local, a parameter, a name in a pattern) within
its declaring element's code; the build refuses it, as Zig refuses
shadowing. Then each use of the name is, by its kind in the tree, a
reference (rewritten), a declaration (refused) or a property (left).
The second experiment let a local hide a signal; this rule replaces
that.

## The owner on the open points, 2026-12-22

1. Sending: "I think we landed on a global object called Operation
   that has methods inside of it named after every operation in the
   server, and we invoke it like a local function, but underneath the
   hood it actually makes an API call." The earlier conversation it
   came from was not found (the saved chats, the owner's ChatGPT
   history, the plans, the notes); the server has the same shape for
   workers, `operation.x(id, data)`.
2. Where the markup is: "Not sure". Open until the render rewrite.
3. The first paint: put to the advisers.
4. Which tool compiles the scripts: "Probably with the zig compiler
   for the framework". So the build's reading of JavaScript is the
   framework's own, in Zig, not a parser from npm; the second
   experiment uses one from npm only to test the design.

## The advisers on the first paint and on sending

One brief to each, no recommendation in it. The Zig and TigerBeetle
answers are points of view simulated from public positions.

**The first paint: all three the same.** The browser fills every
`{{ }}`; the server never runs the page's JavaScript (a second
evaluator in every server language would drift from the browser's).

- On each arriving page the new page is filled before the swap, and
  reading, the rule, the fill and the swap are the one step of rule
  6: a live update never shows an empty place. It is also what makes
  `value="{{body}}"` work: filled first, the swap compares the
  signal's value on both sides, where a raw `{{body}}` against a
  filled value would differ at every page and lose what was typed.
- At the first load an element that declares signals is not shown
  (it keeps its room) until it is filled: a button that must start
  disabled cannot be pressed early. If the engine fails, an error is
  shown there, not nothing for ever (the chat).
- The build never sends a raw `{{` in an attribute: `hidden="{{x}}"`
  as text hides the element whatever x is, and `disabled="false"`
  disables. A true-or-false attribute is present or absent.

**Sending: agreed by all three.**

- A lowercase `operation`, generated from the server's operations
  that a browser may call (no worker's completion, no cron), shaped as
  the server's: `operation.save_note(id, { body })`. An unknown name,
  where the call is a literal, is a build error; `operation[name]` is
  refused. A call inside `{{ }}` is refused: it would send at every
  redraw.
- The data is read when the call is made.
- A non-ok status is that status's render, which the developer
  already writes. A failure the server said is the framework's page.
  An answer that never came is "unknown", never "failed", and nothing
  is sent again by the engine.
- A second write while one is unanswered is refused, not queued.
- A native `<form onsubmit="operation.x(...)">` is kept (Enter,
  autofill, password managers, the browser's validation); the engine
  itself stops the browser's own submit.

**Sending: where they differ.**

| | Zig | TigerBeetle | The chat |
|---|---|---|---|
| What the call returns | a promise of the status; a failure is a value, `"failed"` | nothing, and the build refuses a use of it | a promise of the status; a lost answer rejects |
| A create's id | made at the call, `id.new()` | made by the server's render, put in the page | the developer's, at the call |
| After an ok | the status's render, then the engine reads the page again (a live page gets its update) | the same, the engine reads on live pages too; another address if the render names one | the status's render; the developer asks for the read |
| One write in flight | per call site | per page | per page |
| Fields checked by the build | against what the handler reads | the same, missing and unknown | only what is literal; the route still validates |

Named by TigerBeetle's and not settled: the read after an ok brings a
page whose place for the status message is empty, so the swap removes
"Saved" the moment it appears; a live update does the same.

## The advisers' third round, 2026-12-22

The owner on three points the second experiment raised: on rows, "Is
there an easy way to do this with the primitive we decided on already
or should we say at that point you must reach out to a server
operation with a resource id"; on the module and on the `operation`
call's details, "Ask the auditors". Each adviser was shown the
others' earlier positions and asked to choose or change.

**Rows: all three agree, no new primitive.**

- A declaring element is never repeated. State of "which one row"
  (the open one, the selected one, the one being edited) is one
  signal on the list holding a row's id; the row carries its id as
  data from the server:

  ```html
  <ul id="orders">
    <script>sig open = "";</script>
    <li id="order-${o.id}" data-id="${o.id}">
      <button onclick="open = this.closest('li').dataset.id">Details</button>
      <div hidden="{{open !== this.closest('li').dataset.id}}">...</div>
    </li>
  </ul>
  ```

- `this` in a `{{ }}` is the element the expression is on (for text,
  the element that holds it), the same as in a handler.
- State of each row apart is a native control's own (kept across a
  swap by the element's id; `<details>` to be tested, not assumed)
  or the server's, by an operation called with the row's id.
- For the guide: an id read from the page is a string; a row's id is
  its record's, not its position. A `sig` script in a loop is
  refused where the build can see it, a second declaring element of
  one id refused at load.

**The module: all three keep it**, for the strict policy; no mix of
two ways. Said plainly in the guide: strict mode, nothing on
`window` unless assigned there, the code runs after the page is
read. Refused: the same top-level name in two scripts,
`document.write`, `document.currentScript`, `with`. Two of the three
would also refuse a bare name that nothing declares (so `reset()`
in a form says "write `this.form.reset()`"); the chat, only where
the build can be sure. That check needs the names a function
declares, which the tree-sitter route does not give by itself: open.

**The `operation` call:**

| | Zig | TigerBeetle | The chat |
|---|---|---|---|
| a. Returns | a promise of the status; never rejects, `"unknown"` a value | the same, changed from "nothing": each status, `"failed"`, `"unknown"`, `"busy"` | a promise of the status; a lost answer rejects |
| b. A create's id | the server's render, changed: a second press sends the same id | the developer, at the call, changed | the developer's choice |
| c. The read after an ok | the engine's | the developer's, changed: `operation.get_x(id)` | the developer's |
| d. One write in flight | per page, changed | per page | per page |
| e. "Saved" removed by the read | the engine applies the write's part after the read's page, into a place the swap keeps | a place marked for the swap to leave, filled only from a write's render | a signal: `message = "Saved"`, the developer's |
| f. The name | `operation` | `operation` | `operation` |

So settled among them: a promise of the status (two of three: it
never rejects); one write per page; lowercase. On b all three come
to the same advice for the guide: the id is the developer's, and an
id made once when the form is rendered makes a second press after
"unknown" safe, where one made at each press makes a second record.
On c two of three leave the read to the developer. On e three
answers; the chat's needs no mechanism, since a signal keeps its
value when the read's page declares it the same.

## Open

1. The differences in the table above, and the message a read
   removes.
2. **Where the markup is** (the render rewrite).
3. **The copy's tests** are ours, in a browser; Datastar's has none.
4. How often markup is literal enough for the build's checks.
5. How much of JavaScript the Zig build must read to leave "every
   other line alone".

## Next

A second throwaway experiment against this document, replacing the
first: the build for `sig`, handlers and `{{ }}`; the four refusals;
the rule above in a browser with the copied swap; what a page costs
to load.
