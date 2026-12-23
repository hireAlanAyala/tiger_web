# Draft: the client engine, what is settled before its design

Not a design. Datastar is to be replaced by the project's own client
engine and the render side rewritten (owner, 2026-12-13 and
2026-12-22). This page holds what was asked and said on 2026-12-22
before that design starts, so it is not lost. Everything gathered
from the architecture chat, the owner's notes and the repository on
client state and rendering was extracted that day; the extract is not
in the repository (it quotes private notes).

## The invariant, as proposed

The owner's question: "Is coupling SSR onto the framework as an
invariant, like Datastar style, appropriate? In my opinion this is
mission critical for correctness. The invariant being we always assume
the client has Internet."

A TigerBeetle-minded review's answer: adopt it, restated. The
correctness rests on the server being the only authority, not on the
client being online; a lost connection is an expected error to handle
in the open, not an assumption.

> The application's state changes only through an operation the server
> commits. The browser holds no authoritative state.

- Forbidden on the client: deriving a value the server will trust,
  evaluating a business rule in the server's place, keeping server rows
  as data, more than one mutation in flight per page, a write while
  disconnected.
- Allowed: view state that can be thrown away (focus, scroll, open or
  closed, animation), unsent input, one unanswered write per page.
- Why it is correctness: the recorded answer is the page the person
  saw, so replay reaches it; a render in the browser would be a second
  render replay cannot reach. Without the invariant the framework
  loses, in order: one mutation at a time, determinism and replay, one
  copy of each rule, failing loudly.

Not yet ruled by the owner in this wording.

## Retries and a write sent again

The owner, 2026-12-22, after both reviews recommended that the
framework keep a record of recent write attempts and answer a repeat
from it:

"I think it might be smart for us to own and audit persistence of the
writes, but how retries work inherently is business logic. In my
opinion:
- Programmatic retries are business logic for the developer.
- Manual retries are a responsibility of the user for activating and a
  responsibility of the developer for communicating with the user at
  runtime."

This agrees with the owner's earlier words: "Invariant client
connected to server is ALWAYS in charge of retries" (note, 2026-03-19);
"we don't retry. We leave it to the user to retry manually" (chat,
2026-04-24); "We favor manual retries" (2026-12-13).

The session's reading, to be confirmed by the owner:

- The framework owns knowing, durably and checkably, whether a write
  was applied: the log and the records of what committed.
- The framework does not decide what a repeated write means. It does
  not answer a repeat from a stored reply, and it retries nothing.
- A developer who wants a repeat to be harmless writes that: an id the
  client made up as the primary key (the example's creates), a key per
  attempt (`orders.charge_key`), a status that says "already done".
- A developer tells the person what happened and what they can do; the
  person chooses to try again.

What that leaves open, found by the reviews in the example
(`examples/ecommerce-ts/handlers/`), for the developer to handle and
the guide to teach, or for the owner to rule otherwise:

- A write whose answer is lost: the person does not know whether it
  applied. To tell them, the developer needs a way to ask "did this
  attempt commit", which today only an entity's id gives.
- Two of the example's 16 browser writes apply twice when sent again
  (`transfer_inventory` subtracts twice, `request_login_code` replaces
  the code); nine answer wrongly after a lost answer (a create
  collides on its key and shows the failure page for an order that
  exists; `verify_login_code` says "invalid code" and the sign-in's
  cookie never arrives).
- `docs/internal/decision-divergences.md`, "No Idempotency / Reply
  Cache", rests on "no ambiguity about whether a write executed",
  which a lost answer makes false. Its conclusion stands under the
  owner's words above; its reason should be rewritten.

### A second TigerBeetle-minded review, of the owner's split

Asked for an independent judgement and told the first review had
recommended the reply record. Its verdict: the owner's split is right,
with conditions. It is the line TigerBeetle draws for an application:
the database guarantees one object per id and answers `exists`; it
does not decide whether `exists` is success or whether to try again;
the application makes the id, keeps it and sends it again.
TigerBeetle's reply cache exists because its client library retries
by itself, forever; nothing here does. A reply record would still need
a client-made id, would forget old entries, and would be a second copy
of what the developer's id says.

The conditions:

1. The browser engine never sends a write again by itself.
2. The engine keeps the attempt's id and the person's input across a
   lost answer or a reload: the one thing a developer cannot do alone.
3. A third outcome in the browser, "unknown", never shown as a
   failure, with the developer's words for it and a check (send again
   with the same id, or read by it).
