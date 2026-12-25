# How a render's answer travels: from the handler to the page

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** Step 6 below is done.

The design of the path that `client-light-state.md` leaves open: what
a render's list is on the wire, what the server does to it, what the
browser is sent for a navigation, a call and a live event, and what
the engine does on arrival. Written 2026-12-22 from the code as it is
(protocol 16; 18 since, with the keep byte and each write's rows);
the facts it rests on are cited where they bind. It
follows `docs/internal/decision-teapot.md`: every answer is 200, the
page is the channel, no status reaches the developer's code.

Not built. Reviewed twice by the advisers, then run in a browser (the
fifth experiment, 2026-12-23), whose findings are in it. The owner,
2026-12-23: "We can rewrite files. Continue with the rules ensure we
are staying pragmatic". So the markup is rewritten by the build, not
by the server, and each rule below is the smallest that closed a case
the experiment showed.

## The shape, in one paragraph

A render writes its answer on `page`: `page.html`, `page.run` and
`page.sig`, one piece per call, in order
(`docs/internal/decision-render-writes-to-page.md`).
The build has already rewritten the markup in the project's literals.
The SDK encodes the list as items in the handle answer. The server
checks the items, reads no markup, and sends one of three things: a document (a navigation), one event on a response that
ends (a call), or one event on a stream (a live page). The event is
one server-sent event named `kissly`, so an answer is applied whole or
not at all. The engine applies its items in order, in one step.

## 1. The handle answer (sidecar to server), protocol 19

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

Each call on `page` is one item, in the order of the calls. A render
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
(section 6), in protocol 20: 72 bytes become 92.

## 2. The build's rewrite

The build finds the project's string literals already, for SQL and to
compile the client's pieces. It now also rewrites them, and the
handlers that run are the rewritten copy:

- `on<event>="..."` becomes an inert `data-k-` attribute naming the
  compiled function; a `{{ }}` becomes a marker naming its own; the
  engine's script element is written after `<head>`.
- A rewrite stays on its line, so a line number in an error or a
  stack is the source's.
- Only what the build marked is a binding. A visitor's braces are
  text whatever the encoder does, and markup that is not in a literal
  of the project (a library's, a database's) is shown and runs
  nothing: the policy stops its handlers, and development says so
  from the browser's own report of the violation.
- The build refuses what it cannot place: a handler or `{{` whose
  literal does not show whether it is in text or in an attribute, a
  server value inside either, the framework's own names (`data-k-`,
  `data-kissly`, `kissly-failure` as a handler's target, a script of
  type `kissly-answer`).
- An adapter for a language gives what it gives for SQL, the
  literals, and a way to run the copy (an output directory or a
  loader).

- A literal is markup when it holds a tag, a comment or a doctype,
  or sits in a hole of one that does, and is not one the build
  already knows as SQL. Every page is read the same way: there is no
  kind of project that "uses the client". The pages are the files a
  render reaches by its imports (`src/client_closure.zig`); in one, a
  `{{ }}` that reads no signal or function of its own file is refused
  (a mail's merge tag in a page is written `&#123;&#123;`; a mail
  template no render imports is not a page). The engine's tag is
  written, and an inline script refused, when the table holds a
  piece.
- The copy is written from the bytes the build read, beside the one
  that runs, and changes places with it only after the project's
  codegen succeeded: a build that stops leaves the copy and the
  client file that ran, which agree.
- A signals script becomes `<script type=application/json
  data-k-s=N>[...]</script>`: the first values the server sends, as a
  JSON list; its names, literal first values and code are the table's
  (client-light-state.md, "The signals script does not reach the
  browser").
- The markers: `{{x}}` in text becomes `<!--k:N-->first value<!--/k-->`,
  on an attribute `data-k-a-N=1` (the value is read by nobody: it ends
  the name, so that nothing after it in the tag is taken for its
  value), a handler `data-k-h-<event>="N"`. A
  visitor's text through `esc` can write neither a comment nor an
  attribute.
- A marker is the build's only where the build wrote it. The table
  says, for each handler, its event and its element's tag (`e`, `t`);
  for each bound attribute, its name and its element's tag (`n`, `t`);
  for each `{{ }}`, whether it is text or a part of an attribute's
  value (`k`). One handler text on two tags, or for two events, is two
  entries. In every mode the engine runs a handler only for a marker on
  an element of that tag for that event, binds an attribute only on an
  element of that tag, fills a comment marker only with a text entry,
  and binds nothing when two markers name one attribute of an element.
  So markup that is not the build's (a value sent without the encoder,
  a page of another program) cannot point a marker at a handler written
  for something else. What it can still do is repeat a marker where the
  build wrote one like it: an element of the same tag carrying the same
  handler's marker for the same event runs that handler, with `this`
  the foreign element. For most events that takes the visitor's own
  click or key. For the events a browser fires by itself (`error` and
  `load` of an image, a frame or media, `toggle`, the `animation*` and
  `transition*` events, `focus` with `autofocus`), it takes no gesture:
  a page whose own markup has `<img onerror="...">` and which sends
  markup it did not encode lets that markup run that handler at will.
  The same holds for a text's comment marker, which shows that
  `{{ }}`'s value wherever it is repeated. The engine builds no inert
  container for such markup; the encoder is what keeps it out.
