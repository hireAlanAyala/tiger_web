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
