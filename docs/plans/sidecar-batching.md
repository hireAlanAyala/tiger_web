# Plan: Sidecar Batching — Port TB's `MultiBatchEncoder`, Plus a Novel Heterogeneous Executor

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** Where it is named below, read a call of
the engine.

**Status:** active. Spec revised 2026-05-05 — round 2 of TB-perspective review closed. Adopts Option A (TB-faithful): CALL frame persists end-to-end through WAL, replay re-decodes via `MultiBatchDecoder`.
**Goal:** amortize the 16.5µs per-request SHM round-trip across N requests by batching multiple requests in one CALL frame. Projected: 2.6× sidecar throughput at N=4 (29K → ~75K for TS, 37K → ~95K for Zig sidecar). Closes most of the gap to native (99K).
**Approach:** port TigerBeetle's `src/vsr/multi_batch.zig` framing primitive verbatim. Build a **novel heterogeneous executor on top of it** — this is *not* a TB port and is acknowledged as our own design, with the load-bearing TB invariants (atomic-at-frame-layer, replay-deterministic, bounded, fuzzable) preserved.

**See also:**
- `docs/internal/decision-multi-language-sidecar.md` — concurrency model + adapter contract
- `plan.md` — root tracker
- TB reference: `tigerbeetle/src/vsr/multi_batch.zig`, `src/state_machine.zig:906-2644`, `src/clients/c/tb_client/context.zig:450-680`

---

## Why batching, not multi-process

The 32K sidecar ceiling is dominated by SHM round-trip latency, not JS CPU or kernel scheduling. Measured 2026-05-04:

| Mode | Peak rps | Per-request µs |
|---|---|---|
| Native (no sidecar) | 99K | 10 |
| Zig sidecar (no JS, pure SHM) | 37K | 27 |
| TS sidecar | 29K | 34 |

The 17µs difference between native and Zig sidecar is the SHM round-trip ceremony. That's the lever batching pulls.

**X1 saturation experiment (2026-05-04, commit 6cf044e):**

| Mode | Peak rps | `_batch_profile_suspended / total` (no-free-slot retries) |
|---|---|---|
| Native, c=4..128 | 1.6K..73K | 0.000 |
| Sidecar, c=4..128 | 15K..35K | **0.983** |

The sidecar pipeline is 98.3% saturated under load — 17.6M of 17.9M dispatch attempts found no free slot, ~18 retries per request. This refutes the concern that "per-slot accumulation defeats batching at moderate load because requests scatter": every freed slot has a queue waiting for it. **Single FIFO pending queue + each freeing slot drains the head into one batch** is the correct geometry.

---

## TB primitive we adopt verbatim — `MultiBatchEncoder`/`Decoder`

`src/vsr/multi_batch.zig` (TigerBeetle) — trailer-encoded multi-batch layout. Payload is concatenated batches; metadata sits at the message tail, written backwards (LIFO stack from end).

```
┌─────────┬───────────────────────────────────┬──────────────────────────┐
│ Frame   │ payload  (concatenated requests)  │ trailer                  │
│ Header  │ req[0] req[1] ... req[N-1]        │ pad | item[N-1..0] | post│
└─────────┴───────────────────────────────────┴──────────────────────────┘
```

- **Postamble (last 2 bytes):** `packed struct(u16) { batch_count: u16 }`. `multi_batch.zig:53-63`. `maxInt(u16)` reserved as padding sentinel.
- **TrailerItem array:** `N × packed struct { byte_count: u32 }` in our port (TB uses `element_count: u16`; see departure below). **Last item corresponds to first batch** (LIFO — `multi_batch.zig:65-74`).
- **Padding:** filled with `maxInt(u8)` sentinel and verified on decode (`multi_batch.zig:101-118, 183-185, 204-210`).
- **`MultiBatchEncoder`:** writes from tail backward, emits the batch payload at head (`multi_batch.zig:284-489`).
- **`MultiBatchDecoder`:** validates trailer integrity (alignment, sentinel padding, payload-size match), exposes a `pop()` iterator (`multi_batch.zig:120-282`).

**We port this file with the same trailer layout shape.** A TB reviewer reading our `framework/multi_batch.zig` should recognize the structure instantly.

