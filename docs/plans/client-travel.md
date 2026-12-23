# How a render's answer travels: from the handler to the page

The design of the path that `client-light-state.md` leaves open: what
a render's list is on the wire, what the server does to it, what the
browser is sent for a navigation, a call and a live event, and what
the engine does on arrival. Written 2026-12-22 from the code as it is
(protocol 16); the facts it rests on are cited where they bind. It
follows `docs/internal/decision-teapot.md`: every answer is 200, the
page is the channel, no status reaches the developer's code.

Not built. To be reviewed by the advisers before any of it is.

## The shape, in one paragraph

A render returns a string or a list of `html`, `js` and `signals`.
The SDK encodes the list as items in the handle answer. The server
checks the items, runs its pass over the markup, and sends one of
three things: a document (a navigation), one event on a response that
ends (a call), or one event on a stream (a live page). The event is
one server-sent event named `kissly`, so an answer is applied whole or
not at all. The engine applies its items in order, in one step.

## 1. The handle answer (sidecar to server), protocol 17

Today the page is "every remaining byte" after the dispatches, with no
length and no type (`sidecar_answer.zig`). It becomes a list:

```
... status, session, writes, dispatches, as today ...
[item_count : u8]                 0 .. items_max
per item:
  [kind : u8]                     1 html, 2 js, 3 signals
  [len  : u32 BE]
  [bytes]
```

Nothing follows the last item.

- **html**: markup, as the render wrote it.
- **js**: one line of JSON, `{"code":"...","values":{...}}`. The code
  is the text the developer wrote, which the build compiled; the
  values are data.
- **signals**: one line of JSON, an object of names to a boolean, a
  finite number or a string.

