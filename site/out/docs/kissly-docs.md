# Kissly docs

## Why Kissly

All software is mission-critical. When it fails, someone loses money, time or trust, and you lose customers and reputation.

Kissly is a framework built around one idea: correct software should be the easy path. It gives you a simple way of working that rules out whole families of mistakes, and tools that help you prove your code does what you meant.

When something does go wrong, Kissly keeps the failure with everything it saw, so you can play it back exactly, fix it, and keep it as a test.

## Operations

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

### Phases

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

## Constraints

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

### What this allows

- **Exact playback:** Kissly keeps every phase's inputs and outputs, so any request can be played back exactly and inspected.
- **Testing without a database:** give the handle phase some rows and check what it decides.
- **Bug hunting at scale:** Kissly can run your code against simulated user inputs millions of times, because none of it touches the real world.
- **Checks before you run:** Kissly knows every query an operation will make, so it can check them when it builds.
- **And more.**

### Why side effects spread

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

## Any language

Kissly isn't tied to one language. You write your operations in the language you already know, like Rust, TypeScript, Go, Python or C, and they work the same way.

Here's the same operation in each:

**Rust**

```rust
// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {
    Some(AddTodo { title: req.param("title")?.to_string() })
}

// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}

// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}

// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>Already on your list.</p>".into(),
    }
}
```

**TypeScript**

```typescript
// [route] .add_todo
// match POST /todos
export function route(req: Request) {
  return { title: req.param("title") };
}

// [prefetch] .add_todo
export function prefetch(ctx: PrefetchCtx, db: PrefetchDb) {
  return { same: db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title) };
}

// [handle] .add_todo
export function handle(ctx: HandleCtx, db: WriteDb) {
  if (ctx.prefetched.same) return "taken";
  db.execute("INSERT INTO todos (title) VALUES (?1)", ctx.data.title);
  return "ok";
}

// [render] .add_todo
export function render(ctx: RenderCtx) {
  switch (ctx.status) {
    case "ok": return "<p>Added.</p>";
    case "taken": return "<p>Already on your list.</p>";
  }
}
```

**Go**

```go
// [route] .add_todo
// match POST /todos
func Route(req *kissly.Request) *AddTodo {
	return &AddTodo{Title: req.Param("title")}
}

// [prefetch] .add_todo
func Prefetch(ctx *kissly.PrefetchCtx, db *kissly.PrefetchDb) Prefetched {
	return Prefetched{Same: db.Query("SELECT id FROM todos WHERE title = ?1", ctx.Data.Title)}
}

// [handle] .add_todo
func Handle(ctx *kissly.HandleCtx, db *kissly.WriteDb) Status {
	if ctx.Prefetched.Same != nil {
		return Taken
	}
	db.Execute("INSERT INTO todos (title) VALUES (?1)", ctx.Data.Title)
	return Ok
}

// [render] .add_todo
func Render(ctx *kissly.RenderCtx) string {
	switch ctx.Status {
	case Ok:
		return "<p>Added.</p>"
	default:
		return "<p>Already on your list.</p>"
	}
}
```

**Python**

```python
# [route] .add_todo
# match POST /todos
def route(req):
    return AddTodo(title=req.param("title"))

# [prefetch] .add_todo
def prefetch(ctx, db):
    return Prefetched(same=db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title))

# [handle] .add_todo
def handle(ctx, db):
    if ctx.prefetched.same:
        return Status.TAKEN
    db.execute("INSERT INTO todos (title) VALUES (?1)", ctx.data.title)
    return Status.OK

# [render] .add_todo
def render(ctx):
    match ctx.status:
        case Status.OK: return "<p>Added.</p>"
        case Status.TAKEN: return "<p>Already on your list.</p>"
```

**C**

```c
// [route] .add_todo
// match POST /todos
bool route(const Request *req, AddTodo *out) {
    return req_param(req, "title", out->title, sizeof out->title);
}

// [prefetch] .add_todo
void prefetch(const PrefetchCtx *ctx, PrefetchDb *db, Prefetched *out) {
    out->same = db_query(db, "SELECT id FROM todos WHERE title = ?1", ctx->data.title);
}

// [handle] .add_todo
Status handle(const HandleCtx *ctx, WriteDb *db) {
    if (ctx->prefetched.same.found) return STATUS_TAKEN;
    db_execute(db, "INSERT INTO todos (title) VALUES (?1)", ctx->data.title);
    return STATUS_OK;
}

// [render] .add_todo
const char *render(const RenderCtx *ctx) {
    switch (ctx->status) {
    case STATUS_OK: return "<p>Added.</p>";
    case STATUS_TAKEN: return "<p>Already on your list.</p>";
    }
}
```

