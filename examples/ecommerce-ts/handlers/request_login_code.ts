import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .request_login_code
// match POST /login/request
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const email = String(parsed.email || "");
  if (email.length === 0) return null;
  return { id: "0".repeat(32), data: { email } };
}

// [prefetch] .request_login_code
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {};
}

// [handle] .request_login_code
export function handle(ctx: HandleContext, db: WriteDb): string {
  // Six digits from the action's randomness, kept as text: a code
  // may begin with 0, and `verify_login_code` compares the strings.
  const code = String(ctx.random.int("login_code", 1000000)).padStart(6, "0");
  // Milliseconds since the epoch, as `ctx.now` is.
  const expires_at = ctx.now + 600_000; // 10 minutes
  db.execute(
    "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, ?3) ON CONFLICT(email) DO UPDATE SET code = ?2, expires_at = ?3",
    ctx.data.email, code, expires_at,
  ).expectRows(1);
  return "ok";
}

// [render] .request_login_code
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Code sent</div>"); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