---

## The named departure: trailer width (u16 → u32)

The `multi_batch.zig` encoder *already supports variable-size batches*: `element_size = 1` makes `TrailerItem.element_count` a byte count rather than an event count, and the decoder handles `element_size = 0` as "byte-aligned, padding may be required" (`multi_batch.zig:108, 112, 194, 206`). No TB caller exercises this — the deployed code path is fixed-size events — but the capability is in the primitive.

So the trailer-side departure is just one knob: **per-batch size cap.** TB's `element_count: u16` caps any single batch at 64 KiB. Tiger-web's `frame_max = 256 KiB`, and a single HTTP sub-request body can approach that. We widen the trailer item to `u32 byte_count`. Justification: `frame_max > maxInt(u16)` makes u32 the smallest type that admits any frame-max-bounded sub-request.

**Cascade:** widening `TrailerItem` from 2 to 4 bytes also widens its alignment from 2 to 4. `Postamble` stays `u16`, so the decoder's `assert(@sizeOf(Postamble) == @sizeOf(TrailerItem))` (TB `multi_batch.zig:60-61, 71-72`) no longer holds and must be replaced with explicit padding handling between postamble and trailer items. Padding range becomes 0..3 bytes (vs TB's 0..1).

The encoder option `element_size` is dropped from `init`; every sub-request is a variable-length blob.

**This is the only trailer departure.** The bigger structural change is on the executor side — see next section.

---

## What is NOT a port — the heterogeneous executor

TB's `execute_multi_batch()` at `state_machine.zig:2587` takes `comptime operation: Operation` — every sub-batch in a single prepare is the **same op type** (comptime-monomorphic dispatch via switch at lines 2614-2632). The same-op constraint at `tb_client/context.zig:536` (`if (root.operation != packet.operation) continue;`) exists *because* the server can't dispatch mixed ops in one prepare. This is structural, not a knob.

Tiger-web's executor iterates the decoder and dispatches **a different handler per sub-request** (runtime-dispatched on the per-sub-request operation tag inside the payload). This is **not** a port — TB's server has no equivalent. We acknowledge it as novel and design it explicitly:

- **Atomicity unit:** the CALL/RESULT frame, not the WAL. (See "Replay" below — the WAL has no fsync; atomicity is at the SHM-frame CRC level.)
- **Per-request handler dispatch:** the batch executor reads `(operation, body)` from each sub-request payload (existing CALL format unchanged) and calls the appropriate handler. This is logically equivalent to N separate calls, but issued as one round trip.
- **Determinism:** preserved because intra-batch order = trailer order = arrival order on the FIFO pending queue. The pending queue is single-threaded (server tick), so order is total and reproducible from a seed.
- **Fuzzable:** Phase 0.5 below adds a dedicated fuzzer for the heterogeneous decoder + dispatch path. CFO entry required.

The op/route lives **inside each request's payload**, exactly as today (CALL already includes operation+id+body). The trailer is purely framing.

---

## Auto-batcher geometry — single FIFO, slot-batches-from-head

X1 says the pipeline is saturated. Design follows the data:

- **Single FIFO `pending_requests` queue** — server tick enqueues incoming HTTP requests in arrival order. No per-slot queues.
- **On slot free** (RESULT received, slot returns to idle): pull from the head of `pending_requests` until either (a) the next request would push the batch over `frame_max - trailer_overhead`, or (b) the queue is empty. Send the accumulated batch.
- **No time-based flush.** Trigger is purely "slot freed and queue non-empty," matching TB's `tb_client/context.zig:520-587` shape (one in-flight, drain on completion).
- **Heterogeneity allowed.** TB's same-op constraint at `context.zig:536` is removed in the port — see "What is NOT a port" above. Ordering is preserved by the FIFO.
- **Backpressure:** when `pending_requests` reaches `pending_max` (bounded), incoming HTTP connections suspend at `try_dispatch` — same shape as today's "no free slot" suspend (the existing behavior X1 measured).

At c=4 and steady-state saturation, expected batch size ≈ pending_depth / sidecar_count. With pipeline_slots = sidecar_count and observed 18× retry pressure, batches will routinely be ≥4 requests; this is what the 2.6× projection rests on. **Phase 4 measures actual batch-size distribution and gates on it.**