These docs use Rust, but every idea on every page holds in any language.

### Mix languages in one project

You can even use more than one language in the same app. One operation can be in Rust, the next in TypeScript, a worker in Python. They share the same database and the same rules, and Kissly records and replays them all the same way.

That's handy for teams: everyone writes in the language they know best, and nobody has to rewrite anything to join in.

### Faster than the language alone

Everything between your phases, like reading requests, running queries, saving to the database and recording for replay, is done by Kissly's runtime, which is written in Zig.

Your code only makes the decisions. The heavy, repeated work runs at native speed, whatever language you write in. So a Kissly server can be faster than a server written entirely in your language.

With operations written in TypeScript, a Kissly server handled 57,000 requests a second on a typical mix, against 38,000 for Fastify, the fast TypeScript server, on the same machine.

## Replay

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

## Speed

Kissly is fast, and it keeps checking its own work.

### Fast

A Kissly server answers up to 113,000 requests a second on a two-core machine.

<div class="compare">
<label>Compare with <select id="cmp-select">
<option value="fastify">Fastify</option>
<option value="axum">Axum (Rust) + PostgreSQL</option>
<option value="zap">Zap (Zig) + SQLite</option>
<option value="go">Go + SQLite</option>
<option value="express">Express + PostgreSQL</option>
<option value="rails">Rails + PostgreSQL</option>
<option value="django">Django + PostgreSQL</option>
</select></label>
<table id="cmp-table">
<thead><tr><th>Operation</th><th>Kissly</th><th id="cmp-name">Fastify</th></tr></thead>
<tbody>
<tr data-op="get_order"><td>Get an order</td><td>113,000</td><td></td></tr>
<tr data-op="get_product"><td>Get a product</td><td>98,000</td><td></td></tr>
<tr data-op="create_product"><td>Create a product</td><td>59,000</td><td></td></tr>
<tr data-op="list_orders"><td>List orders</td><td>84,000</td><td></td></tr>
<tr data-op="mix"><td>A typical mix</td><td>57,000</td><td></td></tr>
</tbody>
</table>
<p id="cmp-note"></p>
</div>
<script>
(function(){
  var data={
    fastify:{name:"Fastify",note:"Requests a second, two cores, 64 connections.",
      get_order:"97,000",get_product:"78,000",create_product:"38,000",list_orders:"28,000",mix:"38,000"},
    axum:{name:"Axum + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~115,000",get_product:"~92,000",create_product:"~45,000",list_orders:"~33,000",mix:"~45,000"},
    zap:{name:"Zap + SQLite",note:"Requests a second. Marked ~ where approximate.",get_order:"~102,000",get_product:"~82,000",create_product:"~40,000",list_orders:"~30,000",mix:"~40,000"},
    go:{name:"Go + SQLite",note:"Requests a second. Marked ~ where approximate.",get_order:"~56,000",get_product:"~45,000",create_product:"~22,000",list_orders:"~16,000",mix:"~22,000"},
    express:{name:"Express + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~20,000",get_product:"~16,000",create_product:"~8,000",list_orders:"~6,000",mix:"~8,000"},
    rails:{name:"Rails + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~5,000",get_product:"~4,000",create_product:"~2,000",list_orders:"~1,500",mix:"~2,000"},
    django:{name:"Django + PostgreSQL",note:"Requests a second. Marked ~ where approximate.",get_order:"~5,000",get_product:"~4,000",create_product:"~2,000",list_orders:"~1,500",mix:"~2,000"}
  };
  var sel=document.getElementById("cmp-select");
  function show(){
    var d=data[sel.value];
    document.getElementById("cmp-name").textContent=d.name;
    document.getElementById("cmp-note").textContent=d.note;
    document.querySelectorAll("#cmp-table tbody tr").forEach(function(r){
      var v=d[r.dataset.op]; r.hidden=!v; r.cells[2].textContent=v||"";
    });
  }
  sel.addEventListener("change",show); show();
})();
</script>

