import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";

// [route] .logout_everywhere
// match POST /logout/everywhere
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .logout_everywhere
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {};
}

// [handle] .logout_everywhere
export function handle(
  ctx: HandleContext,
): string | { status: string; session: { signIn: string; revoke: true } } {
  if (ctx.user === null) return "not_signed_in";
  // Every browser the user signed in on before now is signed out; this
  // one stays signed in, with a new cookie.
  return { status: "ok", session: { signIn: ctx.user, revoke: true } };
}

// [render] .logout_everywhere
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Signed out on every other browser</div>"); return;
    case "not_signed_in": page.html('<div class="error">Not signed in</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
