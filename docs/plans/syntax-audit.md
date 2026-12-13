# Syntax audit

The owner is reviewing what a developer writes, one piece at a time
(started 2026-12-13). Each piece is looked at on the surface: how it has
to be written today. The architecture chat is asked whether it is
correct, and the owner gives the verdict. Nothing is built during the
audit unless the owner says so for a piece; what a verdict asks of the
code is listed under "Owed" and worked after.

What comes after the audit, in the owner's order: the poly-language
adapters (which "will expose the correct adapter primitives for all
languages. Including the typescript"), an agent building a small project
in an isolated machine with its issues documented, then a real
application.

## The pieces

1. The annotations and the file. **Reviewed 2026-12-13.**
2. Route: `// match`, `// query`, what `route` is given and returns.
3. Prefetch: named `db.query` and `db.queryAll`, parameters, one trip
   and two.
4. Handle: `ctx`, `db.execute`, the status it returns.
5. Statuses: plain strings, and the render that must cover each.
6. Render: a string, `esc` and the helpers, Datastar pages.
7. Identity and sessions: visitor, user, sign in, sign out, revoke.
8. Time and randomness: `now`, `random.id`, `.int`, `.bytes`.
9. Assertions and helpers: `assert`, `unreachable`, `price`, `shortId`.
10. Workers: `// [worker]`, `// timeout`, `worker.name(id, body)`, the
    completion and `ctx.outcome`.
11. Crons: `// [cron]`, `// every`.
12. Live pages: `// live`.
13. Schema and rules: `schema.sql`, migrations, `schema apply`.
14. Project files: `.tigerweb`, `package.json`, the generated
    `tigerweb/` directory.
15. The CLI and its flags.
16. The text form of a CALL (`failures --export`, `replay`).

## 1. The annotations and the file

As written today (the scaffold's handler):

```ts
// [route] .create_item
// match POST /
export function route(req: RouteRequest): RouteResult | null { ... }

// [prefetch] .create_item
export function prefetch() { return {}; }

// [handle] .create_item
export function handle(ctx: HandleContext, db: WriteDb): string { ... }

// [render] .create_item
export function render(_ctx: RenderContext): string { ... }
```

A comment above each function: the phase in brackets, a dot, the
operation's name. Directives are further comment lines under it
(`// match`, `// query`, `// live`, `// timeout`, `// every`). Nothing
is registered in code; `tiger-web build` scans the comments.

### The owner's verdict, 2026-12-13

- **The function's name is not checked against its phase.** "We don't
  care to validate the function names with their phase."
- **Phases may be anywhere.** "We don't care if the operations are
  scattered between files or all in one file for the phases."
- **A skipped phase is still written.** "Skipped phases must still be
  documented. This makes it obvious so that we can see that they were
  explicitly skipped." So the annotation with no function under it
  stays, and a phase is never left out silently.

What follows from it (the session's reading, not the owner's words): the
annotation is the declaration, and it binds the function under it. That
is why the operation's name is on every phase: each annotation stands
alone, wherever its function is. The chat's proposal to declare the
operation once per file (`// [operation] .name`) does not fit this and
is not taken up. The leading dot was not ruled on; it stays as it is.

### The chat's view (2026-12-13)

Keep the comment annotations, generated registration and the operation
as the unit. It found no decision in its history that required the
repeated name, the dot or the fixed function names. Against the
alternatives: decorators differ per language; an exported object imposes
a structure; registration calls make a declaration executable; a file
name as the operation's name means a rename renames the operation. It
would let an absent handle be absent (the owner decided the opposite)
and would declare the operation once per file (not taken up).

Framework, the same in every language: the operation's name, the
phases, the annotation's words, route matching, which phases are
required. The adapter's own: how a function is declared and exported,
the comment mark, types, how a phase maps to a function.

### Owed (the code does not yet do what the verdict says)

Read from the code on 2026-12-13, not yet reproduced in a test. The
first is recorded as mission critical at the top of `todo.md`: a handle
under another name never runs and its writes are never made, and two
operations in one file run the first one's functions, both without a
word from the build.

- **The TypeScript adapter finds a phase by a fixed name in one module
  per operation**, not by its annotation. `codegen.ts` keeps one file
  per operation and the sidecar calls `mod.route`, `mod.prefetch`,
  `mod.handle`, `mod.render` (`dispatch.ts`). So today a `[handle]`
  above a function of another name, or a phase in a second file, is not
  the function that runs; a phase the module does not export under its
  fixed name is treated as absent. The verdict needs the scanner to
  record the function each annotation is above (its name and file) and
  the adapter to call exactly that. This is also the adapter primitive
  every language needs: an annotation bound to a callable.
- **Only a handle may be skipped today**; a route, prefetch or render
  annotation with no function is an error. Whether any other phase may
  be skipped is for the piece that owns it (2, 3, 6).
- What the build says for two operations in one file was not checked;
  under the verdict it must simply work.
