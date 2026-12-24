# Constraints

Here's `.add_todo` again. Each phase can do only one thing.

**Route** only reads the request.

```ts
// [route] .add_todo
// match POST /todos
export function route(req: RouteRequest): RouteResult | null {  // ← the request
  const title = String(JSON.parse(req.body || "{}").title || "");
  if (!title) return null;
  return { data: { title } };
}
```

**Prefetch** is the only phase that reads the database. It doesn't read it itself: it says what to read, and Kissly runs the queries.

```ts
// [prefetch] .add_todo
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {  // ← reads
  return { same: db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title) };
}
```

**Handle** is the only phase that saves to the database. Everything it saves goes in together, or not at all.

```ts
// [handle] .add_todo
export function handle(ctx: HandleContext, db: WriteDb): string {  // ← saves
  if (ctx.prefetched.same) return "taken";
  db.execute("INSERT INTO todos (id, title, added_at) VALUES (?1, ?2, ?3)",
    ctx.random.id("todo"), ctx.data.title, ctx.now);
  return "ok";
}
```

**Render** only builds the answer.

```ts
// [render] .add_todo
export function render(ctx: RenderContext): string {  // ← the answer
  switch (ctx.status) {
    case "ok": return "<p>Added.</p>";
    case "taken": return "<p>That todo is already on your list.</p>";
  }
  throw new Error("unreachable: " + ctx.status);
}
```

Each phase is given only what it may use: route and render get no database, and a prefetch's queries may only read. The build refuses a phase that is `async`, reads the clock, draws its own random numbers or calls another service, and while a phase runs, using one of those throws, from a helper it calls too.

The result: every phase of an operation is meant to be a pure function. Given the same input, it gives the same output and touches nothing else, so you can test each one on its own.

Kissly runs the side effects between the phases, and safely passes the data from one phase to the next.

## What this allows

- **Exact playback:** Kissly can keep what each call to your handlers was given and what it answered (in development, every call), so a request can be played back exactly and inspected.
- **Testing without a database:** give the handle phase some rows and check what it decides.
- **Checks before you run:** the build reads every query's SQL, so it refuses a prefetch that would write.

## Why side effects spread

Here's a plain function that checks whether a todo is taken. It's pure and easy to test:

```ts
function isTaken(todos: Todo[], title: string): boolean {
  return todos.some((todo) => todo.title === title);
}
```

Now say it has to look in the database itself:

```ts
async function isTaken(db: Db, title: string): Promise<boolean> {
  return (await db.get("SELECT id FROM todos WHERE title = ?", title)) !== undefined;
}
```

It's async now, it can fail, and it needs a connection. Every function that calls it has to change the same way, and so does every function that calls those. One side effect spreads to everything around it, until most of your code is hard to test or play back.

Every style of programming runs into this. Object-oriented code hides the side effect inside a method. Functional code wraps it in a type, and that type spreads the same way. Functional core, imperative shell and hexagonal architecture push it to the edges. None of them has figured out how to stop unsafe, hard-to-test side effect code from spreading.

Kissly gives side effects their own place, between the phases. Prefetch says what it needs and stays pure. Kissly runs the queries. Handle gets the rows and stays pure. Nothing on either side of a side effect has to change shape to use it.

And it isn't only a habit you have to keep. The build refuses what it can see in a phase, and at run time the clock, randomness and the outside throw. What neither can see, like state kept at the top of a module, `tiger-web replay --all` finds by playing every recorded request back.