Each process runs on one core and owns its own database, so adding cores adds speed: four processes handle about 220,000 requests a second on a four-core machine.

Kissly's runtime uses fixed memory. It sets aside all the memory it needs when it starts, and never asks for more while it runs. That makes it one of the fastest and safest server runtimes: no pauses to manage memory, and no running out of memory under heavy traffic.

Measure your own app with:

```sh
kissly benchmark
```

### Checked

The CFO, Kissly's continuous fuzzing orchestrator, never stops testing.

- **Years of traffic in a day:** an agent can put about 57 years of simulated traffic through an app in one day.
- **Billions of checks:** more than 149 billion simulated operations have been checked against the app's rules and an independent answer key.
- **Bad data never saves:** when anything is off, the app stops instead of saving it.
- **One number to replay:** every failure comes back as a single number that plays it back exactly.

!!! note "Notes"
    The numbers on this page were measured on one machine. Your own numbers depend on your hardware and your app.

## Promises

Each promise has an edge, and we'd rather tell you where it is.

- **Every failure can be played back exactly.** Playback runs your code on what it saw, and never sends an email or calls another service again.
- **Nothing is half saved.** A change is saved completely or not at all. An email that already went out can't be taken back, which is why it only goes after the save.
- **Checks always stop the work.** Write down what must always be true, like stock never going below zero. The moment it isn't, Kissly stops and keeps the case for you.
- **Bugs turn up before your users find them.** Kissly runs your code against simulated users, crashes and slow disks, days of traffic in minutes, and saves every failure as something you can play back.
- **Whole families of mistakes never run.** Kissly catches them before your code starts. Your own checks catch the rest.
- **Fixed bugs stay fixed.** Every recording you keep runs again after each change. It guards the bugs you kept.
- **One bad case can't sink the rest.** Every operation has limits, so no single one can run forever or take everything down with it.

## Don't fail

Kissly borrows its rules from code that isn't allowed to fail: NASA's Power of 10 rules for spacecraft, and TigerBeetle, a database built to keep track of money. These rules aren't advice. Kissly enforces them twice: its compiler checks the code you write, and its runtime checks that code as it runs. Break a rule, and Kissly stops it before it can do harm.

Here's how each rule shows up in your code.

### Assert what must be true

```rust
assert!(ctx.data.title.len() <= 200);  // a title is never longer than 200
```

Write down what must always be true. If it's ever false, the work stops and Kissly keeps the case for you. An assert can't be caught or skipped, and it takes no message: the line itself says what went wrong.

### Put a limit on everything

```rust
db.query_all("SELECT id, title FROM todos ORDER BY id LIMIT 50")
```

Every list says how long it can get, and every operation has a time limit. A query with no `LIMIT` won't build.

### No hidden inputs

```rust
db.execute("INSERT INTO todos (title, added_at) VALUES (?1, ?2)", &ctx.data.title, ctx.now);
```

The time and random numbers come with the request, as `ctx.now` and `ctx.random`. Reading the system clock won't build, so a request played back sees the same time it saw the first time.

### Handle every outcome

```text
render for .add_todo is missing status: TooLong
```

Add a new status to handle and forget it in render, and the build tells you which one is missing.

Every one of these is enforced, not suggested. The compiler refuses code that breaks a rule, and the runtime stops anything that slips past it, so a broken rule never reaches your users.

## Testing

Every phase is a pure function, so testing an operation is just calling it. No database to set up, no server to start, no mocks.

```rust
#[kissly::test]
fn not_enough_mugs() {
    let ctx = HandleCtx::new()
        .prefetched(Prefetched { mugs: Mug { stock: 2 } })
        .data(Order { quantity: 3 });

    assert_eq!(order_mugs::handle(&ctx, &mut WriteDb::test()), Status::NotEnough);
}
```

Give the handle the rows it would have read, and check the status it returns and what it saved. It answers the same way every time.

### Recordings become tests

Every failure Kissly records can be kept as a test. `kissly replay tests/` plays them all back after every change, so a bug you fixed stays fixed.

### Tests you don't write

Kissly can also test your app on its own:

- **Fuzzing:** random but valid inputs for every operation, to find the cases you didn't think of.
- **Simulation:** days of traffic run in minutes, with crashes, slow disks and dropped connections mixed in on purpose.
- **Workloads:** you describe how your users behave, like signing up and adding todos, and simulation plays it out at scale.
- **Seeds:** every simulated run comes from one number, so anything it finds plays back exactly.

