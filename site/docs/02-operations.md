# Operations

An operation is one thing a user can do, like adding a todo.

If you've used other frameworks, it's an API route: a request comes in, and an answer goes back.

You give each operation a name that starts with a dot, like `.add_todo`. It's like naming a variable: lowercase letters, digits and `_`, starting with a letter.

An operation is made of four small functions, called phases. You mark each one with a comment that names its phase and its operation:

```text
// [handle] .add_todo
   ───┬──── ────┬────
      │         └── the operation
      └── the phase
```

The shared name, `.add_todo`, chains the four functions together. The function names don't matter.

The examples in these docs are TypeScript, the language Kissly's SDK is written for today.

## Phases

Every operation moves through four phases. Each phase may do only certain things, so side effects happen only where they're safe.

**1. Route:** takes in the user's input and names the action the other phases carry out.

```ts
// [route] .add_todo
// match POST /todos
export function route(req: RouteRequest): RouteResult | null {
  const title = String(JSON.parse(req.body || "{}").title || "");
  if (!title) return null;
  return { data: { title } };
}
```

**2. Prefetch:** says which queries the action needs. Kissly runs them.

```ts
// [prefetch] .add_todo
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { same: db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title) };
}
```

**3. Handle:** makes the decision, the same way every time, from those rows alone.

```ts
// [handle] .add_todo
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (ctx.prefetched.same) return "taken";
  db.execute("INSERT INTO todos (id, title, added_at) VALUES (?1, ?2, ?3)",
    ctx.random.id("todo"), ctx.data.title, ctx.now);
  return "ok";
}
```

**4. Render:** controls what goes back to the user.

```ts
// [render] .add_todo
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": return "<p>Added.</p>";
    case "taken": return "<p>That todo is already on your list.</p>";
  }
  throw new Error("unreachable: " + ctx.status);
}
```

The types come from the SDK: `import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext } from "tigerweb-node";`.

!!! note "Notes"
    A request's phases can live in different files.
