# Workers

Phases are pure, so they can't send an email, charge a card or call another service. That work goes to a worker.

Workers are Kissly's escape hatch. Anything that doesn't fit in a pure phase, like calling an API, resizing an image or asking an AI model, runs in a worker. The rest of your app stays pure, and the worker's result comes back in as the input of an ordinary operation.

A handle asks for a worker. The request is saved together with it, and the worker runs once the save is done:

```ts
// [handle] .share_todo
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.todo) return "not_found";
  db.execute("INSERT INTO shares (todo, email, status) VALUES (?1, ?2, 'sending')", ctx.id, ctx.data.email);
  worker.send_share_email(ctx.id, { to: ctx.data.email });
  return "ok";
}
```

The worker does the outside work, then names the operation that records its result:

```ts
import type { WorkerContext, ReadDb } from "tigerweb-node";
import { operation } from "tigerweb-node";
import { mail } from "./mail.ts";

// [worker] .send_share_email
// timeout 30s
// failed .share_failed
export async function send_share_email(ctx: WorkerContext<{ to: string }>, db: ReadDb) {
  const receipt = await mail.send(ctx.data.to, { signal: ctx.signal });
  operation.share_sent(ctx.id, { receipt: receipt.id });
}
```

Here `mail` stands for your mail service's client. `worker` and `operation` come from the SDK.

That operation, `.share_sent`, saves the result with its own prefetch and handle. So the outcome of the outside work is saved like everything else, and that operation can be played back. The worker's own run never is: it reaches outside.

- **Every worker has a time limit.** `// timeout` is required, from 1 second to 10 minutes. When it runs out, `ctx.signal` is aborted, and a worker that hasn't stopped 5 seconds later has its process killed.
- **Every worker names what runs when it fails.** `// failed .share_failed` runs if the worker throws, runs out of time, or the operation it named can't be saved, and it's told which worker failed and how.
- **One outcome per run.** A worker names one operation, or none, or it fails. Never two.
- **No automatic retries.** Running an email or a charge again on its own can send it twice. Trying again is your app's choice, as a new request.
- **Workers run in their own processes**, apart from the ones that answer requests, so one that hangs can't slow your operations.