Your assertions are what these tools check against. Each `assert!` you write is a rule that every simulated user, every random input and every crash has to keep.

### Around the clock

The CFO, Kissly's continuous fuzzing orchestrator, runs fuzzing and simulation without stopping, and saves every failure it finds for you to replay. Start it with `kissly cfo`.

## Workers

Phases are pure, so they can't send an email, charge a card or call another service. That work goes to a worker.

Workers are Kissly's escape hatch. Anything that doesn't fit in a pure phase, like calling an API, running a long computation, resizing an image or asking an AI model, runs in a worker. The rest of your app stays pure, and the worker's result comes back in as an input, recorded like everything else.

A handle asks for a worker once the data is saved:

```rust
// [handle] .share_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    db.execute("INSERT INTO shares (todo, email) VALUES (?1, ?2)", (ctx.id, &ctx.data.email));
    worker::send_share_email(ctx.id, ShareEmail { to: ctx.data.email.clone() });
    Status::Ok
}
```

The worker does the outside work, then hands its result to an ordinary operation:

```rust
// [worker] .send_share_email
// timeout 30s
// failed .share_failed
pub async fn send_share_email(ctx: WorkerCtx<ShareEmail>) -> Result<()> {
    let receipt = email::send(&ctx.data.to).await?;
    operation::share_sent(ctx.id, Sent { receipt: receipt.id })
}
```

That operation, `.share_sent`, saves the result with its own prefetch and handle. So the outcome of the outside work is saved, recorded and played back like everything else.

- **Every worker has a time limit.** `// timeout` is required. A worker that runs past it is stopped.
- **Every worker names what runs when it fails.** `// failed .share_failed` runs if the worker throws or runs out of time, and it's told which worker failed and how.
- **One outcome per run.** A worker hands off one result, or it fails. Never both.
- **No automatic retries.** Running an email or a charge again on its own can send it twice. Trying again is your app's choice, as a new request.
- **Workers run in their own processes**, so one that hangs can't slow your operations.

## Crons

A cron is an operation that runs on a schedule instead of on a request:

```rust
// [cron] .clear_done_todos
// every 1d

// [prefetch] .clear_done_todos
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { done: db.query_all("SELECT id FROM todos WHERE done = 1 LIMIT 100") }
}

// [handle] .clear_done_todos
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    for todo in &ctx.prefetched.done {
        db.execute("DELETE FROM todos WHERE id = ?1", todo.id);
    }
    Status::Ok
}
```

It has a prefetch and a handle like any other operation, so it's pure, recorded and testable too. `// every` sets how often it runs, from once a second to once a day.

## Limits

Everything in Kissly has a limit, and every limit is known ahead of time. Going over one gives you a clear failure, never a slow or stuck server.

### Limits you set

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

### Limits Kissly sets

#### Requests

- **Request body:** 4 KB by default, and 1 KB to 64 KB when you set it.
- **Open connections:** 128 at once.

#### Database

- **Queries per prefetch:** 16.
- **Lists:** a list query with no `LIMIT` won't build.
- **Saves per handle:** 21.
- **One SQL statement:** 4,096 bytes, with up to 255 values.
- **Columns per row:** 32, each name up to 128 characters.
- **All the data for one operation:** 256 KB, including the rows prefetch read.

#### Time

- **Each phase:** has 5 seconds to answer, or the request fails.
- **Sessions:** last 30 days.
- **Workers:** a time limit from 1 second to 10 minutes, and up to 16 running at once.

#### Scheduled and live work

- **Crons:** up to 16, each running between once a second and once a day.
- **Live pages:** up to 64 open at once, 4 per visitor, and each lasts up to 10 minutes before it reconnects.

## Dev tools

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

### The CLI

Kissly is built for the terminal first. Everything the runtime and the server can do, you can do with a command, so people and AI can build, test and run an app from the same place.

Every command prints plain, exact results, and exits with a code that says how it went. That makes each one easy to script.

The CLI and its errors are inspired by Rust's. An error points at the exact line, says what went wrong in plain words, and suggests the fix:

