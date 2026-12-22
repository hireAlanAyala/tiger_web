# Why Kissly

All software is mission-critical. When it fails, someone loses money, time or trust, and you lose customers and reputation.

Kissly is a framework built around one idea: correct software should be the easy path. It gives you a simple way of working that rules out whole families of mistakes, and tools that help you prove your code does what you meant.

When something does go wrong, Kissly keeps the failure with everything it saw, so you can play it back exactly, fix it, and keep it as a test.

# Operations

An operation is one thing a user can do, like adding a todo.

If you've used other frameworks, it's an API route: a request comes in, and an answer goes back.

You give each operation a name that starts with a dot, like `.add_todo`. It's like naming a variable: call it anything you want.

An operation is made of four small functions, called phases. You mark each one with a comment that names its phase and its operation:

```text
// [handle] .add_todo
   ───┬──── ────┬────
      │         └── the operation
      └── the phase
```

Here's a whole operation at a glance:

```rust
// [route] .add_todo
// match POST /todos
fn a(req) { /* read the request */ }

// [prefetch] .add_todo
fn b(ctx, db) { /* query the database */ }

// [handle] .add_todo
fn c(ctx, db) { /* decide and save to the database */ }

// [render] .add_todo
fn d(ctx) { /* build the answer */ }
```

The shared name, `.add_todo`, chains the four functions together. Call it anything you like. The function names don't matter.

## Phases

Every operation moves through four phases. Each phase may do only certain things, so side effects happen only where they're safe.

**1. Route:** takes in the user's input and names the action the other phases carry out.

```rust
// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {
    Some(AddTodo { title: req.param("title")?.to_string() })
}
```

**2. Prefetch:** runs queries on the database to get the data the action needs.

```rust
// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}
```

**3. Handle:** makes the decision, the same way every time, from that data alone.

```rust
// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}
```

**4. Render:** controls what goes back to the user.

```rust
// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>That todo is already on your list.</p>".into(),
    }
}
```

!!! note "Notes"
    An operation's phases can live in any file.

# Constraints

Here's `.add_todo` again. Each phase can do only one thing.

**Route** only reads the request.

```rust
// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {  // ← the request
    Some(AddTodo { title: req.param("title")?.to_string() })
}
```

**Prefetch** is the only phase that reads the database.

```rust
// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {  // ← reads
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}
```

**Handle** is the only phase that saves to the database. Everything it saves goes in together, or not at all.

```rust
// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {  // ← saves
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}
```

**Render** only builds the answer.

```rust
// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {  // ← the answer
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>That todo is already on your list.</p>".into(),
    }
}
```

Kissly checks these limits when it builds, so code that breaks one never runs.

The result: every phase of an operation is a pure function. Given the same input, it gives the same output and touches nothing else, so you can test each one on its own.

Kissly runs the side effects between the phases, and safely passes the data from one phase to the next. Programmers have chased this for decades, and until now it has been a discipline you had to keep by hand.

## What this allows

- **Exact playback:** Kissly keeps every phase's inputs and outputs, so any request can be played back exactly and inspected.
- **Testing without a database:** give the handle phase some rows and check what it decides.
- **Bug hunting at scale:** Kissly can run your code against simulated user inputs millions of times, because none of it touches the real world.
- **Checks before you run:** Kissly knows every query an operation will make, so it can check them when it builds.
- **And more.**

# Why side effects spread

Here's a plain function that checks whether a todo is taken. It's pure and easy to test:

```rust
fn is_taken(todos: &[Todo], title: &str) -> bool
```

Now say it has to look in the database itself:

```rust
async fn is_taken(db: &Db, title: &str) -> Result<bool>
```

It's async now, it can fail, and it needs a connection. Every function that calls it has to change the same way, and so does every function that calls those. One side effect spreads to everything around it, until most of your code is hard to test or play back.

Every style of programming runs into this. Object-oriented code hides the side effect inside a method. Functional code wraps it in a type, and that type spreads the same way. Functional core, imperative shell and hexagonal architecture push it to the edges. None of them has figured out how to stop unsafe, hard-to-test side effect code from spreading.

Kissly gives side effects their own place, between the phases. Prefetch says what it needs and stays pure. Kissly runs the queries. Handle gets the rows and stays pure. Nothing on either side of a side effect has to change shape to use it.

And it isn't a habit you have to keep. Kissly refuses any code that crosses the line, so it holds for every operation, whoever wrote it.

# A bug, played back

A shop shows 2 mugs left. Someone orders 3. The order goes through, and stock now reads -1.

You try it yourself and can't make it happen, because your test shop always has plenty of mugs.

In Kissly, a check that stock can never go below zero stops that order before anything is saved, and Kissly keeps the failure with everything it saw.

```rust
// [handle] .order_mugs
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    let left = ctx.prefetched.mugs.stock;
    let wanted = ctx.data.quantity;

    if left == 0 { return Status::SoldOut; }   // asks "is there any?"

    assert!(left - wanted >= 0);               // stock never goes below zero
    db.execute("UPDATE products SET stock = stock - ?1 WHERE id = 'mug'", wanted);
    Status::Ok
}
```

Play it back and you see why: 2 left, 3 wanted. The code only asked "is there any stock?" instead of "is there enough?". It fails the same way every time.

Change that one question:

```rust
    if left < wanted { return Status::NotEnough; }   // asks "is there enough?"
```

Play it back, and the order is turned away with "only 2 left". The recording stays as a test, so the bug can't quietly come back.

# Software that can't fail

