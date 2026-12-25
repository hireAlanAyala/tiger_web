import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { assert } from "tigerweb-node";

// [route] .verify_login_code
// match POST /login/verify
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const email = String(parsed.email || "");
  const code = String(parsed.code || "");
  if (email.length === 0 || code.length !== 6) return null;
  return { id: "0".repeat(32), data: { email, code } };
}

// [prefetch] .verify_login_code
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    login_code: db.query("SELECT email, code, expires_at FROM login_codes WHERE email = ?1", ctx.data.email),
    user: db.query("SELECT user_id FROM users WHERE email = ?1", ctx.data.email),
  };
}

// [handle] .verify_login_code
export function handle(
  ctx: HandleContext, db: WriteDb,
): string | { status: string; session: { signIn: string } } {
  const entry = ctx.prefetched.login_code;
  if (!entry) return "invalid_code";
  if (entry.code !== ctx.data.code) return "invalid_code";
  // Both in milliseconds since the epoch: `request_login_code` stored
  // its own `ctx.now` plus ten minutes.
  if (entry.expires_at < ctx.now) return "code_expired";
  // Consume the code.
  db.execute("DELETE FROM login_codes WHERE email = ?1", ctx.data.email).expectRows(1);
  // Sign in as the user with this email. The first time, the user is
  // made, with the id of the browser it signs in on: the framework
  // minted that id for this browser alone, and every later sign-in, on
  // any browser, finds the user by its email.
  const user = ctx.prefetched.user;
  if (user) return { status: "ok", session: { signIn: user.user_id } };
  assert(ctx.visitor !== null, "a request has a visitor");
  db.execute("INSERT INTO users (user_id, email) VALUES (?1, ?2)", ctx.visitor, ctx.data.email);
  return { status: "ok", session: { signIn: ctx.visitor } };
}

// [render] .verify_login_code
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Verified</div>"); return;
    case "invalid_code": page.html('<div class="error">Invalid code</div>'); return;
    case "code_expired": page.html('<div class="error">Code expired</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