A render that returns a string is a list of one `html` item. A render
that is not run (a cron's run, a submitted operation) has no items.

**`items_max` is 16.** What it bounds: the server's loops over a list
and the engine's. Why 16: a render sends a picture, an instruction or
two and a few values; the 33 features written against the design never
needed more than three. An excess is refused by the SDK where the list
is encoded, naming the render; the server refuses the answer as a
violation.

**The server's checks**, before any write is applied, refusing the
answer whole:

- the count, each kind, each length inside the answer, nothing after;
- a `js` or `signals` item holds no CR, no LF and no `<`. The first
  two would end its line in the event and let it forge another; the
  third would end the inert script it is folded into in a document.
  Every SDK writes its JSON with `<` as `\u003c`, which `value` has
  to do already. The server does not parse the JSON: the engine does, and
  a text that does not parse is the SDK's bug, said in development;
- the items fit where they are going (section 4).

The operation context of a CALL grows by the order of dispatch
(section 6): 72 bytes become 92.

## 2. The server's pass

One forward pass over each `html` item, as the fourth experiment ran
it and as the advisers held it to:

- A tokenizer after HTML's own rules, over a strict subset. Markup
  outside the subset refuses the answer (`failed`, recorded, kind
  application, with the place): unquoted attribute values, a
  duplicated attribute, foreign content that holds a handler, a `{{`
  in a comment, NUL, any script but `type="kissly"`, an attribute in
  the framework's own `data-k-` names.
- A handler attribute becomes a `data-k-` attribute; the developer's
  `{{ }}` becomes a marker; a visitor's braces, written by `esc` as
  entities, are left.
- On a document it also writes the answer's stamp onto `<html>`,
  the engine's script into `<head>` and the folded items before
  `</body>` (section 3).
- It runs twice per answer, with no allocation: once to measure, before
  any write is applied, so an answer that will not fit or is refused
  changes nothing; once to write, straight into the response's buffer.
- It is a pure function of the sidecar's bytes. The failure record and
  the live comparison hold those bytes, not its output, so replay
  compares what the handler said.

Its tests: the html5lib tokenizer fixtures for the states it has; a
fuzzer (registered in `fuzzers.zig` and CFO) on generated markup,
asserting every `on<event>` is gone, every marker is one it wrote, the
output's size is within the bound it computed; and a browser run that
compares the parse before and after.

## 3. What the browser is sent

Every answer carries a **stamp**:

```
<start> <commit> <build> <sum>
```

- `start`: 16 hex digits, drawn at random when the server starts. The
  commit counter is in memory and starts at zero at each start
  (`Commits`, storage.zig), so a commit number means something only
  beside the start that counted it.
- `commit`: the counter at the state the answer shows. For a read, the
  counter when its rows were read (`slot.reads_counter`; today it is
  kept from the first run when a one-trip guess falls back to two
  trips, and must be taken again at the second). For an operation that
  wrote, the counter after its commit.
- `build`: the project's build digest (`App.build_digest`), 32 hex.
- `sum`: the checksum of the answer's items as the sidecar sent them,
  32 hex (today `checksum(html)`, the same function over the list).

### A navigation

No `Kissly-Request` header. One HTML document, Content-Length, as
today, with:

```
<html data-kissly="<stamp>" [data-kissly-live]>
<head><script src="/kissly-<build>.js"></script> ...
...
<script type="kissly-answer">
js {"code":"...","values":{...}}
signals {"message":"Saved"}
</script></body>
```

- The `html` items, in order, are the document.
- The `js` and `signals` items are folded into one inert script, a
  line each, in the list's order. The engine applies them once it has
  filled the page. A script of a type the browser does not run is not
  subject to the policy.
- `data-kissly-live` says the operation is live; the engine opens its
  stream (section 5).
- The pass writes the engine's script element. The developer writes
  none: its address holds the build, so it can be cached for ever and
  never be an old engine on a new page.
- A header is added: `Content-Security-Policy: script-src 'self';
  object-src 'none'; base-uri 'none'`. Styles are not restricted.

### A call

The engine's request (section 6) carries `Kissly-Request`. The answer
is one event on a response that ends, as a Datastar request's is
today:

```
event: kissly\n
data: at <stamp>\n
data: html <a line of markup>\n
data: html <the next line>\n
data: js {"code":"...","values":{...}}\n
data: signals {"message":"Saved"}\n
\n
```

- One event: a response cut short delivers nothing, so markup never
  arrives without the signals and script sent with it.
- A line's first word is its item's kind. Consecutive `html` lines are
  one item; a `js` or `signals` line is one item.
- Server-sent events stay because the stream is one, the framing is
  written and tested (`sse.zig`), proxies know the content type, and a
  browser's tools show each event.
- An answer with no items is the `at` line alone.

### A live event

The same event, as one chunk of the stream, as a Datastar event is
today. Heartbeats, the refusal with `retry:`, the lifetime and the end
without a terminating chunk are unchanged.

"Unchanged, so not sent" compares `sum`: the whole list, where it was
the page.

### The framework's own answers

- **A failure**, to a call: the event, with one `html` item, the
  notice, whose element has the id `kissly-failure` and no handler.
  The engine keeps an empty element of that id at the end of `<body>`
  unless the page has one; the notice is swapped into it, so a second
  failure replaces the first, and a developer who wants it elsewhere
  places an element of that id. To a navigation: the document, as
  today. The three outcomes and the reference are unchanged.
- **A build that is not the page's**: section 7.
- **An address no route takes, a route that declines**: as today (a
  plain answer, the connection closed). The engine has no event to
  apply and rejects the promise.

## 4. Sizes

The budgets are today's, less the new header, measured on the pass's
output:

| Going to | Buffer | Holds |
|---|---|---|
| a navigation | one large buffer, 131,072 | the document and its headers |
| a call | one large buffer, 131,072 | the event and its headers |
| a live event | the connection's, 65,536 | the event and its chunk |

An answer over its budget is refused before a write is applied, as a
page is today. The pass's growth is bounded per attribute and per
marker, computed and asserted. A line break in markup costs the
event's prefix on each line, as today (`data: html `, 11 bytes, where
`data: elements ` was 15).

