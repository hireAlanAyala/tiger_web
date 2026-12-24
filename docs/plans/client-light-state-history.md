# The client's light state: how the design was reached (history)

**Superseded.** The design is `client-light-state.md`. This file is
the day's record, 2026-12-22, in the order things were said: a
heavier first design (a closed subset of JavaScript, a pure core,
bounds), an experiment, reviews, and the owner's rulings that
replaced most of it. Kept for the reasons and the measurements; where
it and the design differ, the design stands.

A design, reviewed and not built. It is the first part of the client
engine that replaces Datastar: the state a page may hold in the
browser, how a developer writes it, what survives the server's next
page, and how data is sent. What came before it, the invariant and
the owner's answers, is in `draft_client-engine.md`. The write
reference stays parked there.

Sources: the owner's words of 2026-12-22 and earlier; what Datastar
does, read from its source at 1.0.0-RC.7 and 1.0.5; the architecture
chat; and a TigerBeetle-minded review, asked twice, the second time
with the owner's proposal for handlers.

## What is settled (the owner)

- The server owns everything and the browser almost nothing. Client
  state is ephemeral: "drag and drop, save on drop". No optimistic
  updates, no offline mode.
- A signal holds a primitive value (a boolean, a number, a string).
  "No derived possible."
- "We landed on declaring signals with sig explicitly."
- What happens to a signal when the server's page arrives: "We should
  borrow this from datastar they've solved this problem."
- "Trust that js is always enabled and have one primitive for
  communicating data", not native form posts.
- Testable without a browser: "This would be ideal but not sure how
  to do it."
- Handlers, as a question: "Im not sure about the small vocabulary.
  Should we stick to js? But rewrite it if we see a signal."

## 1. Signals

Declared in a script element inside the element they belong to, in
the source as literals:

```html
<nav id="menu">
  <script type="kissly/signals">sig open = false;</script>
  ...
</nav>
```

- A signal's identity is its declaring element's id and its name. Two
  components may each have an `open`. A name resolves to the nearest
  enclosing declaration.
- The initial value is a literal, and gives the type. A signal whose
  first value is the server's (a note's text) is declared with a type
  and no value, `sig body: string;`, and takes it from the control
  bound to it, so the value is in one place, where `esc` is the right
  escaper. A script element is raw text: a server value written into
  it would not be escaped and could end the element.
- No derived signals. A display may compute what it shows
  (`body.length`); nothing computed is stored.

## 2. Handlers are JavaScript, compiled by the build

The owner's proposal, and after the second review the recommendation
of both the session and that review, over a closed vocabulary of
attributes. The review's condition: the build parses a fixed subset of
JavaScript exactly and refuses the rest. Rewriting by pattern "when it
sees a signal" would not do.

```html
<button onclick="open = !open">Menu</button>
<button onclick="tab = 'details'">Details</button>
```

- **A handler's text is a literal in the source**, as SQL and statuses
  are. The build finds every `on<event>="..."`, parses it, and
  replaces it in the page with `data-on-click="h:<hash>"`, the
  compiled function going into a generated module the page loads. No
  `on*` attribute reaches the browser: left there, the browser would
  run it itself against `window`, where `open` is `window.open`. No
  run-time evaluation, so the strictest content security policy
  works. In development and in the simulator a page that still holds
  an `on*` attribute, or a hash the build did not make, is refused.
- **Every identifier is resolved by the build**: a signal, a local
  `const`, or a name on the list below. Anything else is a build
  error, as is a local that shadows a signal. So a mistyped signal is
  refused, where JavaScript would make a new variable in silence.
- **Types are checked from the initial values**: `open = !open` on a
  string is an error; a number takes `Number(this.value)`.
- **What a handler may read**: signals; its own `const` locals;
  `this.value`, `this.checked`, `this.dataset.<name>`; `event.key`,
  `event.clientX`, `event.clientY`; and `Number`, `String`,
  `Math.min`, `Math.max`, `Math.round`, `.length`, `.trim()`.
- **What it may say**: assignment, `if`/`else`, the ternary,
  arithmetic, comparison, joining strings.
- **Refused**: loops, functions, `new`, `async`; every other global
  (`window`, `document`, `Date`, `Math.random`, `fetch`, timers,
  storage, `location`); a method called on the event. It is the rule
  the server's phases already live under (`ambient.ts`): a handler is
  then a function from signals, the element's reads and the event's
  fields to writes of signals, with nothing hidden.
- A value that differs per row is not written into the handler's text
  (it would no longer be a literal). It is put on the element:
  `<button data-id="${esc(p.id)}" onclick="selected = this.dataset.id">`.
- Handler text holds no `${`, backtick or double quote; its strings
  use single quotes.

