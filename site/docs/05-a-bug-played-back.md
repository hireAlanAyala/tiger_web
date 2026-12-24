# Replay

A shop shows 2 mugs left. Someone orders 3. The order goes through, and stock now reads -1.

You try it yourself and can't make it happen, because your test shop always has plenty of mugs.

In Kissly, a check that stock can never go below zero stops that order before anything is saved. The user sees a failure page with a reference, and Kissly keeps the failure under it, with what the handler was given: always in development, and in production with `--failures-inputs`.

```ts
// [handle] .order_mugs
export function handle(ctx: HandleContext, db: WriteDb): string {
  const left = ctx.prefetched.mug.stock;
  const wanted = ctx.data.quantity;

  if (left === 0) return "sold_out";   // asks "is there any?"

  assert(left - wanted >= 0, "stock never goes below zero");
  db.execute("UPDATE products SET stock = stock - ?2 WHERE id = ?1", ctx.id, wanted).expectRows(1);
  return "ok";
}
```

Play it back with the reference from the page:

```sh
tiger-web replay tiger_web.db e9f12562
```

Replay runs your handler again on the same request and the same rows, and it fails the same way every time, with its stack. Add a `console.log(left, wanted)` and play it back again, and you see why: 2 left, 3 wanted. The code only asked "is there any stock?" instead of "is there enough?".

Change that one question:

```ts
  if (left < wanted) return "not_enough";   // asks "is there enough?"
```

Play it back, and replay shows the new answer beside the recorded one: the order is now turned away with the status `not_enough`, and nothing is saved. To keep the request after the record is written over, copy it to a file of its own with `tiger-web failures --export=bug.failures tiger_web.db e9f12562`, and play the file back after any later change.