- In development every entry says where its piece is written (`w`),
  and the engine counts the markers of each html item of an answer as
  the server sent it against the ones in the tree the browser made: one
  that went missing (its tag was dropped, as a `<caption>` outside a
  table; it is in a `<template>`) is reported with its piece. Not
  counted: the page a navigation loads, of which the engine has the
  tree and never the text.

The server holds no tokenizer and does not read markup. The sixth
experiment (2026-12-23) ran this: every check of the fifth still
passed; no visitor text became a binding or a handler in 3,078 attack
pages and 600 generated literals, with the encoder escaping both
braces, one or neither; a throw on line 17 reports line 17; appending
the script takes 18 µs an answer where the pass took 493.

What it cost, taken: without the engine a signal shows its first
value only when that value is a literal in the same file; a value
from the server, an expression and the changing part of a mixed
attribute show nothing. With no encoder at all (a developer's bug) a
visitor can copy a real marker and so run one of the page's own
compiled handlers, never code of their own: the policy held in every
case.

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
today: the `html` item, then one inert script the server appends:

```
<!doctype html><html><head><script src="/kissly-<build>.js"></script>
...
</body></html>
<script type="kissly-answer">
at <stamp> [live]
js {"code":"...","values":{...}}
signals {"message":"Saved"}
</script>
```

- A document is one `html` item, the only one of its answer: the SDK
  refuses a list with a document and other markup.
- The script is appended, so the server searches nothing. A browser
  places it at the end of the body. It holds the lines an event
  holds: the stamp, then the `js` and `signals` items in the list's
  order. A script of a type the browser does not run is not subject
  to the policy.
- `live` says the operation is live; the engine opens its stream
  (section 5). A live operation's document is held to a live event's
  size at the navigation too, so a page that loads is a page whose
  updates fit.
- The engine's script element is the build's (section 2). Its address
  holds the digest of its own bytes, so it can be cached for ever and
  is never an old engine on a new page.
- Two headers are added: `Content-Security-Policy: script-src 'self';
  object-src 'none'; base-uri 'none'`, and never `Cache-Control:
  no-store`, which would keep the page out of the browser's
  back/forward cache. Styles are not restricted. The header reserve
  grows from 384 bytes to 512, and every budget and pinned test with
  it.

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
today. Heartbeats, the refusal with `retry:` and the lifetime are
unchanged. A stream the server ends is ended with the terminating
chunk: the engine opens it again after a clean end too, and without
the chunk a browser logs an error at each.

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
the items as the sidecar sent them:

| Going to | Buffer | Holds |
|---|---|---|
| a navigation | the connection's 65,536, or a large one of 131,072 | the document and its headers |
| a call | the same | the event and its headers |
| a live event, and a live operation's document | the connection's, 65,536 | the event and its chunk |

A large buffer is borrowed only for an answer over the connection's
own, and reserved before a write is applied, as today. An answer over
its budget is refused before a write is applied, as a page is today.
A line break in markup costs the event's prefix on each
line, as today (`data: + `, 8 bytes, where `data: elements ` was 15).

**The server serves the files compiled into it**, and no others: the
engine's file, and the files a project lists (a library, a stylesheet,
an image). Each is embedded when the project's server is compiled and
served at an address that holds the digest of its bytes, with
`Cache-Control: public, max-age=31536000, immutable`, straight from
the binary. No file is read at run time and no path is taken from a
request. A project's files are those of its `assets/` directory, and
markup names one by its plain path, `/assets/app.css`: the build
rewrites the path, in a literal and in a stylesheet's `url()`, to the
address with the digest, and refuses a path whose file is not there,
where it is named. A path under `/assets/` that the build can see and
cannot rewrite (one with a `${}` in or beside it, a string that is a
part of one, one in code, in CSS outside a URL, or written with an
escape) is refused by the build too, so none is left to reach a
browser as written. Only a path the build cannot see is found in
development instead: one joined from strings none of which holds
`/assets/` whole, or made in the browser. A file is at most
4 MiB and a project's files 16 MiB in all: they are sent from memory
the binary already holds, so the bound is on what a page should make
a browser fetch, and a build that passes it is refused by name.

## 5. A live page's stream

- A stream is asked for by name: an engine GET of a live operation
  with `Kissly-Stream: 1`. The engine sends it for the document's own
  address when the document is stamped live, and for a call of a live
  operation. Nothing else opens one.
- The server keeps a stream's place by (visitor, page, operation). A
  request with the key of a stream that is open replaces it when its
  first event is sent: until then the old stream keeps its place and
  draws. The pair is never refused for the four-a-visitor limit: the
  old one is not counted for its visitor while a request replaces it.
- A call of a page's live operation (a filter, a sort) is such a
  request: the page's stream is replaced by one with the call's
  request, whose first event is the call's answer. A live page that
  is filtered stays filtered at the next commit, where today the
  stream would re-render the request it was opened with.
- In the engine each stream has an instance number; an event from an
  instance that was replaced or closed is ignored. A live call that
  is replaced before its first event has its promise resolved.
