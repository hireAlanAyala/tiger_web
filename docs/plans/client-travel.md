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
- every item is valid UTF-8 with no control byte but a line break in
  markup;
- a `js` or `signals` item is one line of valid JSON of its shape (a
  `signals` object of names to a boolean, a finite number or a string;
  a `js` object of a string `code` and an object `values`), nested at
  most 16 deep, with no `<`. A line break would end its line in the
  event and let it forge another; a `<` would end the inert script it
  is folded into in a document. Every SDK writes its JSON with `<` as
  `\u003c`, which `value` has to do already. The check is a small
  validator with no allocation, fuzzed: a write is never committed
  for an answer the browser cannot read;
- the items fit where they are going (section 4).

The operation context of a CALL grows by the order of dispatch
(section 6): 72 bytes become 92.

## 2. The server's pass

One forward pass over each `html` item, as the fourth experiment ran
it and as the advisers held it to. It is in the server, not the
build, because the build may not rewrite a language's source ("every
language"), and only the rendered bytes tell a visitor's brace from
the developer's.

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
  One implementation with two sinks, never two.
- It is a pure function of the sidecar's bytes. The failure record and
  the live comparison hold those bytes, not its output, so replay
  compares what the handler said.

Its tests: the html5lib tokenizer fixtures for the states it has; a
fuzzer (registered in `fuzzers.zig` and CFO) on generated markup,
asserting every `on<event>` is gone, every marker is one it wrote, the
output's size is within the bound it computed; and a browser run that
compares the parse before and after.

## 3. What the browser is sent

Every answer carries a **stamp**: `<build> <sum>`.

- `build`: 32 hex, the digest of what the browser depends on: the
  bytes of the engine's file (the engine, the project's compiled
  pieces, the routes of its operations). A handler edited without
  changing any of those leaves it as it was, and open pages with it.
  Today's `build_digest` covers the project file and the manifest and
  changes at every handler edit; this one is new.
- `sum`: the checksum of the answer's items as the sidecar sent them,
  32 hex (today `checksum(html)`, the same function over the list).

No commit number and no mark of the server's start go to the browser.
Section 7 says why none is needed.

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
  subject to the policy. The pass refuses a document that holds an
  element of that type of the developer's.
- `data-kissly-live` says the operation is live; the engine opens its
  stream (section 5). A live operation's document is held to a live
  event's size at the navigation too, so a page that loads is a page
  whose updates fit.
- The pass writes the engine's script element. The developer writes
  none: its address holds the digest of its own bytes, so it can be
  cached for ever and is never an old engine on a new page.
- A header is added: `Content-Security-Policy: script-src 'self';
  object-src 'none'; base-uri 'none'`. Styles are not restricted. The
  header reserve grows from 384 bytes to 512, and every budget and
  pinned test with it.

### A call

The engine's request (section 6) carries `Kissly-Request`. The answer
is one event on a response that ends, as a Datastar request's is
today:

```
event: kissly\n
data: at <stamp>\n
data: html <the first line of an item of markup>\n
data: + <its next line>\n
data: js {"code":"...","values":{...}}\n
data: signals {"message":"Saved"}\n
\n
```

- One event: a response cut short delivers nothing, so markup never
  arrives without the signals and script sent with it.
- A line that begins with a kind begins an item; `+` continues the
  markup above it. Items keep their boundaries, an empty item and a
  last line break included. CR LF and CR are sent as LF, as today.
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

Each is an answer: the promise resolves (the teapot).

- **A failure**, to a call: the event, with one `html` item, the
  notice, whose element has the id `kissly-failure` and no handler.
  The engine keeps an empty element of that id at the end of `<body>`
  unless the page has one, outside what any stream draws; the notice
  is swapped into it, so a second failure replaces the first, and a
  developer who wants it elsewhere places an element of that id. To a
  navigation: the document, as today. The three outcomes and the
  reference are unchanged. The development record loses its inline
  `onclick`.
