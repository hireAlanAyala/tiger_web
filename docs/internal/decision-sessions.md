# Sessions: a visitor and a user in one signed cookie

Decided 2026-12-11. Supersedes `decision-auth-pipeline.md` (the cookie
of one id and an "authenticated" flag) and the deferred "session as
writes" in `docs/plans/todo.md`.

## What

Every browser is a **visitor**, and on it a **user** may be signed in.
Both are 128-bit ids, held by one cookie the server signs:

```
tiger_id=<visitor: 32 hex>.<user: 32 hex>.<HMAC-SHA256: 64 hex>
```

130 bytes, lowercase hex only, `Path=/; HttpOnly; SameSite=Lax;
Max-Age=31536000` (`src/framework/auth.zig`). The MAC is over the two
ids' 32 raw bytes. A user of 0 means nobody is signed in.

- **Resolved once per request**, in `try_dispatch`, before anything can
  answer it, and kept on the connection (`Connection.identity`) until
  the next request: a request that waits for the mutation turn, its
  connection or its slot, keeps the identity it had. Each slot takes it
  at dispatch (`PipelineSlot.identity`); the server's invariants pair
  the two.
- **No valid cookie, a new visitor.** No cookie, a forged one, one of
  the old format: the server mints a visitor (`resolve_identity`) with
  user 0, and the response sets its cookie.
- **Every CALL says who is asking.** Its args begin with the operation
  context, 40 bytes: `[now_ms u64 BE][visitor 16 LE][user 16 LE]`
  (`protocol.operation_context_size`, protocol 11). A worker's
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
  .{ .sign_in = id }` or `.sign_out`). On the wire, after the status:
  `0` none, `1` and the user (16 bytes LE), `2` sign out
  (`protocol.SessionByte`). Signing out keeps the visitor and sets the
  user to 0: the browser is the same browser.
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
- **Refused as a violation**: a session byte other than 0, 1 or 2, a
  sign-in as user 0, any session change from a completion or a cron,
  and one from the render of a stream. The SDK refuses each at the handler's return, and `sessionAction`
  (the old name) by name.

## Why

- **The framework owns identity; the project owns accounts.** The
  server can tell a browser from another and carry a signed claim; it
  cannot know what a user is. The example makes a user from an email
  the first time it signs in, with the visitor's id, and finds it by
  email after (`examples/ecommerce-ts/handlers/verify_login_code.ts`).
  Before this, logging in re-signed the browser's own id, so a person's
  id was that of the first browser they used.
- **No session table.** A table means a read on every request, a write
  on every sign-in and sign-out, and a schema the framework would own
  in every project. The cookie is checked by one HMAC (0.4 µs). What
  that gives up is below.
- **After the commit, or not at all.** A cookie set by an answer whose
  writes rolled back would sign in a user whose account was never
  made. The page of writes saved and not shown is the one failure that
  committed, so it is the one that carries the change.
- **One context for every CALL.** The time already began every CALL's
  args (`decision-operation-time.md`); who is asking is the same kind
  of fact, the same for every CALL of an operation.

## What it does not do

- **No revocation.** Signing out rewrites this browser's cookie; a copy
  of the old one taken elsewhere stays valid for its year, and can open
  a live page's stream as it can make any request. Nothing but a
  sign-out ends a session.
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
  in a row). Gives revocation and server-side expiry. Rejected for now:
  a read per request and framework-owned schema in every project; live
  streams are in the one process's memory, so a sign-out closes them
  without it.
- **The user's id in the cookie and nothing else.** Loses the browser's
  identity at sign-out, and a project could not tie what a visitor did
  before signing in to the account it signs into.
- **Session changes as writes the framework reads back.** The framework
  would have to know the project's table. A field of the handle's
  answer says the same with nothing to learn.