- The document's own stream and every reopening send order 0 in
  `Kissly-Request`: they are not calls.
- A stream that ends is opened again with the same request, after the
  wait the server gave, held to between 1 and 120 seconds (1 second
  when it gave none).
- A stream that gives no byte for 70 seconds is closed by the engine
  and opened again: the server writes to every stream each 30 seconds
  at least, a heartbeat when it has no event.
- An opening that fails (it ends without an event: refused for room,
  cut, an error; or an event is over the size the engine reads; or it
  was silent) is followed more slowly each time in a row: a second,
  doubled per failure up to 60 seconds, spread by a fifth either way,
  and never less than the server said. After two in a row the page
  says "This page is not receiving live updates." in the failure
  notice's element, and development says which stream. The line goes
  when the stream gives an event; after a silent opening, when it is
  heard from again after that event, since something that lets the
  first event through and holds the rest is silent every time.
- The engine skips an event whose
  `sum` is the last it applied from that stream's key, so a `js` item
  does not run again at each reconnect and the first event after a
  navigation repeats nothing. The skip is exact because only the
  stream draws what the stream drew (section 7), and because a sum is
  remembered only when all of the event's markup was applied: an
  event whose element was not on the page, or was another stream's,
  leaves no sum, and is applied when it is sent again. (A write once
  removed a live part before its stream's first event; a read then
  brought an old copy of it, and the page kept the old copy, taking
  the stream's render for shown.)
- A refusal for room carries `retry:` and no answer. The call's
  promise waits through the retries and rejects with `NoReply` when
  its time is up.
- When the page goes into the browser's back/forward cache its
  streams are closed; when it comes back they are opened again.
  Chromium and WebKitGTK take a page with a stream open. Firefox does
  not: it decides before `pagehide`, a request open counts against the
  page, and going back loads it again (Open 6).
- A re-render is made for one viewer and carries no order of dispatch.
- A browser allows six connections to one origin over HTTP/1.1, and
  each stream holds one. The server's four streams a visitor is
  reached first: a visitor's fifth live tab is not live, and two
  connections stay free for calls and navigations (Open 5).
- The engine's requests say `cache: 'no-store'`. Firefox holds a
  second request of an address until the first has ended, so without
  it a second tab of a live page had no stream.

## 6. A call

`operation.<name>(id, data)` is an ordinary request to the operation's
route, which the generated client knows from the manifest: the method,
the path with the id in its place, `data` as the JSON body, or for a
GET as the query parameters the route declares. A query value is a
string; a number or boolean is written as JSON writes it; a key the
route does not declare, or a value that is not one of those, throws in
the browser before anything is sent.

An id is what the server reads as one in a path: 32 lowercase
hexadecimal digits, with dashes anywhere among them. Anything else
throws a `TypeError` naming the operation before anything is sent, so
the id is always exactly the one segment it was written into: no
slash, no percent sign, and never `.` or `..`, which a URL resolves
away into another operation's path. The server matched no route for
such an id anyway; the engine now sends none. A query value that is
not well-formed text (a lone surrogate, which a URL would carry as
another character) throws the same way. A route whose path has a
second parameter (`:sub_id`) cannot be called from the engine yet: the
call throws.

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

**No reply.** The promise rejects with `NoReply` when a response ends
without a whole event, or when none has begun within 30 seconds. A
response that has begun and not ended is waited for: a slow answer is
an answer, and rejecting it would invite a second press of a write
that was applied. A response begins at the first byte of its body,
which the engine reads itself: the time is then the same in every
browser (Firefox gives a chunked response's headers only with its
first byte; Chromium gives them at once).

Every promise the engine hands out is made in one place and settled
by one function, from one list of the calls still open, so each has
exactly one end. A live call has one clock, the same 30 seconds: with
no response begun it has no reply and its stream goes on as the
page's; with one begun it is waited for, and has no reply if that
response ends without the answer. In development the engine checks,
after every change to a stream, that each open call still has
something that will settle it (a request under way, a wait, the
page's return from the back/forward cache), and says so and rejects
the call if not. A page that was told it is out of date opens no
stream, so its call of a live operation goes as a plain call and is
answered like any other.

**A request a browser sends twice.** Chromium sends a request again,
a POST too, when its connection closes before any byte of a reply:
once, and only a request that went out on a connection kept from an
earlier one. Firefox sends it again until it has been sent ten times.
WebKitGTK never does (Open 6).
The server never closes a connection whose request it has read
without answering it (the teapot), so this happens only when the
server or a proxy dies with the request in hand. Nothing of the
framework's remembers calls across that. An operation that must not
run twice says so in its own rows, with `ctx.dispatch`.

## 7. The engine, on arrival

What goes stale in a browser is a picture arriving after a newer one.
Four rules keep that from happening where the framework can know, with
no commit number in the browser. They are one pure function in the
engine, tested against a model (the fifth experiment: 5,000 random
runs, seven planted faults all caught), and searched through every
order of arrival of a small world with two streams, one drawing inside
the other (`packages/client/test/explore_test.js`, from the tenth
review's explorer; its bounds are at its end).

1. **A stream's events are applied in the order they arrive.** They
   come over one connection, so that is the order the server made
   them in.
2. **What a stream draws, a call does not touch.** A stream's
   elements are the top-level elements of its markup, by id, from the
   moment the stream is asked for (a live document's are its own from
   the load). A call's markup for one of them, for an element inside
   one, or for an element that holds one, is not applied, and
   development says so. On a live page a write's render says what
   happened with `signals`, `js` and elements beside the live part,
   and the live update shows the new state: the two cannot cross,
   whichever arrives first. A live page that is a whole document has
   nothing beside it: there a write answers with `signals` and `js`.
   The rule holds between two streams too (Chosen here).
3. **Of two calls of one read operation, an answer to the earlier is
   ignored whole once a later one's has been applied**: its markup,
   its signals and its script. (A filter typed quickly; one item
   chosen, then another.) Reads only, and by operation, not by id:
   the experiment showed a write's message lost by the first form and
   a detail pane showing the older choice by the second. The later
   answer counts whatever it holds: when it is a failure's notice, the
   earlier call's good answer is still ignored. Left so: the later
   call is the person's newer wish, and the page says what became of
   it; showing the older result beside that notice would say two
   things.
4. **Every other answer is applied whole, when it arrives.** A
   write's answer is never dropped.

What this leaves, said in the guide: on a page with no stream, a read
sent before a write and answered after it shows the older state until
something asks again; one read operation that fills two parts of a
page shows only the later call's.

For one answer, in one uninterrupted step:

1. If `build` is not the engine's own, the engine applies the notice
   the answer holds and opens no stream again.
2. The items, in the list's order, the order the render wrote them
   in (since 2026-12-24, `docs/internal/decision-render-writes-to-page.md`).
   An `html` item through the copied swap: a top-level element with an
   id replaces the element of that id, if it is still on the page when
   its turn comes; a whole document replaces the page's `<body>` and
   sets the page's title, the rest of `<head>` left (a new stylesheet
   is a new build); a top-level element with no id, or whose id is not
   on the page, is not applied, and development says so. After it the
   page is read again (handlers, signals scripts, bindings). A
   `signals` or `js` item in its turn. A signal no script on the page
   declares is not set, and said. After each item the page is redrawn.
3. An item that cannot be applied (a morph or a function that throws,
   code the build never compiled, an item that is not what the server
   writes) stops the answer: the items after it are not applied, what
   was applied stays, and it is reported. Chosen, the owner's to
   change; it replaced "reported, and the rest is still applied".
4. Then the promise resolves. It resolves for every answer the engine
   finished with, an ignored one included.

In a document every markup item is in place before the engine runs, so
there the `signals` and `js` items come after all of it, in their
order.

For the guide: the swap closes a `<details>` a person opened unless
it carries the swap's own `data-preserve-attr="open"`.

## 8. A bound on a whole request

`request_deadline_ms` (10 s): the most a request waits before its
last CALL is sent, through every wait there is: for a slot, for a
sidecar's handshake, and for the mutation turn, before the first CALL
and after it (nothing waits for the turn there since 2026-12-25). Past it the answer is
the failure notice, nothing applied. The engine's 30 seconds to the
start of a response is a waiting policy set beside that, the two CALLs
of 5 s and the kernel's limits, not a proof: a response that began is
waited for.

## What changes in the code, in the order it can land

Each step passes the gates on its own. The Datastar path stays until
step 6 removes it.

0. Done: the fifth experiment
   (`/mnt/ssd/replaceable/kissly-light-state-experiment-5`, outside
   the repository) and the sixth (`...-experiment-6`), whose findings
   this document now holds.
1. **Protocols 19 and 20**: the list in the handle answer (19), the
   order of dispatch in the context (20); `html`, `js`, `signals` in
   the SDK; the server's checks and the JSON validator. Until step 4 a
   list with a `js` or `signals` item is refused on the Datastar path.
2. **The build**: tree-sitter in the tool; the pieces read from each
   literal and compiled; the rewrite and the copy that runs; the
   refusals of `client-light-state.md`; the engine's file generated,
   digested and embedded; a project's listed files.
   The engine's file, built: `src/client_engine.zig` joins the
   engine's modules, compiled into the tool, with the project's table,
   in `packages/client/bundle.js`'s form byte for byte (the engine's
   own tests still join with bundle.js in node; `test-project`
   compares the two). The build writes it to
   `tigerweb/kissly.generated.js` and the project file embeds it
   (`src/annotation_files.zig`); the server serves it from its binary
   (`framework/server_files.zig`, `connection_files.zig`). Chosen in
   building it, where this document is silent:
   - `engine_pages` is every operation with a GET route that a
     sidecar renders: the build puts the engine's script element after
     every `<head>` of a project that writes the client's syntax, so
     every page of it loads the engine.
   - The table holds each piece's place (`// path:line:column`), so an
     edit that moves a piece changes the engine's file, its digest and
     the project file: `dev` compiles the server again for it.
   - A request for a file is answered before it is anyone's: no
     cross-site check, no visitor, no cookie. A HEAD is a GET that
     wants no body, for a file and for nothing else. It is answered
     where the request is read, before it is admitted
     (`Server.request_take`), so it never waits in a queue; the
     requests written behind it in the same buffer are taken in the
     same loop, at most as many passes as a buffer holds requests.
   - The table is one opaque region of the file: the joiner reads the
     engine's own modules for `import` and `export`, and nothing of a
     project's code. The table ends with one fixed line of module
     syntax (`export { development, ... }`), taken off by its length.
   - The file is parsed by node, whole, as it is served, in every
     build that makes one (`src/client_engine_check.zig`): as the
     classic script it is, and as a module, which has no HTML comment
     and reserves `await` as the build's own reader does. It is the
     one check of client code by a real parser. What node refuses
     stops the build, said at the handler's piece it is in
     (`client_code_refused_by_browser`) or, outside every piece,
     against the file (`engine_file_refused`). A project with no
     piece has no engine's file, and node is not run for it.
   - A page's script and handler attributes call
     `operation.<name>(...)` in a template literal's text: the build's
     rule against `operation` in a template is of the code of a `${}`,
     in every function, and of the text too in a `[worker]`'s body.

   A project's own files, built: `src/client_assets.zig` (the rules,
   pure) and `src/annotation_files.zig` (the files read, the copies
   written under `tigerweb/assets/` and embedded); for users,
   `docs/guide/assets.md`. Chosen in building it, where this document
   is silent:
   - The address is `/assets/<path>.<digest>.<extension>`: the
     extension stays last, so the content type is the extension's on
     both sides, from one fixed table (`files.content_types`). A file
     of another extension stops the build. No HTML and no web
     manifest (it names its icons inside JSON, which is not rewritten).
   - Every literal of a handler file is read, but SQL's. In markup, an
     attribute's value is a URL or, for `srcset`, a set of them; a
     `style` attribute and a `<style>` element are CSS; a handler
     attribute, a `{{ }}` and a `<script>` are code. A literal that is
     not markup is rewritten when it is a whole path and nothing else,
     which is how a page chooses among files when it is made. A
     `#fragment` is kept and a `?` before it is refused.
   - CSS is read by a tokenizer of CSS Syntax Level 3
     (`src/css_tokenizer.zig`, held to the css-parsing-tests fixture,
     `src/testdata/css_component_value_list.json`), and a reference is
     every `<url>` and the string of `@import`, `image-set()` and
     `src()` (`src/client_assets_css.zig`). In a stylesheet a relative
     path is resolved from the stylesheet's place and may not leave
     `assets/`; in a page's CSS only `/assets/...` is the project's.
     Digests are made leaves first, so a stylesheet's address follows
     what it names; a circle of imports is refused.
   - Nothing that names `/assets/` at the root of a path, in any case,
     is left: where the build cannot replace the bytes as written it
     refuses, with a kind for the place (`asset_path_built`: a hole in
     or beside the path, a string that is a part; `asset_path_in_code`;
     `asset_path_left`: among other text, in CSS outside a URL;
     `asset_path_escaped`: read by the browser as a path of `assets/`
     and not written as one). Exempt: comments and an element's text,
     which nothing fetches. Not seen, and said by `dev`'s log when
     asked for: strings none of which holds `/assets/` whole, paths
     made in the browser, a page's relative paths, and what a file of
     `assets/` other than a stylesheet names.
   - The 16 MiB in all is of the bytes served (a stylesheet grows by
     its addresses), the same bytes the server's compile-time check
     counts, so that check is never the one that speaks.
   - Every file answer carries `X-Content-Type-Options: nosniff` and
     `Content-Security-Policy: sandbox` (the table and its reasons:
     `framework/files.zig`). A route under `/assets/` or beginning
     `/kissly-` is refused by the build (`route_pattern_reserved`).
   - `assets` that is a link or a file, and a file or directory the
     system will not open, are refusals of the build's
     (`assets_not_directory`, `asset_unreadable`); no link is followed.
   - A name holds letters, digits, `.`, `_`, `-`; a name a part of
     which begins with a dot is passed over; a link is refused.
   - A project that names a file gets the rewritten copy to run even
     when it writes none of the client's syntax; it has no engine.
   - A Zig handler's markup is not rewritten.
   - `dev` watches `assets/` on Linux: files written, made, removed
     and renamed, directories as they come and go, and `assets` itself
     when it is made after `dev` started.
