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

## Pages as strings: how the build and the engine meet (the session's design, being tested)

The owner leans to pages staying strings in the handler's language,
and asked the session to work out what that leaves open. This
section is that; a third experiment tests it on real render
functions. Where it differs from the sections above, it is marked.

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

## What writing 33 features found (2026-12-22, syntax only, nothing run)

Three Opus agents each wrote the features of one kind of app (a shop's
admin, a live team tool, a forms site) with this document as their only
manual. 14 came out clean, 18 awkward, 1 impossible. Code nobody ran:
this finds where the primitive and this document run out, not bugs.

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
"Saved" or "Too long" is the server's, written once. This replaces
"The page after a write is the developer's to ask for" and "A message
such as "Saved" is a signal the developer sets" above. The call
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
re-render would undo what the person did. This replaces rule 3 of
"When the server's page arrives" ("kept unless the server's value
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

Where this document is silent, by all three: the encoder's name; how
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

## What the third experiment found (2026-12-22, pages as strings, run)

The shop's pages as strings in real TypeScript render functions, a
build that only reads them, the engine matching each piece by its
text, under a strict policy. In `kissly-light-state-experiment-3`,
outside the repository. Rerun by the session: build 83 of 84 checks,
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

## The advisers' fourth round (2026-12-22): how a render's answer travels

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
  This would change the owner's ruling of this morning; his to rule.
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
and the session's, breaks it. "The promise rejects when the server
answers that it failed" makes the outcome reach the developer's code
as well as the page: two signals for one fact, and a status by another
name. By the teapot the promise means what 200 means: the server
produced an answer and it is on the page, not that the operation
succeeded. So the ruling of the morning stands as it was: resolved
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

## What the fourth experiment found (2026-12-22): the server's pass, run

One forward pass over the rendered markup in the server, before it is
sent: a handler attribute becomes a `data-` attribute, the
developer's `{{ }}` a marker, the page's commit number and session are
written onto `<html>`. In `kissly-light-state-experiment-4`, outside
the repository; a state machine of about 60 states after HTML's own
tokenizer rules, written to be ported to Zig, every state bounded.
Rerun by the session, with a seed of its own for the fuzzer.

- **Both findings of the third experiment are closed.** No policy
  violation and no console error under the strict policy, at load and
  at every arriving page; with no engine and no policy nothing runs
  natively. A visitor's `{{x}}` stays their text in nine hostile
  spellings in thirteen places each.
- **The encoder must escape `}` as well as `{`.** With `{` alone, a
  developer's stray `{{` is closed by a visitor's `}}` and their text
  becomes an expression (7 of 1,500 generated fragments in the
  session's run). With both: none.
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