Why JavaScript over a vocabulary: people and coding agents write it
without being taught, where they would invent the words of a private
one; and a vocabulary grows a verb for each new need (a count plus
one, the Escape key, a drag's offset) until it is an expression
language nobody designed. The price is a parser for the subset in the
build, written once and shared by every language.

For what the subset cannot say (a drag-and-drop library, a chart), an
island: a component of the developer's that holds its own state,
never authority, and is opted out of the server's swap. Its shape is
not designed here.

## 3. Showing state

Attributes, with an expression in the same subset, read-only:

```html
<ul data-show="open">...</ul>
<button data-class-active="tab == 'details'">Details</button>
<span data-text="body.length"></span>
<button data-attr-disabled="!agree">Save</button>
<textarea name="body" data-bind="body"></textarea>
```

`data-bind` ties a control to a signal in both directions; it is the
one attribute that is not JavaScript, because a handler could set the
signal from the control but not the control from the signal. No
`{{expr}}` in a page's text: `esc` does not escape braces, so a
product named `{{...}}` would become a binding.

## 4. When the server's page arrives

Datastar's behaviour here was read from its source. It is not a
designed rule: a declaration is evaluated when its element is new or
its attribute's text changes, the morph sets an attribute only when
its text differs, and all signals live in one store for the page that
outlives their elements. The outcome is borrowed; the rule is written
out, with two corrections.

A signal:

| The new page | The client's value |
|---|---|
| declares it the same, and the person has not written it | kept |
| declares it with another value, and the person has not written it | the server's |
| declares it with another value, and the person has written it | kept, and its element marked as in conflict |
| no longer declares it (its element is gone) | ended with its element |
| declares a new one | the server's |
| the element moved and kept its id | kept |
| is a navigation | everything ended |

- The values are compared, not the text: spacing or order never
  resets a signal. (A correction to Datastar.)
- A signal ends with its element. (A correction: Datastar keeps every
  signal for the life of the page.)

An element and what a person did to it:

- Elements are matched by id; a matched element stays the same node,
  which is what keeps focus, the caret, selection, scroll and a
  listener.
- Kept on a matched control: its text, its checked or selected state,
  only where the person changed it since the server last rendered it.
- Never kept: a hidden field, any attribute the server rendered, a
  control the person did not touch. So a record's version always
  comes from the server.
- The server's value changed under a control the person changed: the
  person's is kept and the control is marked (`data-conflict`), to be
  seen and styled, never resolved in silence.
- **A missing id is loud.** A form control, or an element that
  declares signals, with no id or with an id used twice, fails the
  page in development and in the simulator. The project's own
  measurement found typed text, focus and a checkbox's state lost
  without a word where ids were missing
  (`decision-live-updates.md`).

### The swap is copied, and changed as little as possible (the owner)

The swap itself (matching old elements to new, so a matched element
stays the same node) is not written here. Datastar's is Idiomorph,
copied into one file of its own; the owner, 2026-12-22: "maybe we can
borrow it from datastar", and then "We should make as little changes
as possible to what we copy. For now".

So, for now: the copy's own behaviour stands wherever this section
says otherwise. The rule for typed input above ("only where the person
changed it", the conflict mark) and the refusal of a missing id are
what this design would want, not what is built first; each is a
change to the copy and waits. What is ours from the start is only
what sits outside the copy: signals, handlers, sending. The swap
works on the real DOM, so it is outside the pure core of section 6.

**The source is Datastar 1.0.5's** (`patchElements.ts`, its morph
part, 536 lines, MIT), chosen by the owner on 2026-12-22 after both
were read. As it is, it keeps a control the person changed unless the
server's value for it changed (it compares the old page's attribute
with the new page's, not the live value), for inputs, textareas,
checkboxes and options: close to the rule above, without the conflict
mark. To stand alone it needs seven small imports from the rest of
Datastar replaced and two features of Datastar's own cut. It has no
hook for a removal; the engine ends a signal by finding, after a
swap, that its element is no longer in the page. Idiomorph 0.8.0
(1,462 lines, 0BSD, seven callbacks, about 223 tests that need a
browser) overwrites typed text unless hook code is written round it.
Datastar's copy has no public tests: the swap's tests are ours.

The chat would add an explicit marker for what the client keeps; the
review holds the id and the "changed by the person" rule are enough,
and one mechanism is fewer than two. Recommended: the id alone.

## 5. Sending data: one primitive

A form names its operation, and the engine sends it:

```html
<form id="note-form" data-operation="save_note">
  <script type="kissly/signals">sig body: string; sig agree = false;</script>
  <textarea id="note-body" name="body" data-bind="body" maxlength="500" required></textarea>
  <span data-text="body.length"></span>/500
  <label><input id="note-agree" type="checkbox" name="agree" data-bind="agree"> I agree</label>
  <button data-attr-disabled="!agree">Save</button>
</form>
```

- The engine takes the submit, runs the browser's own validation, and
  sends exactly the form's named controls as the operation's `data`: a
  checkbox a boolean, a number input a number. Nothing else. A signal
  reaches the server only through a named control bound to it.
- It is still a `<form>`: Enter submits, and autofill, password
  managers, accessibility and the browser's validation go on working.
  The browser never posts it itself.
- Not Datastar's way, which sends every signal with every request:
  adding a signal elsewhere on the page would change what a request
  carries, with no word.
- **Checked three times.** The build compares the form's `name`s with
  the `ctx.data.<field>` its handler reads, where the markup is
  literal, and says which forms it could not read. In development,
  tests and the simulator the server parses each page it renders and
  checks every form against its operation. At run time a missing or
  extra field is refused and shown.
- A disabled button is a convenience: the handler checks `agree`
  again.

## 6. Testing without a browser

The engine's core is one pure function, from the state and an event
to the next state and what to do (show, send), with no DOM in it. The
compiled handlers are pure too (section 2). So the simulator, which
already runs the server from a seed, crawls the page the server
rendered and drives clicks, typing, submits and arriving pages
through the same core and the same compiled handlers, in node. One
implementation, in the browser and in the test.

- Checked without a browser: what is shown and hidden, text, classes,
  what is disabled, which operation is sent with which fields, what
  survives a page arriving.
- Needs a browser: layout and CSS, real focus and the caret in a
  morph, autofill, composing text in an input method, the order of
  real events, islands.

## 7. Bounds

Proposed by the review, each to carry its reasoning when built:
signals per declaring element 32, per page 256; a name 32 bytes of
`[a-z_][a-z0-9_]*`; a string signal 1 KiB; attributes of the engine's
per element 8; controls per form 64; nesting of declaring elements 8.
Over a bound: the page is refused in development and the simulator;
in production the engine stops that element and shows that it did.

## What the reviews agreed and where they differed

- Both: Datastar's rule is emergent; do not send every signal; keep a
  real form; a closed, deterministic core is what makes testing
  without a browser possible.
- Handlers: the chat chose a closed vocabulary and rejected compiling
  expressions, because the build cannot see markup assembled at run
  time. The literal rule answers that. The review first chose the
  vocabulary too, then, given the owner's proposal, chose JavaScript
  compiled by the build, on the condition of an exact parser for a
  fixed subset.
- Unsaved input: the chat, an id and a marker; the review, the id
  alone.

## What a throwaway experiment found, 2026-12-22

Three pages (a menu and tabs, the note form, drag and drop) built
against this design outside the repository, by an agent; its node
tests were run again here (37 pass) and its diff of the copy read.

Sizes: the subset's parser 582 lines; the rest of the build 337; the
core 233; the browser side 107, with 153 more that read a page and
its declarations at run time; the copied swap 558. What a browser
loads, minified and gzipped: 6.7 KB, the swap 1.9 KB of it.

The copy: its 536 lines are unchanged. Twenty lines are added above
them, giving its seven imports the values they have in Datastar
1.0.5. Nothing of Datastar's own had to be cut; those features do
nothing unless their attributes appear.

What headless Chromium showed across a swap, with the copy as it is:

- A control with an id the person typed in: kept, with focus and the
  caret, when the server's value is the same; the server's taken, the
  caret at the end, when it changed.
- A checkbox: kept, unless the server's changed.
- An element moved, keeping its id: the same node, focus and caret.
- A control with no id, when something is put before it: its text is
  gone, and focus is left on the wrong control or lost.

What the design could not say, or says twice:

- **Drag and drop, save on drop, cannot be written.** A handler
  cannot cancel an event's default (so a drop never fires), cannot
  send, and has no list value.
- **A bound control: the table against "the copy's behaviour
  stands".** The copy takes the server's value; the table keeps the
  person's and marks the conflict. Doing the table's on top of the
  copy loses the caret.
- **The copy removes what the engine set** (a style, a class,
  `disabled`, the conflict mark), being attributes the server did not
  send; the engine sets every display again after each swap. Whether
  that is seen as a flash was not looked at.
- **The table has no row** for the same declaration that the person
  wrote, and does not say when "written" or a conflict mark ends.
- **A nested declaration hides an outer signal of the same name** in
  silence; only a local is forbidden to.
- **Ids made per row at run time**: the build cannot name them, so
  the nearest-declaration rule is in the build and in the engine.
- **"A new page" is not defined**: what the server sends, and how the
  page's module of handlers reaches the browser when it changes.
- **What survives a swap on an unbound control cannot be tested in
  node**: that is the copy's, and needs a browser.

Not done: the server's check of its forms; a strict content security
policy and Trusted Types; a real drag; input methods; `<select>`.

## The TigerBeetle-minded review of the experiment, 2026-12-22

Asked without a preferred answer; its claims about the experiment's
code were checked here.

**What the experiment does not show: testing without a browser.** On
an arriving page the core is handed the controls' values the copy
already chose; its tests of section 4 give it results of the swap
written by hand; the browser run asserts nothing, it prints a table.
A control's value has two owners, the copy and the core, and "one
implementation, in the browser and in the test" is false while that
is so. Either the simulator runs the copy against a DOM in node, or
the core decides and the swap only applies, which changes the copy.
To be ruled, not left unsaid.

**Faults of the design, not of the experiment:**

- The nearest declaration is resolved twice, by the build and by the
  engine, and compiled code carries only a name. Where the two
  disagree a handler writes another signal in silence. The build
  should give each declaration a site, written on the element and in
  the handler; a nested declaration that hides an outer one refused.
- The engine writes into attributes the server owns, and the copy
  removes them at every swap. No flash today only because the swap
  and the setting again are one synchronous step; that must be
  written down and asserted.

**Drag and drop, save on drop:** the framework owns the gesture.

- Rejected: a handler that cancels a default and submits. Handlers
  stop being signals in, signals out; a forgotten cancel fails in
  silence; there is still no list value; it grows into a language of
  effects nobody designed.
- Rejected for reordering: an island. It would hold the list's order
  as client data, which the invariant forbids; the simulator cannot
  see inside it. (Needed later for a chart, and nearly free: the copy
  already skips a marked element.)
- Chosen: `data-reorder="move-form"` on a list whose children have
  ids. On drop the engine submits that form with the moved item's id
  and its new next neighbour's id (a neighbour, not an index, which
  shifts under live updates). The core is given the event "item X
  dropped before Y", so the simulator drives it. Keyboard moves make
  the same event. A swap is held back while a drag is in progress.

