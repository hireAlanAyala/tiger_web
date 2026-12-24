# Workers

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
