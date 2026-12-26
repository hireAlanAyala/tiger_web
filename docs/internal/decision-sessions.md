# Sessions: a visitor and a user in one signed cookie

Decided 2026-12-11. Supersedes `decision-auth-pipeline.md` (the cookie
of one id and an "authenticated" flag) and the deferred "session as
writes" in `docs/plans/todo.md`. Expiry and revocation added the same
day ("A session ends", below).

## What

Every browser is a **visitor**, and on it a **user** may be signed in.
Both are 128-bit ids, held by one cookie the server signs:

```
__Host-tiger_id=<visitor: 32 hex>.<user: 32 hex>.<issued: 16 hex>.<HMAC-SHA256: 64 hex>
```

147 bytes, lowercase hex only, `Path=/; Secure; HttpOnly; SameSite=Lax;
Max-Age=31536000` (`src/framework/auth.zig`). The `__Host-` prefix and
`Secure` since 2026-12-22 (`docs/plans/audit-build-1.md`, section 4):
a browser keeps it only when the host itself set it over HTTPS or on
`http://localhost`, with `Path=/` and no `Domain`, so a sibling
subdomain can neither set nor shadow it. The parser reads it by its
exact name (`http.cookie_pairs_scan`: the header split on `;`, each
name trimmed and compared whole, with case); a request that carries
the name twice carries none, and the name before (`tiger_id`) is not
read, so every browser was a new visitor once. `issued` is the server's
time in milliseconds when it wrote the cookie. The MAC is over the 40
raw bytes of the three. A user of 0 means nobody is signed in. A cookie
of any other length (the 130-byte one before expiry, the 97-byte one
before visitors) is refused by its length, so its browser becomes a new
visitor.

- **A cross-site write is refused first** (`cross_site.zig`), before
  the identity is resolved: no visitor is minted and no cookie set, so
  a browser whose cookie the cross-site request did not carry keeps it.
  The failure page, outcome `failed`, no slot and no record.
- **Resolved once per request**, in `try_dispatch`, before anything else can
  answer it, and kept on the connection (`Connection.identity`) until
  the next request: a request that waits for the mutation turn, its
  connection or its slot, keeps the identity it had. Each slot takes it
  at dispatch (`PipelineSlot.identity`); the server's invariants pair
  the two.
- **No valid cookie, a new visitor.** No cookie, a forged one, one of
  the old format: the server mints a visitor (`resolve_identity`) with
  user 0, and the response sets its cookie.
- **Every CALL says who is asking.** Its args begin with the operation
  context, 40 bytes: `[time u64 BE][visitor 16 LE][user 16 LE]`
  (`protocol.operation_context_size`, protocol 11; since protocol 13
  the operation's random seed follows, 72 bytes,
  `decision-handler-random.md`). A worker's
  completion and a cron's run have no browser: both ids are 0, and the
  TypeScript SDK gives null for both. The SDK refuses a request CALL
  with no visitor, a completion or cron that names one, and a user with
  no visitor.
- **Handlers read `visitor` and `user`** (`req`, `msg`, `ctx`; 32 hex,
  `user` null for nobody). A prefetch parameter that is exactly
  `msg.visitor` or `msg.user` is one the server writes itself, as it
  does `msg.now`, so the request keeps one round trip; a null user is
  SQL NULL.
- **A handle signs in or out** by answering `session: { signIn: "<32
  hex>" }` or `session: "signOut"` (a Zig handle: `.session =
  .{ .sign_in = id }` or `.sign_out`). Signing out keeps the visitor
  and sets the user to 0: the browser is the same browser.
- **A handle revokes** by answering `session: { revoke: "<32 hex>" }`
  (every cookie of that user issued until now names nobody; this
  browser's cookie is not changed by it) or `session: { signIn: "<32
  hex>", revoke: true }` (the same, and this browser is signed in as
  that user with a cookie issued after the revoke, so it stays). Zig:
  `.revoke = id`, `.revoke_sign_in = id`.
- **On the wire**, after the status (`protocol.SessionByte`, protocol
  12): `0` none, `1` sign in, `2` sign out, `3` revoke, `4` revoke and
  sign in; `1`, `3` and `4` are followed by the user, 16 bytes LE.
- **The cookie is set only after the commit.** On the handler's page,
  and on the failure page that says the writes were saved and not
  shown. Every other failure page carries no session change, but does
  carry a new visitor's cookie: the browser keeps its id whatever
  happened to the request.
