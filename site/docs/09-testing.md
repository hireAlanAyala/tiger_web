# Testing

Every phase is a plain function, so testing an operation is just calling it. No database to set up, no server to start.

```ts
import { test } from "node:test";
import assert from "node:assert/strict";
import { handle } from "../src/order_mugs.ts";

test("three mugs wanted, two left", () => {
  const writes: unknown[][] = [];
  const db = { execute: (...args: unknown[]) => { writes.push(args); return { expectRows() {} }; } };
  const ctx = { id: "a".repeat(32), data: { quantity: 3 }, prefetched: { mug: { stock: 2 } } };

  assert.equal(handle(ctx as any, db), "not_enough");
  assert.equal(writes.length, 0);
});
```

Give the handle the rows it would have read and a stand-in for `db`, then check the status it returns and what it saved. It answers the same way every time. This one runs with Node's own test runner, with `tsx` loaded so that Node reads TypeScript.

## Recorded requests

`tiger-web dev` keeps every request your handlers were given and what they answered. A server started with `--failures-calls` does the same, so after a test run against it you can check that your handlers answer every request the same way when it's played back:

```sh
tiger-web replay --all test.db
```

It plays each request back in a fresh process and names any whose answer changed. A handler that depends on something it wasn't given, like state kept at the top of a module, shows up here. It exits with 0 when every answer is the same, so a test script can rely on it.

A single failure can be kept as a file with `tiger-web failures --export=bug.failures` and played back with `tiger-web replay bug.failures`. Replay compares the answer with the one recorded, so after a fix it says the answer is different and shows both.
