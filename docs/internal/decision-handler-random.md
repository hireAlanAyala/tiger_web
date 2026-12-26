# Decision: every operation is given its randomness (`random`)

Owner, 2026-12-12 (shape from the owner's architecture review).

## Why

A handler must be deterministic: the same CALL, run again, must give
the same writes and the same page. That is what lets a recorded
request be replayed (`decision-failure-record.md`;
`docs/plans/developer-primitives.md`, phase 1). The time already comes
from the CALL (`decision-operation-time.md`). Randomness did not: the
example's `request_login_code.ts` made its code with `Math.random()` in
`handle`, and nothing could give a replay the same code.

## What a developer writes

```ts
ctx.random.id("order")                 // a 128-bit id: 32 lowercase hex digits
ctx.random.int("login_code", 1000000)  // an integer in [0, n), 1 <= n <= 2^32
ctx.random.bytes("token", 32)          // n bytes, 1 <= n <= 256 (a Uint8Array)
```

`req.random` in `route`, `msg.random` in `prefetch` (as `msg.now`),
`ctx.random` in `handle` and `render`, and in the `handle` of an
operation a worker's run submitted and of a cron's run. A native Zig handler has
`ctx.fw.random` in `handle` and `render` (beside `ctx.fw.now`), with
`id(name) u128`, `int(name, n) u32` and `bytes(name, buffer)`.

The same call gives the same value in every phase of one operation;
different names give independent values. There is no state. A `[worker]`
function is not given it: it runs outside any operation, and may use the
platform's randomness, as it may read the real clock.

## The seed

One per operation, 32 bytes:

```
seed = HMAC-SHA256(key = the server's secret key,
                   message = "tiger_web.random.v1" ++ [0x00]
                             ++ reference as 16 bytes little-endian)
```

Taken when the slot takes its reference (`slot_reference_take` in
`server_failures.zig`): one HMAC per operation, about 0.57 µs (measured
2026-12-12, ReleaseSafe, on the owner's machine; the cookie verify of
`hmac_session_benchmark.zig`, one HMAC over 40 bytes plus hex decoding,
is calibrated at 2.1 to 2.7 µs). Held on the slot beside the reference
(`PipelineSlot.random`) and cleared with it in `pipeline_reset`. Every
CALL of the operation carries it, after the user, in the operation's
context (`protocol.operation_context_size`, 72 bytes; protocol 13). An
operation a worker's run submitted (since 2026-12-17; a worker's
completion before) and a cron's run are operations of their own and
have their own, as they have their own time and reference.

**Why the key.** The reference is shown: on the failure page, at the
start of every log line about the operation, in the failure record. A
seed computed from the reference alone would let anyone who saw a
failure page compute every value the operation's handlers drew (a login
code, a token). Keyed by the server's secret key (the one cookies are
signed with, `SECRET_KEY`), the seed does not follow from the reference.

**The mutation turn.** A request that has to wait on its connection
(`Mutations.wait`) has run no phase and sent no CALL. Its
slot, reference and seed are given back, and it takes new ones when it
is dispatched again: its seed changes with its reference, and no handler
saw the first. A two-trip mutation that waits for the turn in its slot
(`.execute_route_prefetch`) keeps its slot, reference and seed: its
second CALL carries the seed its first did. `sim_sidecar_random.zig`
states both.

## The derivation

This is the specification. `src/framework/handler_random.zig` holds it
with its reasoning, and writes `packages/vectors/random_vectors.json`.

```
block(kind: u8, name, counter: u32) =
    HMAC-SHA256(key = seed,
                message = [kind] ++ u16_be(len(name)) ++ name ++ u32_be(counter))
```

- `name`: UTF-8, 1 to 64 bytes. Anything else is a programming error:
  an assertion in Zig, a throw in TypeScript naming the limit (and a
  string with a lone surrogate, which UTF-8 cannot carry).
- `id(name)`: the first 16 bytes of `block(1, name, 0)`. Read as a
  big-endian u128, as `html.uuid` and `stdx.write_uuid_to_buf` write an
  id: the 32 hex digits are those 16 bytes in order. (On the wire an id
  is little-endian; the hex the SDK gives a handler for a wire id is the
  same big-endian reading.) If the 16 bytes are all zero (the zero id
  is "no id"), `block(1, name, 1)`, and so on to counter 3, then an
  assertion: four zero ids have probability 2^-512, and the loop has a
  bound.
- `bytes(name, n)`: the first n bytes of `block(2, name, 0) ++
  block(2, name, 1) ++ ...`, 1 <= n <= 256. A shorter call is a prefix
  of a longer one.
- `int(name, n)`: the first 8 bytes of `block(3, name, 0)` as an
  unsigned big-endian 64-bit integer, mod n, for 1 <= n <= 2^32. In
  TypeScript the reduction is done in BigInt and a number returned; n
  must be an integer in range or the call throws.

The kind byte keeps the kinds apart (`id("x")` is not `bytes("x", 16)`);
the name's length prefix keeps a name and the counter after it from
running together.

## What is not promised

- **The development key.** With `SECRET_KEY` unset the server uses its
  development default, and the values follow from the reference, as a
  cookie can be forged. The warning at start says so.
- **A recorded CALL holds the seed.** With `--failures-inputs` the
  failure record keeps the exact CALL; it reproduces every value the
  operation drew. That is the point (replay), and it makes those files
  as sensitive as the values: a login code drawn this way is as secret
  as the record.
- **Not a secret against the server's key.** Whoever holds the key and a
  reference holds the values.

## Why not a stateful generator

A generator that advances with each call (`ctx.random.next()`) makes
every value depend on every call before it. A handler that gains a call,
or calls in another order on another path, changes the values its other
calls give, and a recorded operation replayed with changed code no
longer matches. A name fixes a value where it is used, and `render` can
draw again the id `handle` wrote. Nothing is kept between calls; the TS
SDK's `ctx.random` is one object, given each CALL's seed before any phase
runs, and a call allocates what `createHmac` and its digest do (and the
array `bytes` returns).

## Why a 64-bit reduction, not rejection sampling

`int` takes 64 bits mod n. For n up to 2^32 the bias is below
n / 2^64 <= 2^-32: no handler's use can see it. Rejection sampling
removes it, but needs a loop, a bound on the loop, and a rule for when
the bound is reached. A value that is uniform to within 2^-32 with no
loop is the simpler correct thing. n is bounded at 2^32 for that reason
(and so that the value is a u32, and exact as a JavaScript number).

## Any SDK

Every SDK implements this derivation exactly and passes
`packages/vectors/random_vectors.json` byte for byte: the seed from its
key and reference, and every id, integer and byte for a fixed seed, at
the bounds (names of 1 and 64 bytes, a name of non-ASCII UTF-8, n = 1,
n = 2^32, bytes n = 1, 32, 33, 256). The vectors are generated by
`zig build unit-test` from `handler_random.zig`, never written by hand;
that file's own test checks a known answer computed apart from it (with
Python's `hmac`). The TypeScript SDK's test is
`packages/ts/test/random_test.ts`; `sidecar_limits_test.ts` checks that
every phase of the real sidecar draws the vectors' values from the seed
its CALL carries.
