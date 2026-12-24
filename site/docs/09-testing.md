# Testing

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

## Recordings become tests

Every failure Kissly records can be kept as a test. `kissly replay tests/` plays them all back after every change, so a bug you fixed stays fixed.

## Tests you don't write

Kissly can also test your app on its own:

- **Fuzzing:** random but valid inputs for every operation, to find the cases you didn't think of.
- **Simulation:** days of traffic run in minutes, with crashes, slow disks and dropped connections mixed in on purpose.
- **Workloads:** you describe how your users behave, like signing up and adding todos, and simulation plays it out at scale.
- **Seeds:** every simulated run comes from one number, so anything it finds plays back exactly.

Your assertions are what these tools check against. Each `assert!` you write is a rule that every simulated user, every random input and every crash has to keep.

## Around the clock

The CFO, Kissly's continuous fuzzing orchestrator, runs fuzzing and simulation without stopping, and saves every failure it finds for you to replay. Start it with `kissly cfo`.
