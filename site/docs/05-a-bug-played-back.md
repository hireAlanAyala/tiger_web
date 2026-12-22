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
