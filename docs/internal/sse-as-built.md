# SSE and live updates: what exists (2026-12-05)

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** Its events and its request header no
longer exist.

Written before any design for delivering a worker's completion to a
browser, at the owner's request: the existing architecture first, no
new primitive. This file describes; it proposes nothing.

**Since 2026-12-11 live updates exist** (`decision-live-updates.md`).
Below is the state of 2026-12-05, kept as the starting point of that
design; "What changed" at the end says what is no longer true.

## In one paragraph

There is no live channel. "SSE" in this code base is the format of an
ordinary response: a request that carries the header
`Datastar-Request: true` is answered with `text/event-stream`, one
batch of events, and `Connection: close`. The server keeps no open
stream, no list of who is watching what, and no way to send to a
browser that did not just ask. A worker's completion handler runs with
nobody to answer: its `render` is not called by the TypeScript
sidecar, and what the native path renders is dropped.

## What is built

| | Where | What it does |
|---|---|---|
| The response format | `src/framework/sse.zig`, `encode_response` in `src/app.zig` | A Datastar request gets its HTML as `datastar-patch-elements` events in one response; any other request gets a page. The connection closes after it |
| Identity | `src/framework/auth.zig` | A signed cookie, `__Host-tiger_id`: the browser's visitor id and the user signed in on it (0 for nobody), checked on every request. No session is kept on the server (`decision-sessions.md`) |
| A request's connection | `PipelineSlot.connection` in `src/framework/server.zig` | Held while the request is in the pipeline, and no longer |
| A completion | `commit_render_sidecar`, `handleRender(..., false, ...)` in `packages/ts/src/sidecar.ts` | The slot's connection is null. Nothing is sent |
| A dispatch's record | `src/framework/pending_dispatch.zig`, the log | The worker's name, the id it was given, its body. Not who asked, and not a connection |

So a worker is already not tied to the connection that started it,
and a browser that comes back already gets the current state by
asking: `GET /orders/<id>` reads the row the completion wrote. Both
of the owner's conditions hold today, because nothing else exists.

## What was decided, and what was put off

- **HTML is the only wire format, rendered by the server; Datastar
  over SSE for partial updates** (`decision-html-rendering-and-sse.md`,
  Design 001, 2026-03-14). Still holds.
- **The handler owns the response** (`decision-handler-owns-response.md`,
  Design 009): `render` returns the HTML. Replaced the framework's
  own renderer.
- **Render reads the database after the write, in the same tick**
  (`decision-render-db-access.md`, Design 008): "One tick, one
  response, one render. No deferred state."
- **A long-lived `GET /events` stream: put off.** Design 001 describes
  one (a second pool of connections, held open, with an idle timeout)
  and defers it. Broadcasting a change to other browsers is to be
  built "when there's a second order mutation or a real admin
  dashboard use case". Neither pool nor timeout exists.
- **A completion's `render` exists to be pushed over SSE, later**
  (`decision-worker-api.md`): the phase is in the API so that handlers
  need not change when there is a channel. Not built, and withdrawn
  on 2026-12-11: a worker has no render (`decision-worker-api.md`).
- **Fan-out inside the commit path is a reason to look again at the
  one-pipeline design** (`decision-runtime-topology.md`).
- **Streaming gets its own plan and its own boundary**
  (`docs/plans/sidecar-batching.md`).
- Drafts, not decisions (`docs/plans/`): `draft_per-client-ordered-execution.md`
  (who a "client" is stays open), `stress-tests.md` (cost of a sync,
  fan-out, tenants).

## What is written down and not true

- `docs/guide/live-partial-updates.md` showed a `.sync` / `.replace`
  builder. Its code (`effects.zig`) was deleted on 2026-03-24. The
  guide was rewritten for live updates on 2026-12-11.
- `framework-design.md` and `docs/plans/roadmap_v0.md` speak of a push
  to the browser as if it existed.
- Design 001 relies on an idle timeout for connections. There is
  none.

(`CLAUDE.md` named a `FollowupState` and a mark, "SSE mutation:
deferring to follow-up", that left the code with the deferred-render
path. Corrected with this file.)

## What a subscriber model would have to add

The owner's preferred shape is "authorized subscribers of a resource":
a browser asks to watch an order; when the order changes, whoever is
watching and allowed to see it is sent the current rendering; a
browser that was away asks again and gets the current state. Measured
against what exists:

| It needs | Exists? |
|---|---|
| A connection that stays open | No. Every response ends with `Connection: close`; the pool is 128, shared with requests |
| A record of who watches which resource | No |
| Who is allowed: the user behind a connection | Yes, the cookie, at the time of the request |
| The current rendering of a resource | Yes: the operation's own `prefetch` and `render` (`GET /orders/:id`) |
| Knowing that a resource changed | Partly. The server knows which operation committed and with which id; it does not know which resources a write touched |
| Delivery that may be lost | Nothing to add: a lost event is repaired by the next request |

The questions a design would have to answer, in the order they block
each other: where open streams live and what bounds them
(Boundedness: a pool, a limit per user, what happens at the limit);
how a change names the resources it touched without a new thing for
the developer to write; whether rendering for N subscribers runs
inside the commit path (the topology decision says to look again if
it does); and how the simulator drives it deterministically.

## What changed (2026-12-11)

Live updates answered the questions above
(`decision-live-updates.md`):

- **A connection that stays open.** A Datastar GET to a route marked
  `// live` is a stream: chunked, kept open in a connection state of
  its own, at most 64 of the 128 connections and 4 for one visitor.
  Every other SSE answer still ends with `Connection: close`.
- **Who watches what.** A stream keeps the tables its page read, as
  SQLite's authorizer reported them, not a resource named by the
  developer.
- **Knowing that something changed.** The storage keeps, per table,
  the commit that last wrote it; a stream is sent again when a table it
  read was written after its page was rendered.
- **Rendering for N watchers.** Not in the commit path: each stream is
  rendered again by its own operation, one at a time.
- **A completion's render** pushes nothing, and since 2026-12-11 there
  is none: a page is updated because the completion's writes
  committed.