**A bound control whose server value changed:** the copy's outcome
and nothing more. The signal takes the control's value after the
swap; nothing is put back (that is what lost the caret). The control
is marked as replaced while the person typed, so the loss is seen.
Row 3 of the table then reads "the server's, in version 1". The cost
is real with live pages: someone else saves while a person types, and
the text is gone.

**A control without an id:** refused by the build where the markup is
literal; ids made per row and duplicates checked where the server
parses its pages (development, tests, the simulator); in production
reported, the page not refused.

**Risks nobody had named:**

- Writes in flight are not bounded: a double click sends two; answers
  are swapped in as they arrive, so an older page can replace a newer
  one; a live update and a write's answer have no order between them.
  Pages need a sequence number and the engine must refuse an older
  one.
- A hidden field bound to a signal is written by the client; the
  design says a hidden field is always the server's. Refuse it.
- Handler modules pile up and are never dropped, so an old page's
  handlers stay valid.
- A signal whose type changed between pages takes the new value in
  silence.

## The client is not held to the server's guarantees (the owner)

The owner, 2026-12-22, after the review above and a doubt about how
far drag and drop was getting from native code: "I think that it's ok
if the client runtime can't have the same guarantees that the server
provides. Also we don't have to provide every correctness guarantee.
Only where possible and idomatic to our current philosophy and tools".