`/kissly-<build>.js` is the engine and the project's compiled pieces,
embedded in the project's server when it is compiled and sent from
the binary's own bytes with `Cache-Control: public, max-age=31536000,
immutable`. It is the one file the server serves. The build refuses a
project whose file passes 1 MiB.

## 5. A live page's stream

- The engine opens it: on a document stamped `data-kissly-live`, a
  GET of the document's own address with `Kissly-Request`. Any engine
  GET of a live operation is a stream; there is no second header.
- A page has at most one stream per live operation. A call of that
  operation from the page (a filter, a sort) closes the stream and
  opens one with the call's request; its first event is the call's
  answer. So a live page that is filtered stays filtered at the next
  commit, where today the stream would re-render the request it was
  opened with.
- A stream that ends is opened again with the same request, after the
  wait the server gave or a second. Its first event repeats what the
  page has; the engine skips an event whose `sum` is the last it
  applied from that stream, so a `js` item does not run again at each
  reconnect, and the first event after a navigation repeats nothing.
- A re-render is made for one viewer and carries no order of dispatch.

## 6. A call

`operation.<name>(id, data)` is an ordinary request to the operation's
route, which the generated client knows from the manifest: the method,
the path with the id in its place, `data` as the JSON body, or for a
GET as the query parameters the route declares (flat values; a key the
route does not declare throws in the browser before anything is sent).

It carries:

```
Kissly-Request: <page : 32 hex> <order : decimal>
Kissly-Build: <build : 32 hex>
```

- `page`: drawn at random by the engine when the document loads.
- `order`: a counter from 1, taken when the call is made.
- The server reads them into the CALL's context (16 + 4 bytes), so a
  handler reads `ctx.dispatch`, the failure record holds it and replay
  is exact. Zero means no page: a worker's submission, a cron, a
  re-render, a navigation. It is not in the write-ahead log, which
  records writes.

**No reply.** The promise rejects with `NoReply` when the connection
fails, when the response is not an event, or after 30 seconds. Today
no number is provably longer than the server's own time: a request
waits for a slot and for the mutation turn without a bound. Section 8
gives the server a bound and derives the 30 from it.

## 7. The engine, on arrival

In one uninterrupted step, for one answer:

1. **Build.** If `build` is not the engine's own, reload the document
   and apply nothing. The server does the same check first: a request
   whose `Kissly-Build` is not the server's is answered with the `at`
   line alone, before any route runs, so an old page's call is never
   run as a new operation.
2. **The later read.** If the answer is to a read and a later call of
   the same operation from this page has already been applied, its
   `html` is dropped. A write's answer is never dropped.
3. **Each `html` item**, through the copied swap, element by element:
   an element is put in place unless the one in place came from the
   same `start` at a higher `commit`. A different `start` always
   applies. The engine keeps `(start, commit)` per swapped element id.
   A top-level element with no id, or whose id is not on the page, is
   not applied, and development says so.
4. **Each `signals` item**: every named signal is set. A name no
   script on the page declares is not set, and development says so.
5. **Each `js` item**: the compiled function of its code, called with
   its values. Code the build never compiled is not run. A function
   that throws is reported and the rest of the answer is still
   applied: a picture does not depend on a script.
6. The items are applied in the list's order; then the redraw; then
   the promise resolves.

`js` and `signals` are never dropped for a commit number: they are
instructions, not a picture.

## 8. A bound on a whole request

Its own step, after the path works. `request_deadline_ms` (10 s): the
most a request waits to be dispatched with its turn. Past it the
answer is the failure page, nothing applied. A request then ends
within the deadline and its CALLs (two of 5 s), 20 s; the engine's 30
is that and a margin, generated from the server's constants and
asserted at compile time.

## What changes in the code, in the order it can land

Each step passes the gates on its own. The Datastar path stays until
step 6 removes it.

1. **Protocol 17**: the list in the handle answer, the order of
   dispatch in the context; `html`, `js`, `signals` in the SDK; the
   server's checks. Until step 5 a list with a `js` or `signals` item
   is refused on the Datastar path.
2. **The pass**, in Zig, with its fixtures and fuzzer.
3. **The build**: tree-sitter in the tool; the pieces read from each
   literal and compiled; the refusals of `client-light-state.md`;
   `/kissly-<build>.js` generated and embedded.
4. **The engine**, with tests in a real browser. The gate fails where
   no browser is found; it does not skip.
5. **The server's three answers**: the document with its stamp, fold
   and policy; the call; the stream; the failure notice; the build
   check; the start id.
6. **The example and the template moved over; Datastar's path, its
   events and `Datastar-Request` deleted; the guides.**
7. **The request deadline.**

## Chosen here, the owner's to change

- The developer writes no script element for the engine; the pass
  adds it.
- The policy restricts scripts and leaves styles alone.
- The failure notice's place is an element with the id
  `kissly-failure`.
- A call of a page's live operation replaces its stream.

## Open

1. **owner**: a project's own files (a library, an image, a
   stylesheet). The server serves none, and the policy lets a page run
   scripts from its own origin only. Until this is settled a chart
   library cannot be loaded.
2. The server sends no compressed response; the engine is about 17 KB
   as written. Left to a proxy, or a compressed copy embedded beside
   the plain one.
3. A whole document as the answer to a call: what the copied swap does
   with `<html>`, `<head>` and `<body>`, to be run.
4. Native Zig handlers: a slot of theirs keeps no `reads_counter` and
   their render returns one page. They keep today's shape until a Zig
   render needs a list.
5. Firefox and Safari; the stream over a real proxy.
