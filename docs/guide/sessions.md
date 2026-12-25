# Sessions: who is asking, signing in and out

Every request knows two things about the browser that sent it:

- `visitor`: the browser's id, 32 hex characters. The server gives a
  browser one the first time it comes, in a signed cookie, and it stays
  the same across sign-ins and sign-outs.
- `user`: the user signed in on that browser, 32 hex characters, or
  `null` when nobody is.

What a user is, and how they prove it, is yours: a table of accounts,
a login code, a password. The framework only remembers, in the cookie,
which user a browser signed in as.

## Reading them

Every function of a request is given both:

```ts
export function route(req: RouteRequest) { /* req.visitor, req.user */ }
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) { /* ctx.visitor, ctx.user */ }
export function handle(ctx: HandleContext, db: WriteDb) { /* ctx.visitor, ctx.user */ }
export function render(ctx: RenderContext, page: Page) { /* ctx.visitor, ctx.user */ }
```

A prefetch may pass `ctx.visitor` or `ctx.user` to a query as they are.
A null user is SQL `NULL`, so a query for the user's row finds none:

```ts
// [prefetch] .page_load_login
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    account: db.query("SELECT email FROM users WHERE user_id = ?1", ctx.user),
  };
}
```

The action a worker names, its failure action and a cron's run
are not asked for by a browser: their `ctx.visitor` and `ctx.user` are
`null`. A worker's own function is given neither.

## Signing in and out

A `handle` signs the browser in by returning the user's id as
`session`, and out with `"signOut"`:

```ts
// [handle] .verify_login_code
export function handle(ctx: HandleContext, db: WriteDb) {
  // ... the code checked ...
  const user = ctx.prefetched.user;
  if (user) return { status: "ok", session: { signIn: user.user_id } };
  // The first sign-in makes the account, with an id of its own.
  const user_id = ctx.random.id("user");
  db.execute("INSERT INTO users (user_id, email) VALUES (?1, ?2)", user_id, ctx.data.email);
  return { status: "ok", session: { signIn: user_id } };
}

// [handle] .logout
export function handle(_ctx: HandleContext) {
  return { status: "ok", session: "signOut" };
}
```

- The id is 32 hex characters and not all zero.
- Leave `session` out when nothing changes. `session: undefined` fails
  the action: it is what a misspelt name gives, and would sign nobody
  in.
- Give an account an id of its own (`ctx.random.id("user")`), never
  `ctx.visitor`. The visitor is the browser, and one browser may sign up
  several accounts: with the visitor's id, the second one's `INSERT`
  breaks the primary key, and that person can never sign up there.
- The browser keeps its `visitor` when it signs out; `user` becomes
  `null` on its next request.
- The sign-in or sign-out takes effect only if the handle's writes are
  saved. If a write fails, or the request fails for any other reason,
  nobody is signed in or out.
- A GET cannot sign in or out: a browser sends one by itself, for a
  link or a preview, and another site can make it send one. The build
  refuses it (`get_writes`); match `POST`, and sign out with a form or a
  button.
- An action a worker submits and a cron cannot sign in or out:
  there is no browser to tell. The SDK refuses it.
- Signing in or out ends the browser's open [live pages'](live-partial-updates.md)
  streams. The pages open them again by themselves, and come back
  rendered for the new user.

## How long a sign-in lasts

A sign-in lasts 30 days from the moment it was made. Using the site
does not extend it; signing in again starts a new 30 days. After that
the browser's next request has `user` null, and the browser keeps its
`visitor`.

## Signing a user out everywhere

A sign-out only changes the browser that asked. To end a user's
sign-ins on every browser, a `handle` revokes the user:

```ts
// Sign this user out on every browser, this one included.
return { status: "ok", session: { revoke: userId } };

// Sign out every other browser, and keep this one signed in.
return { status: "ok", session: { signIn: ctx.user, revoke: true } };
```

The example's `handlers/logout_everywhere.ts` does the second.

- Every browser signed in as that user before the revoke is signed out
  on its next request, and its live pages are closed at once.
- `{ signIn, revoke: true }` signs this browser in again after the
  revoke, so it stays signed in.
- A revoke takes effect only if the handle's writes are saved, as a
  sign-in does.
- An action a worker submits and a cron may revoke (`{ revoke: userId }`),
  for an account closed by a job. They cannot sign a browser in.
- A handle that revokes is a write, even with no `db` call: rebuild the
  project after adding one.

## What a session does not do

- A sign-out changes this browser's cookie. A copy of the cookie taken
  before it is still signed in until its 30 days end or its user is
  revoked, live pages included.
- The cookie is `__Host-tiger_id`, `Secure`, `HttpOnly` and
  `SameSite=Lax`. A browser keeps a `Secure` cookie only over HTTPS or
  on `http://localhost`: a site served over plain HTTP to any other
  host (a phone on the local network, say) gets no cookie back, so
  every request is a new visitor and nobody can stay signed in.
- A write from another site is refused before any handler runs
  ("This could not be done"). A request that is not a GET passes when
  the browser says it comes from the site itself (`Sec-Fetch-Site:
  same-origin`, or `none` for one typed in the address bar); without
  that header, when its `Origin` is the address it was sent to; and
  when it carries neither, as a script or `curl` sends it. A form or a
  `fetch` from another site cannot sign a browser in or change
  anything. A link from another site is a GET and works, and a GET only
  reads.
- Changing the server's key (`SECRET_KEY`) signs everyone out and
  makes every browser a new visitor.