- **A page of another build** (its `Kissly-Build` is not the
  server's): the notice, "This page is out of date. Nothing was
  changed. Reload to continue.", before any route runs, so an old
  page's call is never run as a new operation. Nothing reloads by
  itself: a reload would lose what the person typed, could loop
  behind a cache, and is a navigation, which the engine does not do.
- **An address no route takes, a route that declines**, asked by the
  engine: the notice, "This could not be done". (To a navigation: the
  plain answer, as today.)

## 4. Sizes

The budgets are today's, less the larger header reserve, measured on
the pass's output:

| Going to | Buffer | Holds |
|---|---|---|
| a navigation | the connection's 65,536, or a large one of 131,072 | the document and its headers |
| a call | the same | the event and its headers |
| a live event, and a live operation's document | the connection's, 65,536 | the event and its chunk |

A large buffer is borrowed only for an answer over the connection's
own, and reserved before a write is applied, as today. An answer over
its budget is refused before a write is applied, as a page is today.
The pass's growth is bounded per attribute and per marker, computed
and asserted. A line break in markup costs the event's prefix on each
line, as today (`data: + `, 8 bytes, where `data: elements ` was 15).

**The server serves the files compiled into it**, and no others: the
engine's file, and the files a project lists (a library, a stylesheet,
an image). Each is embedded when the project's server is compiled and
served at an address that holds the digest of its bytes, with
`Cache-Control: public, max-age=31536000, immutable`, straight from
the binary. No file is read at run time and no path is taken from a
request. How a project lists its files and names them in markup is
the owner's (Open 1). A file is at most 1 MiB: it is sent from memory
the binary already holds, so the bound is on what a page should make
a browser fetch, and a build that passes it is refused by name.

## 5. A live page's stream

- A stream is asked for by name: an engine GET of a live operation
  with `Kissly-Stream: 1`. The engine sends it for the document's own
  address when the document is stamped live, and for a call of a live
  operation. Nothing else opens one.
- The server keeps a stream's place by (visitor, page, operation). A
  request with the key of a stream that is open ends that stream in
  the same tick and takes its place, so replacing one never meets the
  four-a-visitor limit.
- A call of a page's live operation (a filter, a sort) is such a
  request: the page's stream is replaced by one with the call's
  request, whose first event is the call's answer. A live page that
  is filtered stays filtered at the next commit, where today the
  stream would re-render the request it was opened with.
- In the engine each stream has an instance number; an event from an
  instance that was replaced or closed is ignored.
- A stream that ends is opened again with the same request, after the
  wait the server gave or a second. The engine skips an event whose
  `sum` is the last it applied from that stream's key, so a `js` item
  does not run again at each reconnect and the first event after a
  navigation repeats nothing. The skip is exact because only the
  stream draws what the stream drew (section 7).
- A refusal for room carries `retry:` and no answer. The call's
  promise waits through the retries and rejects with `NoReply` when
  its time is up.
- When the page goes into the browser's back/forward cache its
  streams are closed; when it comes back they are opened again.
- A re-render is made for one viewer and carries no order of dispatch.
- A browser allows six connections to one origin over HTTP/1.1, and
  each stream holds one. A page of this design has one stream, or one
  per live part; six tabs still fill it, as they do with Datastar
  today (Open 5).

## 6. A call

`operation.<name>(id, data)` is an ordinary request to the operation's
route, which the generated client knows from the manifest: the method,
the path with the id in its place, `data` as the JSON body, or for a
GET as the query parameters the route declares. A query value is a
string; a number or boolean is written as JSON writes it; a key the
route does not declare, or a value that is not one of those, throws in
the browser before anything is sent.

It carries:

```
Kissly-Request: <page : 32 hex> <order : decimal>
Kissly-Build: <build : 32 hex>
```

- `page`: drawn at random by the engine when the document loads,
  never zero.
- `order`: a counter from 1, taken when the call is made; a page that
  reaches 2^32 calls makes no more.
- The server reads them into the CALL's context (16 + 4 bytes), so a
  handler reads `ctx.dispatch`, and the failure record and the call
  records hold it: replay is exact. Zero means no page: a worker's
  submission, a cron, a re-render, a navigation. It is not in the
  write-ahead log, which records writes.

**No reply.** The promise rejects with `NoReply` when the connection
fails, or when no response has begun within 30 seconds. Once a
response has begun the engine waits for it: a slow answer is an
answer, and rejecting it would invite a second press of a write that
was applied.

## 7. The engine, on arrival

What goes stale in a browser is a picture arriving after a newer one.
Four rules keep that from happening where the framework can know, with
no commit number in the browser:

1. **A stream's events are applied in the order they arrive.** They
   come over one connection, so that is the order the server made
   them in.
