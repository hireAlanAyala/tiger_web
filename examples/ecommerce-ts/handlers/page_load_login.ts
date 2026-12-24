import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc } from "tigerweb-node";

// [route] .page_load_login
// match GET /login
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .page_load_login
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  // The account of the user signed in on this browser; none (no row)
  // when nobody is.
  return {
    account: db.query("SELECT email FROM users WHERE user_id = ?1", ctx.user),
  };
}

// [handle] .page_load_login
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .page_load_login
export function render(ctx: RenderContext, page: Page): void {
  // Who is signed in on this browser, if anyone.
  const account = ctx.prefetched.account;
  if (ctx.user !== null && account) {
    page.html(`<div data-user="${esc(ctx.user)}">Signed in as ${esc(account.email)}</div>`); return;
  }
  page.html("<div>Login</div>");
}
