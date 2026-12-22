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