3. **The engine**, the arrival rules as one pure function with its
   model and fuzzer, and tests in a real browser. The gate fails
   where no browser is found; it does not skip. Built:
   `packages/client/` (`zig build test-client`, in the gates and CI's
   clients job), against a stand-in of step 4's answers in node.
   Chosen in building it, where this document is silent:
   - Rule 2 holds against another stream too: only the stream that
     drew an element draws it again.
   - Rule 3's "read" is the operation's own (the build's table gives
     each route `read`, from the manifest), not the method.
   - An element that an earlier item of the same answer brings counts
     as on the page for a later item's check.
   - A stream's elements are known from its first event, not from
     the moment it is asked for: the engine cannot know them sooner.
     A call that removes a live part before the stream first draws it
     leaves no element for the stream to draw (the model counts it).
   - A call of a live operation sends its order on every request of
     its stream until its first event arrives (a refusal for room ran
     nothing, so its retry is still the call); after that, 0.
   - A stream's pending call is resolved when another build's answer
     stops the streams.
   - An id given to an operation whose route takes none throws before
     anything is sent.
   - The reader of events holds at most 131,072 characters of one
     event (the largest buffer the server answers from); past it the
     response is read no further and the call has no reply.
   - A `{{ }}` or a bound attribute that assigns a signal does not
     set it, and development says so: a binding drawn earlier in the
     same pass would show the value from before.
   - An element whose handler an answer's markup took away is the
     browser's again: a form's own submit is prevented only while the
     form has a submit handler.
   - An event an answer's own `js` dispatches while the answer is
     applied runs no handler.
   - The engine and the swap read the page only through the
     platform's own getters and methods, taken from the prototypes
     when the engine loads (`src/dom.js`), never through a property of
     the node. A form's controls shadow the form's properties
     (`<input name="id">` is `form.id`) and a document's named
     elements the document's (`<img name="body">`), so a read through
     the property is a read markup can redirect: rule 2 was defeated
     by a form with a control named `id`, and such a form at the top
     of an answer was never applied (the tenth review). The test run
     greps the sources for any such read (`test/shadow_lint.js`, with
     the property names of the browser it runs in) and loads a page
     that names a control for every property a form has and an image
     for every property a document has. The swap is no longer
     Datastar's text to the column: each of its reads is rewritten on
     its line.
