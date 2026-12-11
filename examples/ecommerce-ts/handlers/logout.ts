import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";

// [route] .logout
// match POST /logout
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .logout
export function prefetch(_msg: PrefetchMessage, _db: PrefetchDb) {
  return {};
}

// [handle] .logout
export function handle(_ctx: HandleContext): { status: string; session: "signOut" } {
  // The browser stays the same visitor; nobody is signed in on it.
  return { status: "ok", session: "signOut" };
}

// [render] .logout
export function render(_ctx: RenderContext): string {
  return "<div>Logged out</div>";
}