2. **What a stream draws, only that stream redraws.** The engine
   marks the elements a stream's events put in place. A call's markup
   for a marked element, or for one inside it, is not applied, and
   development says so. On a live page a write's render therefore
   says what happened with `signals`, `js` and elements outside the
   live part, and the live update shows the new state: the two cannot
   cross, whichever arrives first.
3. **Of two calls of one operation with one id, an answer to the
   earlier is ignored whole once the later's has been applied**: its
   markup, its signals and its script. (A filter typed quickly.)
4. **Every other answer is applied whole, when it arrives.** A
   write's answer is never dropped.

What this leaves, said in the guide: on a page with no stream, a read
sent before a write and answered after it shows the older state until
something asks again.

For one answer, in one uninterrupted step:

1. If `build` is not the engine's own, the engine applies the notice
   the answer holds and opens no stream again.
2. The `html` items, in the list's order, through the copied swap. A
   top-level element with an id replaces the element of that id. A
   whole document replaces the page's `<body>`, and its `<head>` is
   left. A top-level element with no id, or whose id is not on the
   page, is not applied, and development says so.
3. Then the `signals` and `js` items, in the list's order. A signal
   no script on the page declares is not set; code the build never
   compiled is not run; a function that throws is reported and the
   rest is still applied. Development says each.
4. Then the redraw; then the promise resolves. It resolves for every
   answer the engine finished with, an ignored one included.

Markup is applied before signals and script in every answer, so a
list means the same in a document, where the markup is the document,
as in an event.

## 8. A bound on a whole request

`request_deadline_ms` (10 s): the most a request waits before its
last CALL is sent, through every wait there is: for a slot, for a
sidecar's handshake, and for the mutation turn, before the first CALL
and after it (the second has no bound today). Past it the answer is
the failure notice, nothing applied. The engine's 30 seconds to the
start of a response is a waiting policy set beside that, the two CALLs
of 5 s and the kernel's limits, not a proof: a response that began is
waited for.

## What changes in the code, in the order it can land

Each step passes the gates on its own. The Datastar path stays until
step 7 removes it.

0. **A browser experiment** that settles section 7 before anything is
   fixed on the wire: a whole document as an event, the marking of
   what a stream drew, the four rules under answers arriving in every
   order, the fold, the notice's place.
1. **The rules of section 7 as one pure function** with a model and a
   fuzzer, in the engine's source.
2. **Protocol 17**: the list in the handle answer, the order of
   dispatch in the context; `html`, `js`, `signals` in the SDK; the
   server's checks and the JSON validator. Until step 6 a list with a
   `js` or `signals` item is refused on the Datastar path.
3. **The pass**, in Zig, with its fixtures and fuzzer.
4. **The build**: tree-sitter in the tool; the pieces read from each
   literal and compiled; the refusals of `client-light-state.md`; the
   engine's file generated, digested and embedded; a project's listed
   files.
5. **The engine**, with tests in a real browser. The gate fails where
   no browser is found; it does not skip.
6. **The server's answers**: the document with its stamp, fold and
   policy; the call; the stream and its key; the notices; the request
   deadline.
7. **The example and the template moved over**, run through a proxy
   that buffers, a restart and a deploy with old pages open; then
   Datastar's path, its events and `Datastar-Request` deleted; the
   guides.

## Chosen here, the owner's to change

- **What a stream draws, only that stream redraws** (section 7, rule
  2). It is what lets the browser hold no commit number. Its cost: on
  a live page a write's render cannot send markup into the live part.
- The developer writes no script element for the engine; the pass
  adds it.
- The policy restricts scripts and leaves styles alone.
- The failure notice's place is an element with the id
  `kissly-failure`.
- A call of a page's live operation replaces its stream.
- A page of another build is told so and reloads nothing by itself.

## Open

1. **owner**: how a project lists its own files and names them in
   markup.
2. The server sends no compressed response; the engine is about 17 KB
   as written. Left to a proxy.
3. Markup outside the pass's subset refuses the answer. A library's
   static HTML with an unquoted attribute is refused with the rest;
   whether the subset can let it through unread is to be tested.
4. Native Zig handlers keep today's shape (one page, no list) until a
   Zig render needs more.
5. Six connections to an origin over HTTP/1.1, to be measured with
   several tabs; a proxy that speaks HTTP/2 lifts it.
6. Firefox and Safari; the stream through a real proxy.