---

## Adopted from TB without modification

| TB primitive | Tiger-web adoption |
|---|---|
| Trailer-encoded layout (postamble + TrailerItem array + padding sentinel) | Direct port of `multi_batch.zig` structure |
| Postamble `batch_count: u16` with `maxInt(u16)` as padding sentinel | Verbatim |
| Padding filled with `maxInt(u8)`, verified on decode | Verbatim |
| `MultiBatchEncoder` writing from tail backward | Verbatim |
| `MultiBatchDecoder` validating alignment, sentinel padding, payload size | Verbatim |
| Trailer LIFO ordering (last item = first batch via `trailer_items.len - i - 1`) | Verbatim |
| Atomic batch at the **frame** layer (one SHM round-trip per batch, CRC-checked) | Verbatim shape; storage layer below differs (see Replay) |
| Pipeline depth — multiple batches in flight (one per pipeline slot) | Verbatim (slot_count = pipeline_slots) |
| One opportunistic-batching trigger only (no time-based flush) | Verbatim |

---

## Wire format spec

CALL frame body, batched:

```
┌──────────────────────────────────────────────────────────────────┐
│ payload: req[0] req[1] ... req[N-1]  (each is a CALL sub-request)│
├──────────────────────────────────────────────────────────────────┤
│ pad (maxInt(u8) bytes, aligned to u32 boundary)                  │
│ item[N-1]: u32 byte_count of req[N-1]                            │
│ item[N-2]: u32 byte_count of req[N-2]                            │
│ ...                                                              │
│ item[0]:   u32 byte_count of req[0]                              │
│ postamble: u16 batch_count                                       │
└──────────────────────────────────────────────────────────────────┘
```

RESULT frame body has the same shape — `byte_count` per reply, postamble counts replies.

**Constraints (mirroring TB):**
- `batch_count_max = maxInt(u16) - 1 = 65534`
- Per-request size: bounded by `frame_max - trailer_overhead - other_requests`
- Trailer overhead: `2 + N × 4` bytes (postamble + N TrailerItems)
- Padding: 0..3 bytes to align trailer items to 4-byte boundary

---

## Replay / determinism / atomicity — Option A (TB-faithful persistence)

**Prior draft claimed "one fsync per batch."** That was wrong (the WAL has no fsync). The fix is structural, not cosmetic: **persist the CALL frame end-to-end through the WAL, the same way TB persists a prepare.** Anything weaker leaves batch-level invariants (`dispatch_count_delta`, sub-request ordering) without a replay story, and pair assertions that hold only at commit time but not on replay are exactly the silent-drift failure mode CLAUDE.md warns about.

**TB precedent (verified 2026-05-05):**
- `journal.zig:1842` — TB writes the entire prepare (`Header + payload + trailer`) as one atomic sector-aligned unit; `header.size` includes the trailer.
- `replica.zig:5417-5424` — on recovery, `state_machine.commit()` is called once per prepare with the full body buffer.
- `state_machine.zig:2586-2644` — `execute_multi_batch()` re-runs `MultiBatchDecoder` on the *persisted* buffer; sub-batch boundaries survive replay because the trailer is inline data, not metadata.
- `state_machine.zig:2639` — `assert(body_decoder.batch_count() == reply_encoder.batch_count)` runs on **both** fresh commit and replay paths.