4. "Audit" made true. Today a log entry holds no reference, a request
   that succeeded is recorded only in development, and the log can
   stop while commits go on: an operator cannot take a reference and
   say whether it committed.
5. The guide teaches the pattern (look the client's id up in
   prefetch, answer `exists` or "already done"), and the reason in
   "No Idempotency / Reply Cache" is rewritten.

Not recommended by it: a build rule against a relative update
(`x = x - ?`); a write computed from a prefetched row applies twice
as well. Suggested, the owner's call: in development, run each
committed write again in a transaction that is rolled back and show
what the repeat would have done.

Its strongest argument against the split: the example gets a repeat
wrong in 11 of its 16 browser writes, each fixable in a few lines by
the developer, none of them refused by anything.

### "Send once, then read", and what broke it

The session proposed removing the repeat instead of making it safe:
the engine sends a write once, one write in flight per page, and when
no answer arrives it reads the page again. Put to the chat and a
TigerBeetle-minded review to break. Both: it does not hold as stated.

- **A browser sends a POST twice by itself.** Chromium resends a
  request when a reused connection is reset before response headers,
  whatever the method (`HttpNetworkTransaction::ShouldResendRequest`;
  RFC 9110 section 9.2.2 calls it the riskier approach). This server
  is killed, never shut down: it commits, dies before answering, and
  the browser resends to the next one. Applied twice, one success
  reported, nothing shown. Firefox's present code, Safari, cloud load
  balancers and HTTP/3 were not checked; nginx (since 1.9.13), TLS
  early data in Chromium and HTTP/2's refused streams were cleared.
- **The read can run before the write.** The server never learns that
  a browser gave up; a mutation waits behind those ahead of it, each
  up to 5 s, up to 128 queued: about eleven minutes, and a request
  delayed in transit later still. A read takes no turn and is answered
  at once.
- **A page of the current state does not say whose write applied**:
  two inventory counts, a sign-in whose code is used and whose cookie
  was lost.
- **A 502 or 504 is a proxy's, not the server's**: unknown, never a
  failure.
- **Kept input**: only what the person typed; a hidden value of the
  server's (a version) is never refreshed from the read.

### The server makes the write's reference, when it renders the form

The owner, 2026-12-22, of a client-made attempt id: "an invariant is
that the browser mostly owns nothing and the server owns everything.
We kind of went against this."

So the identity of a write is the server's. The server already makes
a reference for every operation, when the request arrives; made when
the form is rendered instead, the form carries it, the browser holds
only what the server put in the page, and it works as a hidden field
with no script. The review's judgement: better than a client-made id.
As it would stand:

- Signed, with the time it was issued, bound to the visitor and the
  operation; derived from the rendering operation's reference and the
  form's place in the page, so a replayed render gives the same bytes.
  Separate from the reference the operation takes when it runs.
- Recorded with the commit, in a table of the framework's written in
  the write's own transaction (as `tiger_web_revoked` is): the audit
  of "did this commit".
- **One commit per reference.** A second write under a reference that
  committed is answered "already done" by the framework and the
  developer's read follows; no reply is stored. It is the only thing
  that catches the browser's own resend. Two tabs or a page reached
  by the back button share a reference: the second submit is refused
  in the open, with a new form.
- Asked about a reference: committed; running (the slots and the
  queue are looked at); or neither, and then the server closes it, so
  a write that arrives late is refused. Past a window from its issue
  a reference is refused and its row pruned, so "too old to know"
  never covers a write that could still run.
- A start deadline for a mutation, after which it is answered
  "nothing applied" and never runs.
- A hazard found: a handler's random values come from the reference
  alone, so the same reference with another body draws the same
  values (a login code for one address, then for another). One commit
  per reference closes it.
- It does not order a tab's writes: one write in flight does that.
- Cost: a row per mutation. To be measured before it is proposed for
  building; the owner refused a 20 to 27% cost on writes before.

