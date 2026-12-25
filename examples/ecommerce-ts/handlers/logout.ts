import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";

// [route] .logout
// match POST /logout
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .logout
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {};
}

// [handle] .logout
export function handle(_ctx: HandleContext): { status: string; session: "signOut" } {
  // The browser stays the same visitor; nobody is signed in on it.
  return { status: "ok", session: "signOut" };
}

// [render] .logout
export function render(_ctx: RenderContext, page: Page): void {
  page.html("<div>Logged out</div>");
}