**Tiger-web Option A:**
- **WAL entry shape:** `{ frame_crc: u32, frame_len: u32, frame: [N]u8 }` where `frame` is the full CALL body (payload + trailer). The trailer is inline; replay reads it via `MultiBatchDecoder`, identical to commit.
- **Atomicity unit:** unchanged from per-request behavior — one CALL frame is one WAL entry, written before its sub-requests commit to SQLite. Either the whole frame is on disk or none of it is (CRC-checked).
- **Replay path:** WAL recovery re-decodes each frame via `MultiBatchDecoder`, dispatches sub-requests in trailer order, runs the same `dispatch_count_delta` and `byte_count > 0` assertions. *Sub-batch boundaries are preserved because they're inline data.*
- **Replay determinism rests on checkpoint-consistent state.** Same shape as TB at `state_machine.zig:3515-3519`: a re-executed handler that missed a row at first commit will miss it again on replay, returning the same error code. This works because tiger-web's WAL and SQLite are recovered to a common checkpoint before replay begins. If a sub-request's state dependency is also in the WAL, replay order is total (FIFO trailer order) so the dependency is materialized before its dependent. This is the tiger-web analog of TB's VSR invariant "only committed prepares are durable + LSM is checkpointed to commit_max."
- **fsync:** still none — Option A doesn't introduce durability we don't have. It only ensures that whatever the WAL does record can be replayed with batch boundaries intact. (The WAL is best-effort in-flight tracking, per `framework/wal.zig:55-58`; that contract is unchanged.)
- **SQLite layer:** existing `handle_lock` serializes writes; batched sub-requests commit sequentially within the lock. Per-request SQL transaction boundaries unchanged.
- **Determinism:** intra-batch order = trailer order = FIFO arrival order. The pending queue is single-threaded (server tick), so order is total and reproducible from a seed both at fresh commit and on replay.