**Ruled by the owner, 2026-12-22: one commit per reference.** "I agree
with 3." (Rule 3 as put to the owner: a second write under a reference
that already committed gets a framework answer, "already done", and
then the developer's own read; no stored reply.) And of the whole
design: "Should we try this as the answer". Taken as the direction to
try, its cost measured first.

Still the owner's: the window a reference lives, the start deadline,
and the row per write once measured.

**Parked by the owner, 2026-12-22**: "park the full design for this
new decision". Nothing is measured, designed or built until it is
taken up. When it is, first: measure what a row per mutation in the
write's transaction costs (the pipeline benchmark and the HTTP load,
rounds alternated with and without it), then write the design.

## Ordering one client's requests (an older draft)

`draft_per-client-ordered-execution.md` (2026-04-27, from the
architecture chat, never built or ruled): the generated client gives
each of a tab's writes a rising `seq`; the server applies them in that
order, holds back early arrivals and drops repeats; reads wait for
that client's earlier writes; live events carry the `seq` and a
reconnect resumes from the last seen. The owner then: "what it can own
is order that happened inside a single client is ordered correctly
when executing in the server" and "if we got the ordering right, this
seems of massive massive value to most applications" (chat,
2026-04-24). In every source the client numbers its writes; none has
the server make an id and send it to the browser.

Where it meets the rulings since: it has the framework drop a repeated
write, which the owner's split above leaves to the developer, and it
requires a number on every write, where an id is "never required and
never made up" (piece 2). "One mutation in flight per page", in the
invariant above, gives a tab's writes their order with no number at
all. Which of the two the engine takes is not ruled.

## Questions the reviews say come before the engine's design

1. The invariant's wording: authority, not connectivity.
2. What "own and audit persistence of the writes" gives a developer:
   whether a handler or a page can ask if an attempt committed.
3. What a person sees when a write's answer does not arrive, and what
   happens to their input.
4. Whether a page carries the version it was rendered from, and a form
   submits it: two people editing one record overwrite each other
   without a word today, server rendering or not.
5. A live or stale indicator owned by the engine. An earlier decision
   left it to Datastar's events (`decision-live-updates.md`); that
   reason goes with Datastar.
6. The non-goals, said outright: offline-first, local-first
   collaboration, feedback ahead of the server's answer.
7. Whether pages must work without JavaScript.

Can wait: morphing, signals, islands, redirects, escaping.

Contradictions between the sources, for the design to settle:
optimistic updates (the note of 2026-03-15 wants them; the owner on
2026-04-25: "I don't want to explore optimistic ui"); whether signals
and unsaved input are reset or kept when the server's page arrives;
an explicit marker for input to keep, against relying on element ids.

## Light state in the client: the owner's answers, 2026-12-22

The design of the client's own state (signals) starts before the
write reference, which stays parked: the owner, "That's a more mission
critical to mvp". Six open points were put to the owner; the answers,
in the owner's words:

1. **What happens to signals when the server's page arrives** (reset
   or kept): "We should borrow this from datastar they've solved this
   problem."
2. **Unsaved input** (an explicit marker, or element ids): "Not sure
   ask tiger beetle and gpt".
3. **Derived signals**: "No derived possible".
4. **How handlers on elements are written and run**: "Ask gpt".
5. **Signals testable without a browser**: "This would be ideal but
   not sure how to do it".
6. **What the server sees of a signal**: "Maybe we shouldn't default
   to reading native forms but instead trust that js is always enabled
   and have one primitive for communicating data".

Read with the earlier words that stand (the extract of 2026-12-22):
the server is the truth and client state is ephemeral; signals are
primitive values declared in a script element; no optimistic updates;
pages are GETs and everything else is a POST; a component may be
opted out of being swapped; React is "the tenant not the landlord".

Answer 6 also answers one of the questions above: pages are not
required to work without JavaScript.

Later the same day, on handlers and on declaring signals, the owner:
"Im not sure about the small vocabulary. Should we stick to js? But
rewrite it if we see a signal. Also we landed on declaring signals
with sig explicitly". The design that follows from all of this, with
what is left to rule, is `client-light-state.md`.