4. **The server's answers**: the document with its appended script
   and policy; the call; the stream and its key; the notices; the
   request deadline. Built: `framework/server_answers.zig` (the form
   of each answer, its size, its bytes), `framework/kissly.zig` (the
   wire form and its vectors), the engine's notices in
   `failure_page.zig`, the engine's stream in `server_streams.zig`
   and `connection.zig` (`.ending`), `constants.request_deadline_ms`;
   tested by `src/sim_sidecar_engine.zig`, the sidecar answer fuzzer's
   engine form, and the vectors. Chosen in building it, where this
   document is silent:
   - The seam the build fills: the project file declares
     `engine_build` (the digest of the engine's file, which is served
     at `/kissly-<build>.js`) and `engine_pages` (by operation, whether
     a navigation's answer is the engine's document); `src/app.zig`
     reads both, zero and none when absent. The build writes them
     (step 2, "The engine's file"); the sidecar simulation's project
     declares its own. A page of
     the engine is a sidecar's GET operation; a Zig handler still
     answers an engine's call, its page an event of one html item
     (Open 4).
   - A server with no engine answers `Kissly-Request` as any request:
     the header gives only the order of dispatch. With an engine, an
     engine's request wins over `Datastar-Request` beside it, decided
     in one place (`http.Client.of`) for the dispatch and every answer
     alike.
   - Another build, or a call that states none: the out-of-date
     notice, after the cross-site check and the visitor, before the
     route ("This page is out of date." / "Nothing was changed. Reload
     to continue."). An address no route takes: "This could not be
     done" / "Nothing was changed.". A cross-site refusal to the
     engine: its failure notice; in development the notice holds the
     section the other clients' refusals show (the cause, the three
     headers), from the one writer.
   - A stream's request over HTTP/1.0 (nginx's default to the server)
     cannot be a stream: there is no chunked response. It is answered
     once, as a call is, and its answer, whatever it is (the page, a
     notice), begins with a `retry` event of a refusal's wait
     (`http.Request.polls`, `StreamRenders.poll_retry`): the engine
     opens a stream that ended again, so without it the page would ask
     every second. With it the page is live as a slow poll. The retry
     is written by the event stream's headers' writer
     (`sse.encode_headers`), which every answer to the engine goes
     through and must say yes or no to, inside the room the headers
     already keep for a cookie: no answer's budget changed.
   - A navigation of an engine's page that fails gets today's failure
     document, not the engine's element.
   - The engine's refusal for room sends its retry and the terminating
     chunk at once and ends cleanly, held as a refusal is. A stream the
     server ends (its time, a session change, a replacement, failing
     renders) is sent the terminating chunk after any send in progress;
     one whose send is overdue is cut without it.
   - A request of a stream's key replaces it only when its open will
     be taken (`live.zig`, `open_decide`: not paused, the session the
     same, a free place, the old one not counted for its visitor);
     refused, the old stream is kept and the request is told why.
   - Taken, the two are a pair (`replaces`, `replaced_by`): the old
     stream keeps its place and draws until the new one's first event
     is sent, and ends then, with the terminating chunk
     (`replaced_end`). A new one whose first page is not given (the
     handler threw, no sidecar, the time limit, its client gone)
     leaves the old one as it was. A second request of the key while
     the first waits ends the first and replaces the old one in its
     place. Chosen over ending the old one at once because a page
     whose call fails would otherwise lose its stream.
   - A stream request with an order is a call: when its first page is
     not given it is answered with the failure notice, as any call's,
     then the terminating chunk; the engine resolves the call, opens
     no stream of its key and does not send the call again. Order 0
     (the page's own stream, a reopening) is still told to ask again.
     A refusal for room is told to ask again whatever the order: it
     ran nothing.
   - Several requests written together on one keep-alive connection
     are answered in order: one found while a dispatch runs, or while
     its connection is still on a slot, waits on the suspended list
     and is dispatched once the slot is reset (`on_connection_ready`).
   - A live page's document is also held to a stream event's size, so
     that a page that loads is a page whose updates fit.
   - `page_max` is one number for every form, the least of their
     budgets for a page of one line (130,320, the live document's),
     generated into the SDK's constants. A page over it is a protocol
     violation where the answer is read, whatever the form; within it,
     an answer that does not fit its form is the render's failure, the
     sidecar kept. It was 130,672 (Datastar's budget), and the header
     reserve grew from 384 to 512 for the policy.
   - `request_deadline_ms` is checked once a tick over the connections
     waiting for a slot or a handshake, those waiting for the mutation
     turn, and the slots waiting for it after their route; past it the
     request is told nothing was changed (cause `request_deadline`).
5. **One live page of the example moved over**, end to end: the
   first thing that runs. Then the rest of the example and the
   template, run through a proxy that buffers, a restart and a deploy
   with old pages open.
   Built (2026-12-24): the example's order page (`get_order`, live)
   and the retry it calls (`retry_payment`), the only Datastar the
   example had; `test-project` opens its stream as the engine does.
   Clicked through in headless Chromium against `dev`, and the server
   killed under an open page (the notice after about 2 s). Not run: a
   proxy that buffers, a restart the page lives through, a deploy with
   old pages open, the template.
6. Datastar's path, its events and `Datastar-Request` deleted; the
   guides.

## Chosen here, the owner's to change

- **What a stream draws, a call does not touch** (section 7, rule
  2). It is what lets the browser hold no commit number. Its cost: on
  a live page a write's render cannot send markup into the live part,
  nor for an element around it.
- **Two live operations, one drawing inside the other's element: the
  first to draw keeps it** (rule 2 as it stands, between streams).
  The other's markup is not applied, at any of its events, and
  development says which (`skip-nested`); its `signals` and `js`
  still run, and its call's promise resolves. Its cost: which of the
  two draws depends on whose event arrives first, so one page can
  show either; and the one refused never has its sum remembered, so
  its `js` runs again at each event and each opening. The other
  rules looked at were new ones: the outer always wins (an inner
  stream that drew first would have its element taken from it, the
  one thing rule 2 forbids), or the inner always wins (the outer's
  render could never be shown whole). A page should not nest them;
  whether the build should refuse it is the owner's.
- **A stream's waits** (section 5; each number's reasoning is beside
  it in `packages/client/src/engine.js`, from the server's `live_*`
  constants):
  - Silence, 70 s: two heartbeats of 30 s and 10 s for a late one and
    the network. Its cost: a stream through something that holds
    bytes for longer is opened again every 70 s, each time a render
    for the server.
  - The server's `retry:` held to 1 s at least (the least the server
    says; `retry: 0` is not a loop) and 120 s at most (above the 72 s
    that is the most the server says; a larger number is not its).
  - After a failed opening: 1 s doubled per failure in a row, to 60 s
    (the server's own longest wait for room), spread by 20 % as the
    server spreads. Its cost: a page whose server was down for a
    minute may show the old state for up to 72 s after it is back.
  - The page says it after two failures in a row, in the failure
    notice's element, in words the developer cannot change yet. Two,
    because one is an ordinary cut or a deploy. Its cost: a visitor's
    fifth tab says so after about ten seconds, and a short outage of
    the network shows the line until the stream is back.
- The developer writes no script element for the engine; the build
  adds it.
- A request a browser sends twice is not remembered by the framework.
- The policy restricts scripts and leaves styles alone.
- The failure notice's place is an element with the id
  `kissly-failure`.
- A call of a page's live operation replaces its stream.
- A page of another build is told so and reloads nothing by itself.
- A project's own files: the `assets/` directory and the plain path,
  rewritten by the build (section 4). The advisers split three ways
  (`client-light-state-history.md`, the sixth round); the owner:
  "Use your own judgment".

## The owner's choices

- **`genId()`**, the one function page code is given beside
  `operation`: a new id in the shape the server reads (32 lowercase
  hexadecimal digits, never all zero), from `crypto.getRandomValues`,
  which a page on plain http has where `crypto.randomUUID` is missing.
  The name is the owner's: "I think I like genId better" (over
  `newId`; `id()` is shadowed by a local `const id` into a
  temporal-dead-zone error, and `operation.id()` collides with an
  operation named `id`). How it is given was chosen in building it: a
  name of the page's (a global, as `kissly` is, and `kissly.genId`),
  so a handler, a signals script's function and an answer's `js` all
  read it bare, with no word of the build's; a project's own `genId`
  (a `sig`, a function, a local) shadows it by the language's own
  scoping, as its own `operation` would. Making it a parameter beside
  `operation` is the build's to do if a global is not wanted.

## Open

1. (Chosen: a project's own files, above.)
2. The server sends no compressed response; the engine is about 17 KB
   as written. Left to a proxy.
3. The rewrite's refusals found by the sixth experiment, to be named
   in the build's errors: a literal that ends inside a tag, a binding
   beside a hole in one value, an unquoted handler, a handler in
   `<noscript>` or in a raw-text element inside SVG, an encoded
   script type.
4. Native Zig handlers keep today's shape (one page, no list) until a
   Zig render needs more.
5. Six connections to an origin over HTTP/1.1. Measured 2026-12-23
   (`packages/client/test/deployment_measure.js`: tabs of one profile
   on one live page, against the stand-in; Chromium 159, Firefox 162,
   WebKitGTK 2.54):
   - With the server's rule of four streams a visitor: tabs one to
     four are live, from the fifth on a tab is not, over HTTP/1.1 and
     over HTTP/2, in all three. Such a tab loads, shows the page as
     it was rendered, and asks again at every `retry:` for as long as
     it is open. Nothing on it says it is not live. A call from any
     tab is answered (4 to 9 ms): four streams leave two connections.
   - With that rule lifted, over HTTP/1.1: Chromium and WebKitGTK
     give six tabs a stream; the seventh tab stays blank, its
     navigation waiting for a connection, and loads when another tab
     is closed. Firefox gives nine tabs a stream and loads the
     documents of the rest without one. In all three a call from a
     live tab then has no connection and rejects with `NoReply` after
     the 30 seconds.
   - With that rule lifted, over HTTP/2 (caddy): every tab is live
     (14 tried in Firefox) and calls take 5 to 13 ms.
   - So a visitor's tabs stop being live at the fifth, by the
     server's rule and not by the browser's, and HTTP/2 does not move
     that. The rule must stay under six over HTTP/1.1: at six a
     visitor's every request to the origin waits, navigations too
     (the reasoning beside `live_streams_per_visitor_max`, measured).
   - The fifth tab is told (2026-12-23): after its second refusal
     it says "This page is not receiving live updates." and asks
     again more slowly, once a minute at most (section 5; in the
     stand-in, `browser_test.js` section P). Not measured again with
     `deployment_measure.js`.
   - Open, the owner's: a tab nobody looks at holds one of the four
     places for as long as it is open.
6. Firefox and WebKit; the stream through a real proxy. Run
   2026-12-23. The 89 browser checks pass in Chromium 159, Firefox
   162 (`zig build test-client` runs both) and WebKitGTK 2.54 (by
   hand: `--browser=webkit`; Safari itself was not run, and its
   network code is not WebKitGTK's).
   - The engine changed once: its requests say `cache: 'no-store'`.
     Firefox holds a second request of an address until the first
     has ended; a stream does not end, so of two tabs on one live
     page only the first was live. It is also what makes Firefox's
     `fetch` resolve at the headers, as the others' does, not at the
     first byte of the body.
   - A request whose connection closes before any byte of a reply:
     Chromium sends it once more (one kept connection), Firefox until
     it has been sent 10 times, WebKitGTK not again. A POST too: in
     Firefox a write can run ten times if each attempt is taken and
     dropped. Only the operation's own rows can tell (section 6).
   - The back/forward cache: Chromium and WebKitGTK take a live page
     with its stream open (the engine closes it at `pagehide`).
     Firefox does not; going back loads the page again and its
     stream opens as at any load. A live page between two openings
     of its stream is cached by all three.
   - A response that is cut: Chromium and WebKitGTK log an error in
     the console, Firefox logs nothing; the engine sees the same in
     each (`NoReply`, or the stream opened again). A stream ended
     with the terminating chunk logs nothing anywhere.
   - WebKitGTK over plain HTTP/1.1 gives a page the first 123 bytes
     of a chunk at once and the rest when more bytes come on the
     connection (measured with one `send` a chunk, too). An event
     then shows at the next heartbeat, up to 15 s late. Not so over
     HTTP/2 or compressed (3 ms). A heartbeat sent 5 ms after the
     event lets it through; one sent in the same write does not.
     Open, for step 4: whether the server follows each event with a
     heartbeat a tick later.
   - Through caddy 2.11 (`deployment_measure.js`; the time from the
     server's write to the engine's apply): no proxy 2 to 4 ms;
     caddy's defaults, `flush_interval 10s`, the same with
     `X-Accel-Buffering` removed, `encode gzip`, and HTTP/2 with its
     own certificate: 2 to 8 ms each, every event, in Chromium and
     Firefox. Caddy flushes a `text/event-stream` at each write
     whatever `flush_interval` says, and does not read
     `X-Accel-Buffering` (nginx does).
   - With `response_buffers 1MiB` caddy holds the stream whole,
     headers too. The live page shows nothing new until the server
     ends the stream (its ten minutes), then the newest state at
     once. A call of a live operation rejects with `NoReply` after
     the 30 seconds, having run on the server; the engine asks once
     more and waits. A document's own stream has no call and no
     clock: the page is only stale. Calls that are not live are
     answered as ever (4 to 6 ms). Since 2026-12-23 a stream with
     no byte for 70 s is closed and opened again, and after two such
     the page says it is not receiving live updates (section 5), so
     behind such a proxy the page says so after about two and a half
     minutes. Tested against the stand-in with the heartbeats
     stopped; not run again through caddy.
   - Not run: nginx with the engine (it was measured with Datastar's
     stream, `decision-live-updates.md`), Safari, a phone's browser.