**Why not Option B (don't persist trailer; treat batches as runtime-only):** the `dispatch_count_delta` pair assertion (line below) is a *cross-code-path* check between the executor and the WAL writer. If replay can't reconstruct batches, the assertion only ever runs at commit time. That's the "test passes only because two paths happen to agree on the happy day" anti-pattern. Option A keeps the assertion live across both code paths and both lifecycles.

**Cost of Option A:** the WAL entry now carries `2 + 4N` bytes of trailer per batch (negligible vs sub-request payload sizes). One extra `MultiBatchDecoder.init` call per replayed entry. Recovery time scales linearly in the number of WAL entries, same as today.

**Batching does not weaken replay or atomicity. With Option A, batching is replay-faithful end-to-end.**

---

## SSE under batching — no special handling needed

Current SSE in tiger-web is short-lived request-response. Handlers return one HTML fragment (or empty string); the framework wraps it in datastar SSE framing at `app.zig:encode_response` based on `conn.is_datastar_request`, sends one event, closes the connection. Same lifecycle as any other handler — slot held only for the duration of one render+send. Datastar requests are batchable like everything else. A live page's stream (2026-12-11) keeps its connection open, but not a slot: each time it is rendered again it takes a slot for one render, like a request.

Live updates were built on 2026-12-11 without a boundary of their own (`docs/internal/decision-live-updates.md`): an open page is rendered again by dispatching its request through the ordinary pipeline, one stream at a time, as a CALL like any other. Batching would carry those CALLs as it carries a request's.

---

## Worker dispatch under batching — ordering + partial-failure policy

A batch of N requests can collectively enqueue 0..N worker dispatches. Two hazards: ordering across sub-requests, and what happens when one sub-request's prefetch fails mid-batch.

**Ordering spec:**
- Worker dispatch entries are appended to the WAL **in trailer order** (sub-request[0] first, then sub-request[1], …).
- The dispatch queue's FIFO ordering thus matches a hypothetical sequential execution of the same N requests.
- `pending_dispatch.zig` index updates run in the same order. No reordering, no parallel append.
- Cross-path assertion: at commit time *and* on WAL replay, `wal.dispatch_count_delta_for_frame == sum(per_request_dispatch_count)` for the frame just decoded. Holds across both lifecycles because Option A persists the trailer.

**Partial-failure policy: per-sub-request isolation (matches TB's non-linked default).**
- TB's prefetch has no failure concept — it's pure cache warming (`state_machine.zig:1061-1150`). Validation happens at handler/commit time. Tiger-web follows the same shape: prefetch loads what it can; missing rows surface as handler errors at dispatch.
- A sub-request's **handler-time** failure (storage error, business-logic rejection, missing row) does **not** abort the batch. The failed sub-request gets an HTTP error response (always-200 with error body) in its trailer slot; siblings commit normally.
- Worker dispatches from successful siblings *are* appended; the failing sub-request appends zero.
- Rationale: HTTP semantics are per-request. A 500 on `GET /products/:id` shouldn't roll back an unrelated `POST /orders` that batched alongside it. Matches TB's non-linked behavior at `state_machine.zig:2962-2984`.
- Excluded: protocol-level failures (CRC mismatch, malformed trailer, `byte_count == 0`) reject the entire frame at decode — those never reach handler dispatch. Same shape as TB's `MultiBatchDecoder.init` returning `error.MultiBatchInvalid`.

This is verified in the Phase 0.5 fuzzer: random dispatch counts per sub-request, random per-sub-request **handler-time** failure modes (storage fault injected via `MemoryStorage.fault`, missing-row commit error, body-too-large), assert (a) ordering of appended dispatches matches successful sub-requests in trailer order, (b) failures on sub-request[k] don't observably affect sub-request[k±1]'s commit, (c) the count-delta cross-path assertion holds.

---

## Lifecycle — port from TB's `state_machine.zig:906-2644` (framing only)

| Stage | TB (`state_machine.zig`) | Tiger-web equivalent |
|---|---|---|
| Validate | `input_valid()` decodes trailer, `batch_valid()` per sub-batch (lines 906-985) | `validate_call_batch()` decodes trailer, asserts each `byte_count > 0`, total ≤ frame_max |
| Prefetch | `prefetch()` walks `body_decoder.payload` (1061-1149) | Sidecar runs prefetch per sub-request inside the batch executor |
| Commit | `execute_multi_batch()` iterates `body_decoder.pop()`, calls op-specific executor per sub-batch (2450-2644) | **Heterogeneous executor** (novel — see above): iterates decoder, dispatches each sub-request to its own handler, builds reply via `MultiBatchEncoder` |
| Reply | Same trailer-encoded format; `reply_encoder.add(bytes_written)` per sub-batch | RESULT frame uses identical trailer; tiger-web demultiplexes replies to N originating connections by trailer index |

**Cross-path assertion:** `batch_count` measured by the encoder (write side) equals `batch_count` measured by the decoder (read side) of the *same* frame, asserted after every encode→decode round-trip. RESULT goes through the same primitive: encoder count == decoder count. Same shape as TB's `state_machine.zig:2639` (`body_decoder.batch_count() == reply_encoder.batch_count`).

---

## Bounds & backpressure

- `frame_max` (existing) caps per-CALL bytes. Already 256 KiB.
- `batch_count_max = 65534` — should never hit in practice.
- `pending_max` (new) — sized as `connections_max - pipeline_slots_max`. The FIFO holds requests *not yet* assigned to a slot; it can never hold more than `connections_max - pipeline_slots_max` (the in-flight slots account for the rest). Comptime assertions: `comptime assert(pending_max == connections_max - pipeline_slots_max);` plus `comptime assert(pending_max + pipeline_slots_max == connections_max);`. **Mirrors TB's server-side pattern at `constants.zig:254-272`:** TB partitions client capacity into `pipeline_prepare_queue_max` (in-flight) and `pipeline_request_queue_max = (clients_max + 1) - pipeline_prepare_queue_max` (pending), with a comptime assertion that the two sum to no more than `clients_max + 1`. Same structure here: connections split into in-flight (slots) + pending (FIFO), comptime-asserted to sum exactly. (The client-lib `Packet.Queue` at `tb_client/context.zig:213` is a separate concern — that's an intrusive list whose bound lives in the embedder's packet pool; not the analog for our server-side FIFO.)
- Per-request body size bounded by `http.body_max` (existing).

**Sim test invariants:**
- `assert(encoder.batch_count == decoder.batch_count)` (encode/decode round-trip)
- `assert(total_payload + trailer_size <= frame_max)` (bounded)
- `assert(byte_count > 0 for every trailer item)` (no zero-length sub-requests)
- `assert(pending_requests.len <= pending_max)` (bounded)
- `assert(wal_dispatch_count_delta_for_frame == sum(per_request_dispatch_count))` — runs at both commit time and WAL replay (Option A persistence makes both paths reachable)

---

## Error semantics

TB pattern (`tigerbeetle.zig:450-468`, `state_machine.zig:2880-3003`): **per-event fail-continue, sparse results.** A failing event records `{index: u32, error: enum}` and the loop continues; surviving events commit normally. Successful events emit nothing in the reply. The reply count is `failures.len`, not `events.len`.

TB also supports **linked chains** (events with the `linked` flag form an atomic group; one failure triggers `scope_close(operation, .discard)` at `state_machine.zig:2967`, rolling back the whole chain via the LSM scope mechanism).

**Tiger-web — two principled departures from TB error semantics:**

1. **Dense replies, not sparse.** Each HTTP request must produce a full HTTP response (status line + headers + body). The reply trailer encodes one `byte_count` per request, in order. Per-request errors live in the response body (always-200 framework convention; see `docs/internal/decision-always-200.md`). Justification: HTTP is dense by spec — there's no equivalent of "skip on success."
2. **No linked-chain atomicity.** TB's `linked` flag is not ported. HTTP requests are inherently independent — a client that wanted multi-request atomicity would issue them serially within a transaction. Justification: porting `scope_open`/`scope_close` would couple the framework to LSM-style scoping that doesn't fit a per-request HTTP model. Excluded by design, not oversight.

What we keep from TB verbatim: **per-sub-request fail-continue.** A failing sub-request does not abort siblings; their state mutations persist. Same shape as TB's non-linked default at `state_machine.zig:2962-2984`.

A malformed batch frame (CRC mismatch, malformed trailer, `byte_count == 0`, decoded payload exceeds `frame_max`) is a protocol violation handled by `MultiBatchDecoder.init` returning `error.MultiBatchInvalid` and rejecting the *entire frame* before any sub-request reaches dispatch — same as TB.

---

## Phased implementation plan

### Phase 0 — Spec
- ✅ TB research synthesis (this doc)
- ✅ X1 saturation data (commit 6cf044e)
- ✅ WAL re-read; correct atomicity model
- ✅ TB persistence research (Option A justified by `journal.zig:1842`, `state_machine.zig:2586-2644, 2639`)
- 🔴 Update `decision-multi-language-sidecar.md` with a "Batching" section pointing here

### Phase 0.5 — Fuzzer first (per CLAUDE.md `feedback_verify_compensating_layers_run`)
- 🔴 `src/multi_batch_fuzz.zig`: heterogeneous decoder + dispatch fuzzer covering:
  - Random `byte_count` distributions, random padding, random sub-request payloads
  - Random worker-dispatch counts per sub-request
  - Random per-sub-request handler-time failure modes (storage fault, missing-row commit error, body-too-large) — exercises the partial-failure-isolation policy
  - WAL round-trip: encode frame → WAL write → WAL read → `MultiBatchDecoder` → assert dispatch sequence equals commit-time sequence (Option A replay path)
  - Assertions: trailer round-trip, dispatch trailer-order, sentinel padding integrity, `frame_max` bound, count-delta cross-path equality, sub-request isolation under failure.
- 🔴 Register in `src/fuzz_tests.zig:Fuzzers`, `src/fuzzers.zig`, and `src/scripts/cfo.zig:Fuzzer` enum + weights table (per CLAUDE.md "When adding a new fuzzer, register it in CFO too").
- 🔴 Tidy gate: `multi_batch_fuzz` appears in all three.
- **Done when:** smoke seed passes, CFO weights non-zero, comptime cross-check in `fuzz_tests.zig` passes.

### Phase 1 — Port `multi_batch.zig`
- 🔴 Copy `tigerbeetle/src/vsr/multi_batch.zig` to `src/framework/multi_batch.zig`
- 🔴 Apply the named departure: `TrailerItem` from `u16 element_count` to `u32 byte_count`; drop `element_size` from `MultiBatchEncoder.init`. Justification comment: "frame_max=256KiB exceeds u16 capacity."
- 🔴 Port the tests verbatim, plus tiger-web edge cases (heterogeneous, max-byte sub-request, `frame_max` boundary)
- 🔴 Document every diff from TB at the top of the file (cp-discipline)
- **Done when:** `framework/multi_batch.zig` round-trips through encode/decode for empty, single-batch, multi-batch, max-batch, padding-edge cases. Phase 0.5 fuzzer green on smoke.

### Phase 2 — Wire to SHM frames + WAL persistence (Option A)
- 🔴 Update `framework/wire.zig` to encode/decode batched frames; single-request CALLs become a batch of 1 (uniform path)
- 🔴 Update `framework/wal.zig` to record the full CALL frame (payload + trailer) per entry. WAL replay path re-decodes via `MultiBatchDecoder` (matches TB's `state_machine.zig:2586-2644` shape)
- 🔴 Update `sidecar_dispatch.zig` to build batched CALLs and parse batched RESULTs
- 🔴 TS sidecar's `dispatchHandleRender` iterates via `MultiBatchDecoder`, builds replies via `MultiBatchEncoder`
- 🔴 Cross-path assert `encoder.batch_count == decoder.batch_count` on every round-trip; runs at both commit and replay
- **Done when:** existing benchmarks run unchanged through the new framing (batch-of-1 = today's behavior). No throughput regression vs single-request baseline. WAL round-trip test green.

### Phase 3 — Auto-batcher (single FIFO)
- 🔴 New `pending_requests` FIFO in `framework/server.zig` with bound `pending_max`
- 🔴 On slot free, drain head into a batch up to `frame_max - trailer_overhead`
- 🔴 RESULT arrival demultiplexes N replies to N originating connections by trailer index
- 🔴 Worker dispatch entries appended in trailer order; pair assertion on count delta
- **Done when:** measured throughput matches projection; batch-size distribution recorded.

### Phase 4 — Validation (match TB's measurement shape)

TB's discipline (`devhub.zig:97-180`, `benchmark_load.zig:1043-1065, 365-430`): single-pass benchmark per merge to `main`, on dedicated CI infrastructure, uploaded as one row to a trend-visualized DB. No multi-run averaging per commit; no per-PR CV thresholds. The signal lives in *infrastructure consistency* + *trend over N commits*, not per-PR statistical formalism. Tiger-web already has `src/scripts/devhub.zig` for this — we use it.

**Setup (matches TB's shape):**
- **Hardware:** the existing reference host running devhub. No cross-host comparison.
- **Build mode:** `--release=safe` (matches `build.zig`'s `preferred_optimize_mode = .ReleaseSafe`, per `feedback_match_tb_optimize_default_exactly`). `config_verify = false` (production shape).
- **Baseline:** post-batching code with `batch_count_max = 1` forced via build flag — apples-to-apples (same code path, batching disabled). *Not* the pre-batching tip.
- **Workload:** `tiger-web benchmark` closed-loop driver, ecommerce mixed-route workload, c ∈ {4, 16, 32, 64, 128, 256}.
- **Reporting:** p1/p50/p99/p100 + median rps per config, single run per commit, uploaded to devhub.

**Pre-merge gate (run once on the reference host before merging Phase 3):**
- 🔴 Sidecar speedup ≥ **2.0×** vs `batch_count_max=1` baseline at c=64 (TS sidecar, our worst case). Below 2.0× = stop and diagnose; not "ship and revisit."
- 🔴 Native single-request rps does not regress > 5% vs pre-batching tip (validates batch-of-1 path is free).
- 🔴 The gating run shows `_batch_profile_suspended/total > 0.5` (we measured the regime where batching matters).
- 🔴 Sim tests pass without modification (single-request = batch-of-1, deterministic from seed).
- 🔴 CFO `multi_batch_fuzz` runs ≥1 hour without finding a defect.
- 🔴 WAL replay test: round-trip N=1..16 batched frames through WAL write → simulated crash → replay via `MultiBatchDecoder`, assert dispatch sequence matches commit-time sequence byte-for-byte.

**Post-merge trend (TB pattern):** devhub uploads numbers per commit; eyeball the trend line. If the speedup slips as surrounding code evolves, that's the signal — not a per-PR CV calculation.

**Done when:** pre-merge gate green; the first three post-merge commits show the speedup persists in devhub; updated numbers land in `MEMORY.md` `project_shm_benchmarks.md`.

### Phase 5 — Cleanup & spec close-out
- 🔴 Update `decision-multi-language-sidecar.md`: batching delivered the gain; multi-process direction downgraded to "for documented user needs"
- 🔴 Update `MEMORY.md` `project_shm_benchmarks.md` with post-batching numbers
- 🔴 Delete this plan file (per `docs/plans/` lifecycle).

---

## Risks

| Risk | Likelihood | Mitigation |
|---|---|---|
| TB `multi_batch.zig` doesn't port cleanly (Zig stdlib differences) | Low — pure data manipulation | cp first; trim only by named justification |
| Heterogeneous executor surfaces a TB-design decision we're missing | Medium | Phase 0.5 fuzzer + Phase 4 measurement gate are the early-warning system |
| 2.6× projection doesn't materialize | Medium | Phase 4 explicit gate at 2.0× with pinned methodology: stop, diagnose, do not ship and "revisit later" |
| Auto-batcher trigger causes latency spike under low load | Low | At c=1 a single request still pays the round-trip; expected. Phase 4 measures p99 explicitly with a 20% regression cap. |
| Sim/replay break because of new batching path | Low | Option A makes WAL replay re-decode the same trailer as commit; Phase 0.5 fuzzer's WAL round-trip case asserts byte-equal sequences |
| Worker dispatch reordering under heterogeneous batches | Medium | Trailer-order append + cross-path count-delta assertion + Phase 0.5 fuzzer covers this |
| Partial sub-request failure leaks state across batch siblings | Medium | Per-sub-request isolation policy specified above; Phase 0.5 fuzzer's failure-injection mode validates it |
| `pending_max` chosen under deadline pressure | Was Medium, **now bound to `connections_max` with comptime assertion — single source of truth** |

---

## Effort estimate

- Phase 0.5 (fuzzer + CFO wiring + WAL round-trip + failure-injection cases): ~1 day. Mechanical but must come first; failure-mode coverage adds time.
- Phase 1 (port multi_batch.zig): ~half day. Mechanical port + tests.
- Phase 2 (wire + WAL persistence — Option A): ~1.5 days. Touches `wire.zig`, `sidecar_dispatch.zig`, **`wal.zig`** (new responsibility), TS sidecar.
- Phase 3 (auto-batcher): ~1-2 days. FIFO + demultiplexing + worker ordering + partial-failure isolation.
- Phase 4 (validation): ~1 day. Pinned methodology, multiple gates, replay round-trip test.
- Phase 5 (cleanup): ~hour.

**Total: ~5-6 days of focused work.** (Up from 4-5 to absorb Option A's WAL changes and Phase 0.5's failure-injection scope.)

---

## Resolved questions

1. **Trailer item u32 vs u16** — `u32 byte_count`. Justification: `frame_max = 256 KiB > maxInt(u16) = 64 KiB`; a single sub-request can exceed u16, so u32 is the smallest type that admits any frame-max-bounded request. Note: u32 widens trailer alignment from TB's 2 bytes to 4 bytes, which expands the padding range from "0..1 bytes" to "0..3 bytes" (per the wire-format spec above) — same cause.
2. **Single-request fast path?** — No. Batch-of-1 only; one path is simpler and the trailer overhead is 6 bytes.
3. **Per-request opcode location** — Payload, matches today's CALL. Trailer stays pure framing.
4. **Worker dispatch under batching** — Trailer-order WAL append, count-delta cross-path assertion (commit + replay), Phase 0.5 fuzzer coverage. Specified above.
5. **Auto-batcher geometry** — Single FIFO `pending_requests` sized to `connections_max`, slot drains head into one batch on free. Backed by X1 (98.3% saturation).
6. **SSE under batching** — An SSE answer is one event and a closed connection, except a live page's stream, whose connection stays open while each re-render takes a slot for one render. Datastar requests and re-renders batch like everything else (`docs/internal/decision-live-updates.md`).
7. **Atomicity unit** — CRC-checked SHM frame. WAL has no fsync; durability not introduced.
8. **Replay reconstructs batches** — **Option A.** WAL persists payload + trailer per CALL; replay re-decodes via `MultiBatchDecoder` exactly as TB's `state_machine.zig:2586-2644` does. Cross-path assertions (`encoder.batch_count == decoder.batch_count`, `dispatch_count_delta_for_frame`) hold at both commit and replay because the trailer is inline data, not metadata.
9. **Partial sub-request failure** — Per-sub-request isolation. A failing sibling does not abort the batch; protocol-level failures (CRC, malformed trailer) reject the whole frame at decode. Specified above.
10. **Always-200 framing** — Per-sub-request error responses follow the framework's always-200 convention. See `docs/internal/decision-always-200.md`.
