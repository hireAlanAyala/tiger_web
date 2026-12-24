# How a render's answer travels: from the handler to the page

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

A render returns a string or a list of `html`, `js` and `signals`.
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
  already knows as SQL. An e-mail's text with a `{{` is left alone.
- The markers: `{{x}}` in text becomes `<!--k:N-->first value<!--/k-->`,
  on an attribute `data-k-a-N`, a handler `data-k-h-<event>="N"`. A
  visitor's text through `esc` can write neither a comment nor an
  attribute.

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
  request with the key of a stream that is open ends that stream in
  the same tick and takes its place, so replacing one never meets the
  four-a-visitor limit.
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

**No reply.** The promise rejects with `NoReply` when a response ends
without a whole event, or when none has begun within 30 seconds. A
response that has begun and not ended is waited for: a slow answer is
an answer, and rejecting it would invite a second press of a write
that was applied.

**A request a browser sends twice.** Chromium sends a request again,
a POST too, when its connection closes before any byte of a reply.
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
runs, seven planted faults all caught).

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
3. **Of two calls of one read operation, an answer to the earlier is
   ignored whole once a later one's has been applied**: its markup,
   its signals and its script. (A filter typed quickly; one item
   chosen, then another.) Reads only, and by operation, not by id:
   the experiment showed a write's message lost by the first form and
   a detail pane showing the older choice by the second.
4. **Every other answer is applied whole, when it arrives.** A
   write's answer is never dropped.

What this leaves, said in the guide: on a page with no stream, a read
sent before a write and answered after it shows the older state until
something asks again; one read operation that fills two parts of a
page shows only the later call's.

For one answer, in one uninterrupted step:

1. If `build` is not the engine's own, the engine applies the notice
   the answer holds and opens no stream again.
2. The `html` items, in the list's order, through the copied swap. A
   top-level element with an id replaces the element of that id, if
   it is still on the page when its turn comes. A whole document
   replaces the page's `<body>` and sets the page's title; the rest of
   `<head>` is left (a new stylesheet is a new build). A top-level
   element with no id, or whose id is not on the page, is not applied,
   and development says so.
3. Then the `signals` and `js` items, in the list's order. A signal
   no script on the page declares is not set; code the build never
   compiled is not run; a function that throws is reported and the
   rest is still applied. Development says each.
4. Then the redraw; then the promise resolves. It resolves for every
   answer the engine finished with, an ignored one included.

Markup is applied before signals and script in every answer, so a
list means the same in a document, where the markup is the document,
as in an event.

For the guide: the swap closes a `<details>` a person opened unless
it carries the swap's own `data-preserve-attr="open"`.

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
     wants no body, for a file and for nothing else.
   - The table is one opaque region of the file: the joiner reads the
     engine's own modules for `import` and `export`, and nothing of a
     project's code. The table ends with one fixed line of module
     syntax (`export { development, ... }`), taken off by its length.
   - The file is parsed by node (`node --check`), whole, as it is
     served, in every build that makes one; a file node refuses stops
     the build (`engine_file_refused`, `src/client_engine_check.zig`).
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
     engine's request wins over `Datastar-Request` beside it.
   - Another build, or a call that states none: the out-of-date
     notice, after the cross-site check and the visitor, before the
     route ("This page is out of date." / "Nothing was changed. Reload
     to continue."). An address no route takes: "This could not be
     done" / "Nothing was changed.". A cross-site refusal to the
     engine: its failure notice, without the record.
   - A navigation of an engine's page that fails gets today's failure
     document, not the engine's element.
   - The engine's refusal for room sends its retry and the terminating
     chunk at once and ends cleanly, held as a refusal is. A stream the
     server ends (its time, a session change, a replacement, failing
     renders) is sent the terminating chunk after any send in progress;
     one whose send is overdue is cut without it.
   - A replaced stream's place stops counting toward its visitor's
     limit when it is replaced, before its connection is gone.
   - A live page's document is also held to a stream event's size, so
     that a page that loads is a page whose updates fit.
   - The engine's answer too large is a protocol violation only when
     its html is over `page_max` (what the SDK refuses); otherwise the
     render's failure, the sidecar kept.
   - `request_deadline_ms` is checked once a tick over the connections
     waiting for a slot or a handshake, those waiting for the mutation
     turn, and the slots waiting for it after their route; past it the
     request is told nothing was changed (cause `request_deadline`).
5. **One live page of the example moved over**, end to end: the
   first thing that runs. Then the rest of the example and the
   template, run through a proxy that buffers, a restart and a deploy
   with old pages open.
6. Datastar's path, its events and `Datastar-Request` deleted; the
   guides.

## Chosen here, the owner's to change

- **What a stream draws, a call does not touch** (section 7, rule
  2). It is what lets the browser hold no commit number. Its cost: on
  a live page a write's render cannot send markup into the live part,
  nor for an element around it.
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
5. Six connections to an origin over HTTP/1.1, to be measured with
   several tabs; a proxy that speaks HTTP/2 lifts it.
6. Firefox and Safari; the stream through a real proxy.