- **A session change ends the visitor's streams** (live updates,
  2026-12-11, `decision-live-updates.md`): when a sign-in or sign-out
  commits, every open stream of that visitor is ended, and the browser
  opens it again with the new cookie. A stream's identity is read from
  the cookie when it opens, and again when it is opened after its
  ten-minute lifetime.
- **Refused as a violation**: a session byte other than 0 to 4, a
  user of 0 after one that names a user, a change of a browser (sign
  in, sign out, revoke and sign in) from a completion or a cron. A
  completion or a
  cron may revoke: an account closed by a job signs its user out. The
  SDK refuses each at the handler's return, and `sessionAction` (the
  old name) by name.
- **Any session change from a GET is refused** (`.failed`, cause
  `get_writes`, not a violation), a live page's stream included: a GET
  only reads. The build refuses the handle (`get_writes`,
  `annotation_get_writes.zig`); the server's check is for what the build
  cannot read (`get_refusal` in `sidecar_answer.zig`). 2026-12-25.
- **A revoke from a read operation is refused**, as its writes would be
  (`.failed`, not a violation): the scanner counts a `[handle]` that
  names `revoke` as one that may write (`handle_may_write`), so it only
  happens when the project was not rebuilt.

## A session ends

A signed-in cookie names its user until one of these, checked in
`resolve_identity` (`session_over`) at the server's clock:

- **30 days after `issued`** (`constants.session_lifetime_ms`). Exactly
  30 days is still valid. **No renewal**: using the cookie does not
  move the stamp; a sign-in does.
- **`issued` more than 60 s after now**
  (`constants.session_issued_ahead_max_ms`). The server stamps with its
  own clock, so a later stamp means the clock stepped back since. Taken
  as it is, it would make the session last 30 days plus the step; NTP
  steps far less than a minute, so the margin costs no one a session in
  practice, and a larger step signs those browsers out, the safe side.
- **At or before its user's cutoff** (`tiger_web_revoked`, below).

A cookie whose session ended keeps its visitor and is rewritten in the
same response with user 0 and a new stamp (`Identity.user_ended`,
`cookie_stale`). Handlers see nobody signed in. `Max-Age` stays a year:
it keeps the visitor, which outlives any session.

### Revocation

- **The table**: `tiger_web_revoked (user BLOB PRIMARY KEY, before_ms
  INTEGER)`, created by the storage in every database, the framework's
  own (handlers cannot name it). A cookie of `user` with `issued <=
  before_ms` names nobody.
- **Written in the handle's own transaction**, after its writes and
  before its log entry (`StateMachine.revoke_write`); a handle whose
  transaction fails revokes nobody. A revoke with no writes still opens
  the transaction and has its log entry. The same statement pair
  deletes every cutoff older than 30 days before the entry's timestamp
  or the cutoff it records, whichever is earlier
  (`revocations.prune_below_ms`): no cookie that old is valid anyway.
  Each of the two can be ahead of the clock on its own, and a replay
  has both.
  The table holds at most the users revoked in the last 30 days.
- **The cutoff** (`Revocations.cutoff`) is the server's clock at the
  commit (not the operation's time, which can be ahead of it:
  `decision-operation-time.md`; a cookie is judged by the clock), raised
  to the newest stamp this process gave and to the newest cutoff known.
  Cutoffs only grow; a revoke after the clock stepped back still covers
  every cookie the server stamped before it.
- **A sign-in's stamp** (`Revocations.stamp`, after the commit) is the
  server's clock, too, raised to one past the newest cutoff known, so a
  revoke-and-sign-in's own cookie, or any sign-in after the clock
  stepped back, is never at or before a cutoff.