What follows from it here (the session's reading, to be corrected):

- What survives a swap is the copy's to decide, and is tested in a
  browser. "One implementation, in the browser and in the test" is
  wanted for signals, handlers and what a form sends, not for the
  swap.
- The build checks what it can read (names, types, a missing id, a
  form's fields against its handler); what it cannot read is not
  given a mechanism of its own.
- Drag and drop stays close to native code: handlers in JavaScript,
  not a gesture the framework owns. The review's `data-reorder` is
  not taken. What the subset would need (a handler that cancels a
  default and submits a form) is still the owner's to rule.
- The server's guarantees are untouched: nothing here lets the
  browser hold authority.

## To be revisited: native controls and a light `sig` (the owner)

The owner, 2026-12-22, after the question of drag and drop on phones
came back unsettled: "I think we need to revisit the native controls
with a light sig declaration. Let the user figure all else out".

And then, asked whether the build still touches handler text and
whether the display attributes stay: "Yeah I think basically no new
extra client syntax. Just a light signal api. We try to help with the
hard part of reactive signals and sse. But leave most client side foot
guns unsaneerrd" (unanswered).

So, ruled: no syntax of ours in the client. No `sig` keyword for the
build to rewrite, no subset of JavaScript, no compiled handlers. A
small signal API in plain JavaScript; the framework's help is the hard
part, signals that react and that live through the server's pages
(live updates over SSE and the swap). What a developer does beyond
that in the browser is the developer's. The API's shape is not yet
ruled.

This puts in question the parts of this document that go past that:
the closed subset of section 2 and its list of what a handler may
read, a handler held to be pure, the bounds, and anything built for a
gesture. What it means for each is not yet worked out with the owner;
until it is, sections 2, 6 and 7 are not the design.

## The earlier design with `sig`, found (2026-12-08)

The owner, 2026-12-22: "We already had the api design for this. Find
who has the one where we use sig instead of const to design a
signal." It is in another conversation of the owner's with ChatGPT,
of 2026-12-08 (not the architecture chat, which only recalled it).
As it stood there:

```html
<script>
  sig quantity = 10;
  sig price = 5;
  sig total = quantity * price;
</script>

<button onclick="quantity++">Add</button>
<p>Quantity: {{quantity}}</p>
<p>Total: {{total}}</p>
```

- The owner's words: "How about instead of let and const we say
  signal or sig", against inferring a signal from its use in the HTML
  ("can I be a footgun?") and against a function for a derived value
  ("a confusing mechanism"). On a derived signal that is assigned
  being a compile error: "Yes I like the error."
- `sig` beside `let` and `const`, which keep their ordinary meaning.
  Primitive values only. Read and assigned by name, with no getter,
  setter or `$`. Shown with `{{expr}}` in text and attributes. A
  compiler, not a run-time library, makes it react.
- A `sig` whose first value reads other signals is derived, and
  assigning to it is a compile error. One keyword for both; `derive`
  was considered and not taken.
- Not settled there: the script's type and where it sits, scope, what
  happens when the server's page arrives, what is sent, how the
  compiler rewrites.

Against today's words: "No derived possible" (this has derived
signals), and "no new extra client syntax. Just a light signal api"
(this is a keyword and `{{expr}}`, and needs the build to compile
them). Which stands is the owner's.

## A source signal when the server's page arrives: the rule and its review

Ruled by the owner, 2026-12-22: "Sif and {{ allowed" (`sig` and
`{{expr}}`). On derived signals the owner asked the session's view
(keep them, compiled as named expressions, with two compile errors:
assignment and a cycle); not yet ruled.

The rule proposed, Datastar's outcome with two corrections: the new
page declares the same value as the page before, the client's value
is kept; a different value, the server's replaces it; a new signal,
the server's; no longer declared, it ends; values compared, not text;
a navigation ends all.

A TigerBeetle-minded review, told to take the owner's rulings on the
client as given, did not accept it as written. What it would close:

1. **Pages out of order.** A write's answer can arrive after a newer
   live page, and the person then sees and submits an older state.
   Each page carries the storage's commit number; an older page than
   the last applied is dropped whole.
2. **A server value written into the script element** (`sig name =
   ${row.name}`): raw text, so `</script>` ends it and a quote makes
   another program. A source's first value is one primitive written
   by the framework's encoder; the build refuses anything else.
3. **A signal and the control it mirrors disagree**: the swap gives
   the control the server's new value, the rule keeps the signal; the
   page shows a total from one and sends the other. Its fix: such a
   control takes its value from `{{signal}}`, and the build refuses
   another pairing.
4. **Identity.** A signal is its declaring element's id and its name;
   it ends when no element of that id declares that name after the
   swap. A declaring element with no id, a name twice, a nested name
   hiding an outer one: refused.
5. **A handler that runs during the swap** (a `blur` as a focused
   element is removed, in one browser and not another): the swap, the
   rule and the redraw are one step, events raised in it run after.
6. **A write answered with another page's content**, or the same
   route for another record: ids match by coincidence and a draft
   lands in an unrelated form. Each page carries a key; another key
   is a navigation.
7. A strict comparison that includes the type.

Left to the developer and documented: a draft's survival depending on
timing when data changes under it and back; row ids made from
position; typing after a submit; a signal that ends and comes back.

The session's reading against the owner's principle: take 1, 2, 4, 6
and 7 (each is small, and 2 is a security hole); take of 5 only that
the swap and the rule are one synchronous step; leave 3 as a
documented convention with no build check. To be ruled.

## The three advisers on the two rulings, 2026-12-22

The owner: the Zig founder's point of view, TigerBeetle's and the
architecture chat "are all our advisors reach out to them about the
ruling". Each was given one brief with the options and no
recommendation. The first two are points of view simulated from
public positions, not the people.

**Derived signals: all three say no** (against the session's view).

- `sig x = <expr>` would mean two things, a stored value or a
  relationship worked out again at each read, chosen by what the
  expression happens to read: not seen from the line, and changed in
  silence by adding one read to it.
- Substitution changes an initializer: `sig id = nextId()` calls at
  every read; one that reads a `let` shows an old value, with no
  redraw and no error.
- `sig minimum = quantity`, meant as a copy to change, gets "cannot
  assign to a derived signal" for what looks like a variable.
- So: an initializer that reads a signal is a build error, not a
  snapshot taken once in silence. Its help: write `{{quantity *
  price}}`, or for an expression used more than once an ordinary
  function, `{{total()}}`. That needs every `{{}}` to be worked out
  again when any signal changes, not only those whose names the build
  traced: to be confirmed in the building.

**The base rule: all three keep it.** Resetting every signal at each
page loses what a person types at every live update; never touching
them leaves old values standing.

| | Zig | TigerBeetle | The chat |
|---|---|---|---|
| 1. A commit number, older pages dropped | close | close, navigations too | close; the number of the state read, not of when the render ended |
| 2. A server value in the script | close | close | close; an encoder for a script, plain JSON is not enough |
| 3. Identity, duplicates refused | close; hiding refused | close; perhaps a name once per page | close; a page as rendered checked at run time too |
| 4. Another address is a navigation | close; the record's key in it | close | close; a change of session too |
| 5. Strict comparison | yes | yes, `Object.is` | yes; NaN and Infinity refused |
| 6. One uninterrupted step | yes | yes | yes |
| 6. Events queued and run after | unsure | no | no |
| 7. A signal and its input | the build check | a narrow build check | close what the framework binds |

On 7 all three would close it (against the session's view), narrowly:
when an input's handler assigns a signal from `this.value` or
`this.checked`, that input's value is `{{thatSignal}}`, or the build
refuses with the fix; what goes through a helper is documented, not
checked.

Also named: a value worked out in the browser and sent (a hidden
`{{total}}`) is never what the server commits, the server works it
out again (the guide); an old stream that delivers after a
navigation is dropped; a signal that ends and returns starts anew.

## To rule (the owner)

1. Handlers as JavaScript compiled by the build, in the subset of
   section 2. (Recommended.)
2. The subset's list: the event's fields and the functions allowed.
3. `sig` in a script element inside its element, holding only
   literals; a server value coming through a bound control.
4. The rule of section 4, with its two corrections to Datastar: a
   signal ends with its element, and values are compared, not text.
5. Unsaved input by id alone, a missing id refused in development.
6. A conflict marked and the person's text kept, or the server's
   value taken.
7. One primitive: a form that names its operation and sends its named
   controls; the three checks.
8. Whether the server parses its pages in production too, or only in
   development and tests.
9. The bounds' numbers, and the attribute names (`data-show`,
   `data-bind`, ...): taste.

## Not checked

The size of the subset's parser; that inline handlers are blocked as
expected under a strict policy in each browser; how each later
language's string syntax affects finding the literals; the cost of
the server parsing its pages; whether the core fits the small size
the drafts of April assumed.

## After the first ruling: the second experiment, the parser, the advisers' later rounds

Moved here from the design when the owner ruled the rest ("Yes to
all", 2026-12-22).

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


## The later part of 2026-12-22

After the first ruling the design was rewritten as strings in the
handler's language, tested by two more experiments, written against by
33 features, reviewed by a fourth adviser round and checked against
`decision-teapot.md`, with the owner ruling at each step. The sections
below are that record, in the order they were written; each was a
section or paragraph of the design file until the design was rewritten
as one design the same day. Where they and the design differ, the
design stands. The morning's design they amend (its rules 0 to 6, its
refusals 1 to 7, "The first paint") is the design file at commit
7704636.

## Pages as strings: how the build and the engine meet, as first designed

The owner leaned to pages staying strings in the handler's language,
and asked what that leaves open. This section was the answer, tested
by the third experiment on real render functions. "Above" in it
means the morning's design (the design file at commit 7704636).

**The build only reads. Nothing in the developer's source is
rewritten.** It finds, in the string literals of the project's
files, three things: a signals script, an `on<event>="..."`
attribute, a `{{...}}`. It compiles each and writes one file,
`/kissly.js`: the engine and a table from each piece's exact text to
its compiled function. An adapter for another language needs only
what it needs for SQL already, finding the string literals.

**The engine ties text to code in the browser.** At load, and in the
one step when a page arrives, it reads each signals script for its
first values, takes each `on<event>` attribute off its element and
listens with the compiled function of that text, and fills each
`{{ }}` with the compiled function of that text. A text the build
never saw has no function: it does nothing, and in development the
page says so. So only code the build read ever runs.

**That rests on the server's strict content security policy**, sent
on every page by the framework: before the engine has taken a
handler's attribute off, the browser itself refuses to run it. With
no such policy `onclick="open = !open"` would run natively against
`window`.

What follows:

1. **Unbroken at the smallest grain, not the page.** Each signals
   script opens and closes in one literal; each handler's value and
   each `{{ }}` lies in one literal with no hole in it. A page may be
   glued from as many pieces, conditions and helpers as the developer
   likes. Refused: a script not closed in its literal; a hole inside
   a handler, a `{{ }}` or a script's code ("a server value in client
   code: put it in a `sig` or in a `data-` attribute and read
   `this.dataset`").
2. **A hole is allowed in one place: a `sig`'s first value**, and
   there it must be a call of the framework's encoder for a script
   (the build reads the hole's expression and refuses any other).
   (Differs from above: the build cannot encode by itself when it
   rewrites nothing.)
3. **The signals script is inert in the browser.** A plain `<script>`
   holding `sig` would be refused by the policy with an error in the
   console at every load. So it carries a type the browser does not
   run. Spelling the owner's: `<script type="kissly">` here.
   Its `sig` declarations come first, each `sig name = <literal or
   the encoder's hole>;`, so the engine reads the first values with a
   few lines and no parser; functions follow, compiled by the build.
4. **Names: per file in the build, flat per page in the browser.** A
   signal is known in the file that declares it. In the browser a
   page has one set of signals by name; a second declaration of a
   name on one page is refused at load in development. No element
   needs an id for it, and nesting means nothing. (Differs from
   above: identity was the declaring element's id and the name.) A
   signal lives while a script that declares it is on the page.
5. **The same text compiled two ways is refused.** `{{message}}` in
   two files is one function when `message` is a signal in both. If a
   name is a signal in one file and an ordinary name in another
   within the same text, the build refuses and says which two.
6. **`esc` also escapes `{`**, so the server's data never makes a
   `{{ }}`. Even unescaped, a `{{ }}` from data could only match a
   function the build already compiled.
7. **A control that mirrors a signal has one owner.** With
   `value="{{body}}"` the attribute's text is the same on every
   page, so the copied swap never touches the control; the engine
   alone writes the control's value from the signal, after the rule
   for signals. (Simpler than above: the swap's comparison is not
   involved.)
8. **The first paint.** `/kissly.js` is loaded by an ordinary script
   element in the head, written by the developer as Datastar's is
   today; it runs before the body is read, hides the page until the
   first fill, and shows an error if that fails. (Differs from above:
   the whole page, not each declaring element; the build marks
   nothing.) In development the server says when a page holds client
   pieces and does not load it.
9. **JavaScript inside another language's string.** In TypeScript the
   page's client code sits in a backtick string: a backtick or `${`
   of its own ends the string or makes a hole, which rules 1 and 2
   then refuse by name. Client code in strings uses `+`, or escapes.

## What writing 33 features found, 2026-12-22 (syntax only, nothing run)

Three Opus agents each wrote the features of one kind of app (a shop's
admin, a live team tool, a forms site) with the design file as their
only manual (the morning's design with "Pages as strings"). 14 came out
clean, 18 awkward, 1 impossible. Code nobody ran: this finds where the
primitive and the design run out, not bugs.

Found by more than one of them, most serious first:

1. **What happens to a write's page is not said** (all three). The
   guide says a write's `render` tells what happened; `operation`
   gives back only the status, so each message is written again in
   the browser, and a counter cannot learn its new number from its own
   write. Asked for: the write's page is put in place by id, as a
   read's is, and the promise still gives the status.
2. **`"busy"` refuses and the whole page shares it** (all three). A
   write nobody sees (a typing ping, a read marker, a draft saved by
   itself) makes the person's Send or Submit fail; each wrote a queue
   or a retry loop by hand, about twenty lines. Asked for: the page's
   writes wait in order, or a call may be marked as replaceable.
3. **A write cannot be tied to the page that includes it** (two). A
   count that should feel instant counts twice or dips back; a dropped
   card cannot stay where it was let go. Asked for: the promise gives
   the commit number too, or resolves once a page at or past that
   commit is in place.
4. **Nothing runs when a page is put in place** (two). Scrolling to
   the newest message, focus after a redraw and marking a room read
   were written as functions with effects inside a hidden `{{ }}`,
   which also carries an `operation` call past refusal 6. Asked for:
   one event on `document` after each page, with its commit number.
5. **A read's answer overwrites what is being typed** (one, the
   filter box). A `sig` whose first value is the server's echo of the
   box is replaced by the answer to an earlier read; two reads'
   answers are applied in the order they arrive. Asked for: only the
   answer to the page's latest read is applied.
6. **A file cannot be sent** (the one impossible feature): a body is
   at most 64 KiB, `data` is JSON, a call has no progress.
7. **A backslash in client code inside a backtick string** is eaten
   by the server's language in silence: `\S` becomes `S`, a regular
   expression that is valid and wrong. Point 9 of "Pages as strings"
   names only the backtick and `${`. The build can see and refuse it.

**The owner's ruling on finding 1 (2026-12-22):** "we don't need to
rely on save note to give us a value it's more of a dispatcher. The
operation will sse something back into the client. A new signal or new
ui". So `operation.<name>(id, data)` dispatches; what the write's
`render` returns is put on the page as a read's page is (rules 0 to 6:
its markup by id, a signal's value where the server's changed), and
"Saved" or "Too long" is the server's, written once. This replaced the
morning's "The page after a write is the developer's to ask for" and
"A message such as "Saved" is a signal the developer sets". The call
returns a promise that resolves, with no value, once the answer is on
the page (owner: "Yes"); there is no status in the browser to branch
on. When the server answers that it failed, its answer is its own
failure page. When it cannot answer, the owner: "The page will have its
own programmable client side failure features. Can be a page or toast
up to the user. Only when the server cannot reply." So that case alone
is the developer's code in the browser; its spelling is open.

**The owner's ruling on finding 2 (2026-12-22):** no gate and no
queue. A call is sent when it is made; `"busy"` is gone. What two
writes in flight do to each other is the application's: "we let that
be business logic and we default to the ordering design where the
client writes clues to the order of dispatch so the server knows what
the client intended". So each call carries where it stands in the
order its page dispatched them (the page's instance and a counter),
and the server has it: in the log and the failure record, and for the
application's own rule (an older draft arriving after a newer one).
Nothing of the framework's acts on it: whether the later arrival is
dropped or applied depends on the operation (a replaced text, an added
one), which only its author knows. Open: how a handler reads it. For
the guide: a draft that saves by itself does not send the next until
the last is answered.

**On finding 6, the owner's earlier design (recovered 2026-12-22 from
the architecture chat's history of 2026-04-26; written nowhere in this
repository until now).** A claim check: data too large for an
operation is put in storage the framework manages, and the operation
carries a reference. As the chat recovered the owner's decisions
(paraphrased there, not his words): no upload API and no publish API
of its own; `pack(value)` exists, and any operation call carries
packed data (`api.image_upload({ image })` with `image =
api.pack(file)`, in today's spelling `operation.image_upload(id, {
image: pack(file) })`); messages handled in a tick stay bounded; the
handle does not read the bytes, it dispatches a worker and the render
says "loading"; a worker reads or streams them; the browser owns a
retry by hand. An earlier spelling, `api.publish().toLink()` and
`ctx.payload.read()` in a worker, was replaced by `pack`. The chat's
own suggestions at the time, not known to be approved: packing does no
I/O and the call uploads; the bytes are durable in the store before
the operation is acknowledged; unattached bytes end by a TTL. Not
recovered, so open: what the reference holds, whether the browser
sends the bytes to the store or the server takes them, the server's
disk or an outside store, how a file is served back and who may read
it, the failure record and replay, every limit.

**The owner on large data, 2026-12-22:** "Outside store. Client sends
them. There's an unpack primitive on the server." And from the chat's
history of 2026-05-03 (the owner's message, paraphrased there): the
spellings `pack(data)`, `unpack(url)` and `unpack(url).stream`; the
reference is a URL; `unpack` is called in a worker; data too large
that is not packed is a build error. Suggested by the chat then and
not known to be approved: the browser writes with a signed, one-use
permission; packed bytes never change (named by their content), so a
replay finds the same bytes; only a worker may unpack. Never settled:
who signs and when, what the browser may write, whether the server
checks the bytes are there before the handle runs, how the store is
set up and where its secret is kept, how a file is shown to a visitor
and who may see it, bytes nobody attached, replay, every limit. This
is a design of its own, after the engine.

**The owner's ruling on finding 4 (2026-12-22):** no event of the
engine's. "the server can also use any js to the client to be ran
immediately": a page from the server may carry JavaScript that runs
when the page is put in place, so scrolling to the newest message or
moving the focus is said by the render that knows it happened. After
the developer's own call, the code after `await` does it; for a
change nobody on the page asked for, the browser's own
`MutationObserver` remains. Open: how such a script is told from the
signals script (which only declares), whether it runs at every page
that carries it, and, with pages as strings, that its text is one the
build compiled, as a handler's is. To pin beside it: a signal's
assignment has redrawn the page before the next line runs.

The shape, the owner, same day: "We would use something closer to
datastar. A server method for sending the html and a server method for
sending the js separately". So a render's answer is not one string
with a script in it: the markup is sent by one method and JavaScript
to run by another, as Datastar's patch-elements and execute-script
events are. The methods' names, whether a signal's value has a third,
and what a render that returns a plain string means are open. It
helps the build: the argument of each method is the text to read, so
it no longer has to take every string of a handler file for a page.

**The owner on three open points (2026-12-22).** Whether a read
called from the browser changes the address bar and what the back
button does: "Maybe this is business logic?" Whether the query string
is part of a page's identity: "same". So the engine does no navigation
of its own: a link is the browser's (a new document, every signal
anew), a read by `operation` puts its answer in place and touches no
address, and a developer who wants the address to follow writes
`history.pushState` in their own code. The address then leaves rule 0:
a page that arrives is always for the document that asked. On whether
the build rewrites the markup or only reads it: "Whatever we do needs
to work for all future languages". That rules out a rewrite of each
language's source and a tagged template (few languages have one). To
test: the server, which is one program for every language, rewrites
the rendered markup on its way out. There the bytes still tell the
developer's `{{` from a visitor's (the encoder wrote that one as an
entity), which the browser erases before the engine can look.

**How the server changes a signal (the owner, 2026-12-22: "Yes this
seems fine").** `sig x = ...` sets the value once, when the signal
first appears (and again after it went and came back, or in a new
document). After that a page that arrives never changes it; the
server changes it only by `signals({ x: ... })` in a render's list.
The browser assigns it whenever it likes, with no trip to the server:
that is what it is for. A read's render may not send a signal that
the browser's code assigns (refused by the build): a live page's
re-render would undo what the person did. This replaced rule 3 of
the morning's "When the server's page arrives" ("kept unless the server's value
changed"). Explored first in 25 places of the 33 features: the old
rule went wrong in 12, in silence and set off by other people; this
one in 4, each a line left out of a render, the same every time. What
it gives up: a value that both the person and the server move (a
wizard's step an approver moves), written by hand in four lines where
it is needed; a `sig` marked to follow the server can be added later
without changing what today's code means. For the guide: change the
signal first and dispatch second for a thing that should feel instant,
and do not send that value back from the write's own render (two fast
presses would show the first answer's number for a moment).

Left to the developer by each agent's own advice, to be said in the
guide: no list in the browser (a repeating group is the server's rows;
dependent options are all rendered and hidden, and Safari does not hide
an `<option>`); a draft lost when its record is deleted or changed by
another (a tombstone; the version taken at the first keystroke, not at
the save); presence needs a table and a cron; a live page's 65,095
bytes beside the pattern of every row's details rendered hidden.

Where the design file was silent, by all three: the encoder's name; how
a live page's stream is opened; whether the signals script may hold
`let` and statements, and when they run; whether `event` is there in a
handler; when the redraw happens; whether the query string is part of
a page's address (if it is, every filter, sort and page is a navigation
that ends every signal); how long until `"unknown"`; the id of an
operation with no record. Where it contradicts itself: the sections
before "Pages as strings" still name signals by their element's id
(refusal 3), and hide each declaring element at the first paint where
point 8 hides the page.

Each refusal of the build fired on first drafts, 37 times in all, most
often a `${ }` in a handler (11) and an input without its
`value="{{ }}"` (5); every one was a real mistake. None caught the
bugs above.

The write-ups, with the code of every feature, are not in the
repository.

## What the third experiment found, 2026-12-22 (pages as strings, run)

The shop's pages as strings in real TypeScript render functions, a
build that only reads them, the engine matching each piece by its
text, under a strict policy. In `kissly-light-state-experiment-3`,
outside the repository. Rerun by the reviewing session: build 83 of 84 checks,
browser 100 of 112, the rest marked as findings. 6.5 KB gzipped for
this app; the engine's first pass on 1,020 elements, 290 bindings and
144 handlers 1.6 ms; the same page arriving again about 11 ms.

It works: every page, rules 0 to 6, the mirrored control, a name
declared twice refused at load, a handler assembled at run time never
run, no raw `{{` in any frame, positions exact inside a literal with
holes. Two things do not hold as designed:

1. **Point 6 is wrong: `esc` cannot keep a visitor's `{{ }}` from
   being read as ours.** The browser decodes an escaped brace before
   the engine sees the page, so a product named `{{quantity}}` showed
   the quantity. No code of the visitor's runs (only text the build
   compiled has a function), but their text is replaced by a signal's
   value. A page that is only read cannot say which braces were the
   developer's.
2. **Point 1's policy is noisy: Chromium reports every `on<event>`
   attribute when it is parsed,** not when it would run, and again
   when the morph sets it: 144 console errors a load on the large
   page. Nothing of the visitor's runs, which is the point of the
   policy; the reports cannot be stopped by the engine. Allowing the
   compiled handlers by hash (`'unsafe-hashes'`) silences them, and
   then a handler runs natively, and wrongly, when the engine did not
   load (`body = this.value` assigns `document.body`).

Both come from the build only reading. A build that rewrites the
literal (the handler to a `data-` attribute naming its function, the
`{{ }}` to a marker) has neither, and needs a rewrite per language of
the server. That choice is the owner's.

Smaller: every literal of every handler file is read, so a `{{` in an
e-mail's text is taken for ours; a backslash in client code is eaten
by the TypeScript string; a first value is JSON only; with no engine
loaded the page shows raw `{{ }}` (against "The first paint"); the
policy also refuses the inline `<style>` and `<script>` the example's
pages have today; the commit number, address and session have to be
written onto the page by the framework. Not run: Firefox, Safari, SSE,
select, radio, `<details>`.

## The advisers' fourth round, 2026-12-22: how a render's answer travels

Ten questions, options and no recommendation, to the architecture
chat and to two Opus agents taking TigerBeetle's and the Zig founder's
points of view (simulated). Where all three agree:

- **A page's one commit number cannot be what discards an answer.**
  A write's answer and the live re-render of the same commit come over
  two connections in either order, and a newer page throws away the
  write's `js` and `signals`, which are instructions, not a picture.
  A read of one table is thrown away for a write to another. And the
  server's counter (`Commits`, in memory) starts at zero at each
  start, so after a deploy an open page discards everything until the
  new count passes the old. Asked for: compare per swapped element,
  with the server's start beside the number; never drop a call's `js`
  and `signals` for a commit number.
- **The promise rejects when the server answers that it failed**, not
  only when it cannot reply: `await operation.save(...); box.value =
  ""` otherwise runs after a failed save and erases what was typed.
  The reason and the failure's reference go with the rejection; no
  notice is appended to the page (today each failure appends another).
  This would have changed the owner's ruling on finding 1; his to rule.
- **The first load folds the list into the one document** (signals as
  first values, `js` as inert data the engine runs once loaded). A
  live page's first event then repeats it: the engine skips an answer
  whose checksum is the last one it applied, which also stops `js`
  running again at each reconnect.
- **One whole answer, applied whole**, the same format for a call and
  a live event; "unchanged" is the whole encoded list.
- **A route that declines stays as it is**; validation that needs a
  message is `handle`'s, with a status. The example's
  `create_collection` refuses an empty name in its route and is wrong
  by this.
- **Of two reads of one operation from a page, only the later one's
  answer is applied.**
- **The order of dispatch is in the CALL** (`ctx.dispatch`, null for a
  worker, a cron, a re-render), so the failure record holds it and
  replay stays exact; a visitor's claim, never authority; it orders
  one tab only, so a draft across tabs needs a row's version.
- **A signal's assignment redraws at once**, the bindings that read it.
- **The server's pass over rendered markup is sound only as a real
  HTML tokenizer over a strict subset that refuses the rest**, checked
  against the html5lib tokenizer tests and by a fuzzer that compares a
  browser's parse before and after. No simpler way for every language
  was found by any of them.

**Against `decision-teapot.md` (the owner asked, 2026-12-22).** The
advisers were not given that decision, and on one point their answer,
and the reviewing session's, breaks it. "The promise rejects when the server
answers that it failed" makes the outcome reach the developer's code
as well as the page: two signals for one fact, and a status by another
name. By the teapot the promise means what 200 means: the server
produced an answer and it is on the page, not that the operation
succeeded. So the ruling on finding 1 stands as it was: resolved
whenever an answer was applied, the framework's failure page included;
rejected only when no answer came, where there is no page. The
advisers' case (`await operation.save(...); box.value = ""` erasing
the text after a failed save) is code deciding by an outcome in the
browser: what follows from an outcome is the render's to send
(`signals({ body: "" })` from the status that saved). After `await`
goes only what is true of any answer, such as a button enabled again.
For the guide. What the teapot does take from the round: the
framework's notice for a failed call is one place on the page,
replaced, never appended again.

Where they split:

- **Typing while a save is in flight.** The chat: the developer's.
  The Zig view: no render may send a signal the browser assigns.
  TigerBeetle's: the engine keeps, per signal, the dispatch counter at
  its last assignment by the browser, and an answer to an earlier call
  does not overwrite it.
- **The handler's spelling.** The Zig view: `data-on-click` in the
  source; the native `onclick` under a policy that forbids it is what
  the pass is rescuing. The others kept the native spelling.
- **"No reply".** The chat: 30 s, provisional. The other two: derived
  from the server's own bounds, which first needs a deadline on a whole
  request (today only a CALL has one, 5 s), or the browser gives up
  while the server commits and a second press makes a second record.

**Settled from the splits (2026-12-22).** Text typed while a save is
in flight is not the framework's: an explicit `signals({ body: "" })`
means that and nothing less, and an engine that set it aside for
something typed since would make the render's word depend on the
browser's history. For the guide: empty the box in the handler as the
call is made (`operation.send_message(id, { body }); body = ''`; the
call took its data), and choose that or the server's confirmation
knowing what each loses. The handler's spelling: the owner, "Yes keep
on click": native `on<event>` in the source; the server's pass turns
it into a `data-` attribute before a browser sees it, so the policy
has nothing to report.

Found on the way, in the server: a live stream re-renders the request
it was opened with, so a filter applied by `operation` on a live page
is undone at the next commit; an open page after a deploy calls with
the old shape and is declined in silence (asked for: the build's
fingerprint on the page and on each call, a mismatch answered with a
reload).

## What the fourth experiment found, 2026-12-22: the server's pass, run

One forward pass over the rendered markup in the server, before it is
sent: a handler attribute becomes a `data-` attribute, the
developer's `{{ }}` a marker, the page's commit number and session are
written onto `<html>`. In `kissly-light-state-experiment-4`, outside
the repository; a state machine of about 60 states after HTML's own
tokenizer rules, written to be ported to Zig, every state bounded.
Rerun by the reviewing session, with a seed of its own for the fuzzer.

- **Both findings of the third experiment are closed.** No policy
  violation and no console error under the strict policy, at load and
  at every arriving page; with no engine and no policy nothing runs
  natively. A visitor's `{{x}}` stays their text in nine hostile
  spellings in thirteen places each.
- **The encoder must escape `}` as well as `{`.** With `{` alone, a
  developer's stray `{{` is closed by a visitor's `}}` and their text
  becomes an expression (7 of 1,500 generated fragments in the
  reviewing session's run). With both: none.
- **The pass and Chromium's parser never disagreed dangerously**: in
  4,500 generated fragments and 70 named attacks, the browser had no
  handler and no binding the pass did not make. Harmless
  disagreements: inside `<noscript>`, an unclosed HTML child of
  `foreignObject`, duplicate attributes.
- The copied morph is unchanged. The same 1,020-element page arriving
  again takes 5 to 6 ms (10 before); the pass 0.6 ms in node, 9% more
  bytes, 1.6% gzipped; the engine 6.6 KB gzipped.
- **Each language's SDK gives the encoder for markup and the encoder
  for a script, nothing else.** The build still reads each language's
  literals, to compile the pieces and to refuse a server value inside
  a handler or a `{{ }}`, which the pass cannot see.
- It asks of the developer's markup: data through the encoder, in
  quoted attribute values; handlers quoted; a signals script before
  the place that shows its value. Without the engine a bare signal
  and a control show the server's value and an expression shows
  nothing.

Not done: the html5lib tokenizer tests the advisers asked for, the
strict subset that refuses what it does not accept (this pass follows
foreign content where they would refuse it), Firefox, Safari, SSE.

## The second review of the travel design (2026-12-22)

The first travel design gave every answer the commit number it read
and the server's start, and judged "older" per swapped element. The
three advisers (the chat, and the two simulated views) read it with
the teapot decision in the brief. All three found the same fault and
the design was changed.

- **Commit numbers cannot order answers in a browser.** A write's
  markup shows what its prefetch read, so stamping it with its own
  commit is false; two reads of one commit differ (a filter typed
  quickly); an older answer for a parent overwrites a newer child; a
  server's start says "another", not "later". Changed: no commit
  number and no start reach the browser. A stream's events apply in
  arrival order, only a stream redraws what it drew, and the later of
  two calls of one operation and id wins.
- **Signals and script of a superseded read are as stale as its
  markup.** Changed: such an answer is ignored whole.
- **A live page's whole document as an event would never apply** (no
  id on `<html>`). Changed: a whole document replaces `<body>`.
- **Two html items next to each other were merged by the event's
  format.** Changed: each item begins with its kind, `+` continues.
- **The JSON of `js` and `signals` was not checked before the
  commit.** Changed: a small validator, before any write.
- **A reload on a build mismatch loses typed text and can loop.**
  Changed: a notice, and the person reloads.
- **A route that declines, asked by the engine, is an answer** (the
  teapot), not `NoReply`. Changed: a notice.
- **Replacing a stream raced the four-a-visitor limit.** Changed: a
  stream is keyed by visitor, page and operation and replaced in one
  tick.
- **The build's digest did not cover the engine's bytes.** Changed: a
  digest of the engine's file, new.
- **The 20-second bound was not a proof.** Changed: a server deadline
  of 10 s before the last CALL; the engine's 30 s is a policy, and
  stops once a response begins.
- **Order of work.** The chat: prove in a browser what applying an
  answer means before fixing the wire. Taken as step 0.

Not taken: moving the markup's rewrite into the build ("every
language" excludes a source rewrite); dropping the order of dispatch
from the CALL (the owner ruled the server knows it); one JSON value
per event in place of lines (the lines keep markup readable in a
browser's tools and cost less of the 64 KiB).


## The fifth experiment: the travel design in a browser (2026-12-23)

The whole of `client-travel.md` as a node stand-in for the server and
an engine, in Chromium: 83 browser checks, a model test of the
arrival rules (5,000 runs, seven planted faults caught). Held: one
event per answer applied whole or not at all; the policy with no
violation anywhere; the filter typed quickly, in all six orders;
`js` of a live render once per distinct answer across ten reconnects;
one failure notice; about 4 ms to apply an answer on 1,020 elements.
The engine is 10.5 KB gzipped (6.6 before streams and the rules).

What it changed in the design:

- "The earlier of two calls is ignored" also dropped writes' answers
  (2,434 in 5,000 runs). Now reads only.
- Keyed by operation and id, a detail pane showed the older of two
  choices. Now by operation.
- A stream's elements must be its own from the moment it is asked
  for, a live document's from the load; a call's markup for an
  element around a live part had no rule. Now not applied.
- A whole document is the only markup item of its answer.
- Leaving `<head>` alone lost the title. Now the title is set.
- A stream ended without the terminating chunk logs an error in the
  console at each end. Now the chunk is sent.
- A response that ends without a whole event is `NoReply`.
- A later item's target can be removed by an earlier item of the same
  answer: checked at its turn.
- Chromium sends a request again, a POST too, when its connection
  closes before any reply. Not remembered by the framework: the
  server always answers what it has read, and an operation that must
  not run twice says so with the order of dispatch.

The owner, asked whether "every language" excluded a rewrite of
source by the build: "We can rewrite files. Continue with the rules
ensure we are staying pragmatic". The server's pass is dropped for a
rewrite of the project's literals by the build.

## The sixth experiment: the build's rewrite, run (2026-12-23)

Throwaway, outside the repository. The build's rewrite of a project's
string literals, in place of the server's pass over markup.

What held: 118 of 118 rewrite cases; 3,078 attack pages, in which a
visitor's text tries to become a marker, none dangerous; the pages a
browser builds from the rewritten literals the same as from the
fourth experiment's pass. The server's part falls from a pass over
the page (493 µs) to one appended element (18 µs).

What it settled: the markers (a comment pair around text, an
attribute for an attribute's value, one for a handler); a literal is
markup when it holds a tag, a comment or a doctype, or sits in a hole
of one, and is not known SQL; the build writes the engine's script
element after `<head>`.

## The advisers' sixth round, 2026-12-23: four build questions

The same three advisers, two of them simulated. Asked without a
recommendation.

1. A query parameter passed on by `route` unchanged: one trip? All
   three: yes, narrowly (`req.params.q`, or with a literal default).
   The TigerBeetle view found the server and the sidecar read a query
   string differently; one reader, tested across both, came first.
2. Which writes state their rows? All three: every write but a plain
   one-row INSERT. Two of three: refuse REPLACE, whose count cannot
   see the rows it deletes (measured: two rows deleted, 1 reported).
   Chosen: refused, the owner's to change.
3. SQL in which quotes? All three: every form, one reader.
4. How a project names its own files. Split: a directory and
   `asset("app.css")` (the chat); a directory and the plain path
   `/assets/app.css`, rewritten by the build (TigerBeetle's view); a
   file of declarations and a generated `asset()` (Zig's view). All:
   the address holds the digest, served from the binary; files named
   in a stylesheet resolved by the build; no bundler, no compression;
   a bound as a build error.

The owner, asked to pick on 4: "Use your own judgment and don't ask
me for feedback. Just continue." Chosen, the owner's to change: the
`assets/` directory and the plain path, rewritten by the build. No
function to learn, and it is the rewrite the build already does for
markup. A file not there is a build error where it is named. Its
cost: a path put together at run time is not rewritten, and is found
in development, not by the build. Bounds: 4 MiB a file, 16 MiB in
all.

Questions 1 to 3 were built at once (`build-sql-rules`).

## The audit of the fixes, 2026-12-23: patch or primitive

The owner, after two review rounds on each branch: "Make sure that
for all the problems we found, we implement the most primitive
fundamental fix that would make it impossible instead of just
implementing a patch job." An audit of each branch's fixes followed.

The build: the JavaScript side was fixed at the root (the generated
file is parsed by node on every build). The markup side was still a
hand model of the browser's tree builder, patched where a review had
found a disagreement, and the audit built four more inputs that
passed: CDATA inside svg, `<xmp>` inside `<select>`, a regular
expression after `if (...)` that put the hand reader of TypeScript
out of step (the project was then judged not to use the client: no
copy, no error), and a text binding in a table that opens in another
literal. The fixes, built on `client-build`: raw text must be safe
under both of the tokenizer's readings wherever it sits, so the tree
need not be modelled; the handler files are read by tree-sitter's
TypeScript grammar, not a hand lexer; the fuzzer's oracle is a real
HTML parser (parse5), not the code under test.

The server: admitting a request in more than one place, and a parsed
request held as loose fields, were what made the pipelining crash
and the ignored `Connection: close` possible. Built on
`client-server-answers`: a request is admitted once, at the
boundary; one parsed request, one place that decides keep-alive.

## The advisers' seventh round, 2026-12-23: three questions the audit left

Asked of the same three (two simulated: the Zig founder's view,
TigerBeetle's view from TIGER_STYLE; and the architecture chat).

1. The signals script is read twice, by the build and by the engine,
   with a copy of the engine's reader in the build to keep them in
   step. All three: the build rewrites the script into its table
   (`data-k-s="N"` and the first values as JSON), and the engine runs
   `JSON.parse` and nothing else. Deleted with it: the engine's
   reader, its copy in the build, the lookup of a script by its text.
   TigerBeetle's view adds: the engine checks the number of values
   against the table's count for N. Chosen.
2. Which files hold a page, and whether a project "uses the client",
   are guessed today (the handlers' directory; a switch set by what
   the strings look like). Two of three: read the import closure of
   the files that hold a render, drop the switch, one set of names
   for checking and compiling. A string with `{{x}}` in the closure
   that names no signal is a build error whose help is to move it to
   a file no render imports. The chat disagreed: reachability does
   not say which strings are markup; it would have the developer mark
   them, `html(\`...\`)`. Chosen, the owner's to change: the import
   closure. It adds nothing to learn, and the mark is a new piece of
   syntax, which is the owner's to add. If the closure's refusals
   turn out to hit ordinary strings, the mark is the next step.
3. Markers are not authenticated: markup that reaches a page
   unescaped can name a compiled handler. All three: no per-visitor
   token now. It needs a protocol field, a secret and a rewrite of
   every answer, for a hole that needs an escaping bug first, and it
   does not stop an attacker changing the attributes a real handler
   reads. Instead: the table records each marker's event and tag (and
   each binding's kind) and the engine refuses a marker that does not
   match; the build refuses a marker a developer wrote; operations
   authorize every action whatever the browser sent (they do). The
   remaining risk is written in the guide in step 6. Chosen.

The simulated advisers corrected the brief: the build's copy of the
engine's reader is run on every script and a disagreement refused,
so it was not "kept in step by hand"; the engine finds a page's
script by its names and whole text, so today every page carries the
code as a key; and a signals script, like a marker, can be added by
injected markup, so question 3's check covers it too.

Questions 1 and 2 are built after the audit's round lands on
`client-build`; question 3's check with them.
