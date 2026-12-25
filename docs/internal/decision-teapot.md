# Decision: "It's a teapot"

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** The philosophy stands; where a Datastar
request is named below, read a call of the engine.

The owner's philosophy, inherited from Datastar's founder: when you
control both sides, a traditional HTTP status is not how anyone learns
what happened. It governs two relationships, and the idea is the same
in both: HTTP is the transport, the page is what the human reads, and
the operation's outcome is the application's meaning. Neither the
client nor the developer is made to read one as another.

The name is the philosophy, not HTTP 418: no 418 is ever sent.

## The server and its client

**The client never gets a traditional HTTP error status.** Every answer
the server gives is 200, and the page is the only channel: it tells the
human what happened.

- Humans do not read status lines; they read the page.
- Datastar does not paint a response with an error status, so an error
  page sent with one is a page nobody sees.
- "If you get a client error or server error when you control both
  sides then it's a bug" (Datastar's author).
- A status and a page saying the same thing are two signals for one
  fact, and the day they disagree the user sees nothing.

**200 means the server produced an answer for you**, not that the
operation succeeded. The page says whether it did.

**The framework's own failures are answered the same way.** When the
framework cannot carry a request out (no sidecar, a timeout, a limit,
a failed query or write, a handler that threw), it answers with a page
of its own, which needs no sidecar, handler or query: a whole page for
a navigation, a fragment framed for Datastar for a Datastar request. The
page says only what is known about the outcome:

- nothing was applied, try again;
- the operation failed;
- your changes were saved, but this page could not be shown.

It carries a reference the developer can look up (below), and never
the internal detail.

**What the server cannot read, it does not answer.** An incoming request
over the server's HTTP limits gets its connection closed: there is no
page to give a request that was not understood. And the guarantee
covers Tiger's own answers: a proxy or CDN placed in front can still
produce statuses of its own.

**Deferred:** redirects. The March discussion allowed 3xx as well as
2xx; `decision-always-200.md` narrowed it to 200. The owner deferred
the question on 2026-12-10, to be decided when the client side of the
framework is built (`docs/plans/developer-primitives.md`, "The owner's
calls").

**Today:** no 503 or 500 is left since da17a4c (2026-12-10). A request
the framework cannot carry out gets 200 and the framework's page
(`src/framework/failure_page.zig`), with one of the three outcomes
above. The page is generic and plain, and a project cannot give its
own yet (owner, 2026-12-10). A sidecar's failure flag (a handler
that threw, a limit the SDK refused) is answered "the operation
failed": the sidecar ran the request, and the same request fails the
same way. The page carries the failure's reference, under which its
record and log lines are found (`decision-failure-record.md`). What
remains (`docs/plans/limits.md`, "Not built"): outcomes and failures are
not counted per operation.
A protocol violation, like a response timeout, closes the sidecar's
connection and kills its process, which the supervisor restarts (since
1da139c, 2026-12-10).

## The framework and its developer

**The developer never chooses or handles an HTTP status.** A handler
returns an outcome of its domain, a status such as `ok`, `not_found` or
`insufficient_inventory`, and its render turns that outcome into the
page. The build checks that every status a handler returns is one its
render shows. There is no API for setting an HTTP status, and none is
to be added.

**The developer never learns of a failure from a status either.** The
framework owns execution: IO, ordering, transactions, the log, the
workers. So it owns the explanation of execution. Every failure reaches
the developer as a record: the operation, the phase, the inputs, the
kind of failure, and what was applied (nothing, the writes, or not
known). A reference ties that record to the page the user saw and to
every log line about the request. In development the page shows the
record; in production it shows only the reference, so a user's report
leads to the record.

**The distinctions stay inside.** An application failure, an
infrastructure failure, a limit, a protocol violation, and whether the
writes committed: these decide retries, restarting a sidecar, and what
the page may claim. They are recorded and counted, never encoded as an
HTTP status. Counting 200s says nothing about health; the framework
counts outcomes and failures per operation.

**Reproducing, not just reporting.** Because a lifecycle function
depends only on what the framework hands it, the record of an
invocation can be run again: the owner's goals since April are to
replay a failure by its hash, to run any lifecycle function from a
command line on recorded or generated data, and to simulate the whole
application as TigerBeetle simulates itself. The plan that builds this:
`docs/plans/developer-primitives.md`.

## History

- 2026-03-09: the discussion "I'm a Teapot", on HOWL (recovered from the
  owner's architecture chat on 2026-12-07).
- 2026-03-15: every answer 200 (`decision-always-200.md`).
- 2026-04-01 and 2026-12-04: 503 and 500 brought back by coding agents.
- 2026-04-29: the owner's goals for simulation, replay by hash, load
  tests by the same mechanism, and a command line to run each lifecycle
  function.
- 2026-12-07: the owner restates the philosophy for both relationships.
- 2026-12-10: the 503 and 500 replaced by the framework's failure page
  (da17a4c). The owner decides the page is generic and plain, not
  configurable yet, and defers redirects until the client side is
  built.