Kissly borrows its rules from code that isn't allowed to fail: NASA's Power of 10 rules for spacecraft, and TigerBeetle, a database built to keep track of money. These rules aren't advice. Kissly enforces them twice: its compiler checks the code you write, and its runtime checks that code as it runs. Break a rule, and Kissly stops it before it can do harm.

Here's how each rule shows up in your code.

## Assert what must be true

```rust
assert!(ctx.data.title.len() <= 200);  // a title is never longer than 200
```

Write down what must always be true. If it's ever false, the work stops and Kissly keeps the case for you. An assert can't be caught or skipped, and it takes no message: the line itself says what went wrong.

## Put a limit on everything

```rust
db.query_all("SELECT id, title FROM todos ORDER BY id LIMIT 50")
```

Every list says how long it can get, and every operation has a time limit. A query with no `LIMIT` won't build.

## No hidden inputs

```rust
db.execute("INSERT INTO todos (title, added_at) VALUES (?1, ?2)", &ctx.data.title, ctx.now);
```

The time and random numbers come with the request, as `ctx.now` and `ctx.random`. Reading the system clock won't build, so a request played back sees the same time it saw the first time.

## Handle every outcome

```text
render for .add_todo is missing status: TooLong
```

Add a new status to handle and forget it in render, and the build tells you which one is missing.

Every one of these is enforced, not suggested. The compiler refuses code that breaks a rule, and the runtime stops anything that slips past it, so a broken rule never reaches your users.

# Limits

Everything in Kissly has a limit, and every limit is known ahead of time. Going over one gives you a clear failure, never a slow or stuck server.

## Limits you set

Some limits are yours to choose, right where the code is.

```rust
// [worker] .send_welcome
// timeout 30s
```

- **Rows per list:** each list query sets its own `LIMIT`.
- **Worker time limits:** each worker says how long it may run, with `// timeout`.
- **How often a cron runs:** each cron says it with `// every`.
- **Request body size:** set `body_max` in `.kissly`.
- **Worker processes:** choose how many run, up to 16.

## Limits Kissly sets

### Requests

- **Request body:** 4 KB by default, and 1 KB to 64 KB when you set it.
- **Open connections:** 128 at once.

### Database

- **Queries per prefetch:** 16.
- **Lists:** a list query with no `LIMIT` won't build.
- **Saves per handle:** 21.
- **One SQL statement:** 4,096 bytes, with up to 255 values.
- **Columns per row:** 32, each name up to 128 characters.
- **All the data for one operation:** 256 KB, including the rows prefetch read.

### Time

- **Each phase:** has 5 seconds to answer, or the request fails.
- **Sessions:** last 30 days.
- **Workers:** a time limit from 1 second to 10 minutes, and up to 16 running at once.

### Scheduled and live work

- **Crons:** up to 16, each running between once a second and once a day.
- **Live pages:** up to 64 open at once, 4 per visitor, and each lasts up to 10 minutes before it reconnects.

# Dev tools

Because every phase is pure, Kissly can run your code in ways other frameworks can't. Here's what comes with it.

- **Replay:** play any failure back exactly as it happened, and step through what each phase saw and decided.
- **The REPL:** run any single phase on its own, with recorded, generated or hand-written inputs. Replay one handle, try a different row in prefetch, or check what render shows for a status.
- **Replay diffs:** when a replay's answer changes, Kissly shows exactly what moved, like `stock: 8` becoming `stock: 9`.
- **Editable recordings:** save a request as plain text, change it, and run it again to try a "what if".
- **Regression tests:** keep the recordings of bugs you fixed. `kissly replay tests/` runs them all after every change.
- **Fuzzing:** Kissly throws random but valid user inputs at your operations to find the cases you didn't think of.
- **Simulation:** days of traffic, crashes and slow disks, run in minutes. The same seed gives the same run every time, so anything it finds can be played back.
- **Workload generators:** describe how your users behave in ordinary code, like signing up, adding todos and deleting them, and simulation plays it out at scale.
- **Fault injection:** worker timeouts, dropped connections and storage errors, injected on purpose and the same way every run.
- **Failures by hash:** every failure simulation finds gets a short reference that brings back the exact run.
- **Failure shrinking:** a failure found after fifty thousand steps is cut down to the few steps that still cause it.
- **The CFO:** short for continuous fuzzing orchestrator. It keeps fuzzing and simulating your code around the clock, and saves every failure it finds for you to replay.
- **Load testing:** `kissly benchmark` runs a mix of your operations at full speed and tells you how they hold up.
- **Tracing:** follow a single request through every phase, with the reference from its failure page.

# What Kissly promises

Each promise has an edge, and we'd rather tell you where it is.

- **Every failure can be played back exactly.** Playback runs your code on what it saw, and never sends an email or calls another service again.
- **Nothing is half saved.** A change is saved completely or not at all. An email that already went out can't be taken back, which is why it only goes after the save.
- **Checks always stop the work.** Write down what must always be true, like stock never going below zero. The moment it isn't, Kissly stops and keeps the case for you.
- **Bugs turn up before your users find them.** Kissly runs your code against simulated users, crashes and slow disks, days of traffic in minutes, and saves every failure as something you can play back.
- **Whole families of mistakes never run.** Kissly catches them before your code starts. Your own checks catch the rest.
- **Fixed bugs stay fixed.** Every recording you keep runs again after each change. It guards the bugs you kept.
- **One bad case can't sink the rest.** Every operation has limits, so no single one can run forever or take everything down with it.