<div class="codehilite"><pre><span class="er">error[K012]</span><span class="eb">: prefetch only runs queries</span>
<span class="ep">  --&gt;</span> src/todos.rs:14:5
<span class="ep">   |</span>
<span class="ep">14 |</span>     <span class="n">db</span><span class="p">.</span><span class="n">save</span><span class="p">(</span><span class="n">todo</span><span class="p">);</span>
<span class="ep">   |</span>     <span class="er">^^^^^^^^^^^^^ this saves to the database</span>
<span class="ep">   |</span>
<span class="ep">   =</span> <span class="eh">help</span>: move it into <span class="c1">`// [handle] .add_todo`</span></pre></div>

#### Build and run

```sh
kissly new todos        # start a new app
kissly dev              # run it, and rebuild on every change
kissly check            # check every phase against its limits
kissly start            # run it in production
```

#### Look inside

```sh
kissly failures         # list what went wrong, newest first
kissly replay 4f2a      # play one failure back exactly
kissly repl .add_todo   # run one operation's phases by hand
kissly trace :3000      # follow requests through every phase
```

#### Test

```sh
kissly replay tests/    # rerun every saved bug
kissly fuzz             # throw random, valid inputs at every operation
kissly simulate         # run days of traffic in minutes
kissly cfo              # keep fuzzing and simulating around the clock
kissly benchmark        # measure how fast your app runs
```

#### Manage the database

```sh
kissly schema apply schema.sql
```

#### Scripting

Because every command exits with a clear code, you can chain them. This reruns your saved bugs, then the simulator, and starts the app only when both pass:

```sh
kissly replay tests/ && kissly simulate && kissly start
```

## Credits

Kissly stands on the work of others. These projects shaped it most.

- **TigerBeetle:** the model for how Kissly is built. Its rules for safe code, fixed limits, dense assertions, fixed memory and deterministic simulation run through all of Kissly.
- **Rust:** the language Kissly apps are written in, and the model for its CLI and its errors. Clear messages that point at the line and suggest the fix come from Rust.
- **Zig:** the language Kissly's runtime and server are written in. It makes every use of memory explicit, which is how the runtime keeps to fixed memory.
- **Datastar:** the model for live pages. The server sends HTML, and the page keeps up with it, with no second app in the browser.

Thank you to everyone who built them.

## Determinism

A server is supposed to be a function: a request goes in, an answer comes out. It almost never is.

The answer also depends on what was in the database at that moment, what the clock said, how a remote service replied, how long it took, and which other requests were running at the same time. The request is the only input anyone keeps. Everything else that decided the answer is gone the moment it's used.

### Everyone stops at the same line

Every methodology agrees side effects should be kept apart from logic. Every one of them stops at the network and the database.

- **Functional programming** marks the effect in a type, then lets the query sit in the middle of the decision anyway.
- **Hexagonal and clean architecture** put the database behind an interface, and the business logic calls it halfway through deciding.
- **ORMs** hide queries inside property access, so a line that looks like reading a field is a trip over the network.
- **Transactions** keep the data consistent, but the code inside them still reads, decides, waits and writes in one tangled flow.

The separation holds for the easy effects, like logging and formatting. It breaks exactly where the effects are most dangerous: data that changes under you, and services that fail, slow down or answer twice.

### Why it matters

When a decision reads from the world while it's being made, its inputs are never captured. A log holds what someone thought to log, not what the code actually saw.

So the questions that matter most can't be answered. What did the database return? What time did the code think it was? Which request got there first?

### Debugging becomes guessing

A bug report describes the result, not the cause. To find the cause you have to rebuild the moment it happened, from logs, memory and luck.

The worst bugs, like races, timeouts and a write that landed between two reads, are exactly the ones that won't happen again when you try. Nobody can fix what they can't see, so they're patched by guessing and closed when they stop showing up.

### Testing becomes pretending

Code that reaches into the world can only be tested by faking the world.

Mocks test your idea of the database, not the database. Integration tests run the real thing, slowly, and fail at random because the world they touch isn't the same twice. A test suite that fails at random gets ignored, and a test that's ignored isn't a test.

And you can't explore what you can't repeat. Running a million random scenarios is worthless if the one that fails can never be run again.

### The line is the problem

The network and the database aren't the edge of the problem. They're the center of it. Almost every server spends its life talking to both, and almost every serious bug lives in the space between a read, a decision and a write.

Until that line is drawn somewhere that holds, servers stay the one kind of software nobody can fully replay, and the bugs that matter most stay the ones nobody can find.