- **The log**: the entry's header has a `revoke` byte, and the body
  ends with the record `[user 16 LE][before_ms i64 LE]` (WAL format 3).
  `replay` and `query` apply it with its prune, as the server did. The
  record has room in the entry's bound: the RESULT that asked for it
  has 31 bytes that are not logged (`WalType`'s comptime check).
- **Read path**: the state machine keeps the newest 256 cutoffs and a
  floor, the newest it let go of (`revocations.zig`,
  `constants.revocations_cache_max`), loaded from the table at start.
  The server is the table's one writer and tells the cache after each
  commit, so the cache is exact: a user with an entry is answered from
  it, a user without one whose cookie is newer than the floor is valid,
  and only a cookie at or before the floor costs one point read
  (`Storage.revoked_read`). Under `constants.verify` every check also
  reads the table and asserts the cache agrees.
- **Streams**: a revoke ends every open stream of that user, of any
  visitor, when it commits (`live.user_end`). A stream's user is
  resolved in the call that opens it, so none opens between the check
  and the commit.

## Why

- **The framework owns identity; the project owns accounts.** The
  server can tell a browser from another and carry a signed claim; it
  cannot know what a user is. The example makes a user from an email
  the first time it signs in, with an id of its own
  (`ctx.random.id("user")`; until 2026-12-25 the visitor's id, so a
  second email could never sign up on one browser), and finds it by
  email after (`examples/ecommerce-ts/handlers/verify_login_code.ts`).
  Before this, logging in re-signed the browser's own id, so a person's
  id was that of the first browser they used.
- **No session table.** A table means a read on every request, a write
  on every sign-in and sign-out, and a schema the framework would own
  in every project. The cookie is checked by one HMAC. Revocation adds
  a table of cutoffs, not of sessions: written only by a revoke, read
  only for a cookie older than the cache's floor. Its cache scan costs
  0.2 to 0.6 µs against a full cache, beside the HMAC's 7 to 9 µs in
  the same benchmark (`hmac_session_benchmark.zig`, 2026-12-11).
- **A stamp in the cookie, not a session id.** Expiry and a cutoff both
  need only the time a cookie was written, which the MAC covers; a
  session id would need the session table.
- **An exact cache, not a filter.** A Bloom filter or a guess would
  either read the table for most signed-in requests or let a revoked
  cookie through. The server writes every row, so the newest N and a
  floor answer exactly, and the floor only moves when a rare revoke
  pushes one out.
- **After the commit, or not at all.** A cookie set by an answer whose
  writes rolled back would sign in a user whose account was never
  made. The page of writes saved and not shown is the one failure that
  committed, so it is the one that carries the change.
- **One context for every CALL.** The time already began every CALL's
  args (`decision-operation-time.md`); who is asking is the same kind
  of fact, the same for every CALL of an operation.

## What it does not do

- **Sign-out is per browser.** It rewrites this browser's cookie; a
  copy of the old one taken elsewhere stays valid until its 30 days end
  or its user is revoked. A project that wants "sign out everywhere"
  answers a revoke (the example's `logout_everywhere.ts`).
- **A request that waits keeps its identity.** A request resolved
  before a revoke committed, then waiting for the mutation turn, runs
  as the user it resolved to. It was sent before the revoke; the next
  request is refused.
- **A clock set back across a restart.** A new process knows the
  newest cutoff (from the table) but not the stamps the old one gave.
  A cookie stamped up to 60 s ahead of the new clock and revoked right
  after the restart gets a cutoff of the new clock's time, and escapes
  that revoke until its clock catches up (at most 60 s).
- **Pruning is by the wall clock.** A clock set years ahead and back
  prunes cutoffs early; the cookies they covered would be expired by
  that clock, not by the real one.
- **A restored copy of the database forgets later revocations.** The
  table is in the database; start-up recovery does not replay the log
  into it (`decision-wal-dispatch-crash.md`), and a copy restored from
  before a revoke does not have it. `tiger-web replay` does apply them.
- **No `Secure` attribute.** The server does not know whether a proxy
  in front of it speaks TLS.
- **No rotation** of the visitor id or of the key. A new key makes every
  browser a new visitor and signs everyone out.
- **No cookie on an unmapped answer.** A request no route takes is
  answered before any handler, without one.

These are listed in `docs/plans/todo.md` ("Sessions, what the first
version does not do").

## Alternatives

- **A session table in the database** (session id in the cookie, user
  in a row). Gives revocation and server-side expiry. Rejected: a read
  per request and a write per sign-in. The cutoff table gives the same
  revocation with no read for nearly every request.
- **A generation number per user** (in the cookie, compared with a
  table). Needs a read of every signed-in user's row, or a cache of
  every user; a cutoff by time needs only the revoked ones.
- **Renewal on use** (a sliding 30 days). Every request of a signed-in
  browser would set a cookie, and a stolen cookie in use would never
  end. Rejected; a project that wants longer sessions signs in again.
- **Revocations only in memory.** Lost at a restart, so a revoked
  cookie would come back. The table is in the handle's transaction and
  the log, as every write is.
- **The user's id in the cookie and nothing else.** Loses the browser's
  identity at sign-out, and a project could not tie what a visitor did
  before signing in to the account it signs into.
- **Session changes as writes the framework reads back.** The framework
  would have to know the project's table. A field of the handle's
  answer says the same with nothing to learn.
