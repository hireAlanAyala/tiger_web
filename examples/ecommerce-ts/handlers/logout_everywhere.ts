import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";

// [route] .logout_everywhere
// match POST /logout/everywhere
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .logout_everywhere
export function prefetch(_msg: PrefetchMessage, _db: PrefetchDb) {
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
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": return "<div>Signed out on every other browser</div>";
    case "not_signed_in": return '<div class="error">Not signed in</div>';
  }
  throw new Error("unreachable: " + ctx.status);
}
