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

## Open

1. **Sending.** The owner: "one primitive for communicating data".
   Proposed and not ruled: a `<form data-operation="...">` whose
   named controls are sent, the browser never posting it itself.
2. **Where the markup is.** The build can compile only what it can
   read as a literal; how pages are written after the render rewrite
   decides that. To be designed with this.
3. **The first paint.** A `{{ }}` is filled in the browser; whether
   the server also renders its first value, or the page shows it a
   moment late.
4. **Other languages.** The scripts are JavaScript whatever the
   server's language; which part of the toolchain compiles them.
5. **The copy's tests** are ours, in a browser; Datastar's has none.
6. Refusal 4 in practice: how often markup is literal enough.

## Next

A second throwaway experiment against this document, replacing the
first: the build for `sig`, handlers and `{{ }}`; the four refusals;
the rule above in a browser with the copied swap; what a page costs
to load.
