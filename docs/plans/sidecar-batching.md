# Plan: Sidecar Batching — Port TB's `MultiBatchEncoder` to SHM Frames

**Status:** active.
**Goal:** amortize the 16.5µs per-request SHM round-trip across N requests by batching multiple requests in one CALL frame. Projected: 2.6× sidecar throughput at N=4 (29K → ~75K for TS, 37K → ~95K for Zig sidecar). Closes most of the gap to native (99K).
**Approach:** port TigerBeetle's `src/vsr/multi_batch.zig` as closely as possible. One named, justified departure (heterogeneous batches). Everything else is verbatim.

**See also:**
- `docs/internal/decision-multi-language-sidecar.md` — concurrency model + adapter contract
- `plan.md` — root tracker
- TB reference: `tigerbeetle/src/vsr/multi_batch.zig`, `src/state_machine.zig:906-2644`, `src/clients/c/tb_client/context.zig:450-680`

---

## Why batching, not multi-process

The 32K sidecar ceiling is dominated by SHM round-trip latency, not JS CPU or kernel scheduling. Measured 2026-05-05:

| Mode | Peak rps | Per-request µs |
|---|---|---|
| Native (no sidecar) | 99K | 10 |
| Zig sidecar (no JS, pure SHM) | 37K | 27 |
| TS sidecar | 29K | 34 |

The 17µs difference between native and Zig sidecar is the SHM round-trip ceremony. That's the lever batching pulls. Multi-process gives 1.84× scaling and adds operational complexity per language. Batching gives ~2.6× scaling and is uniform across all adapter languages. **Batching is the bigger lever and cleaner architecture.** TB does it for the same reason at the VSR-message level.

---

## TB's primitive — what we adopt verbatim

`src/vsr/multi_batch.zig` (TigerBeetle) — trailer-encoded multi-batch layout. Payload is concatenated batches; metadata sits at the message tail, written backwards (LIFO stack from end).

```
┌─────────┬───────────────────────────────────┬──────────────────────────┐
│ Frame   │ payload  (concatenated requests)  │ trailer                  │
│ Header  │ req[0] req[1] ... req[N-1]        │ pad | item[N-1..0] | post│
└─────────┴───────────────────────────────────┴──────────────────────────┘
```

- **Postamble (last 2 bytes):** `packed struct(u16) { batch_count: u16 }`. `multi_batch.zig:53-63`. `maxInt(u16)` reserved as padding sentinel.
- **TrailerItem array:** `N × packed struct(u16) { element_count: u16 }`. **The last item corresponds to the first batch** (LIFO stack — `multi_batch.zig:65-74`).
- **Padding:** filled with `maxInt(u8)` sentinel and verified on decode (`multi_batch.zig:101-118, 183-185, 204-210`).
- **`MultiBatchEncoder`:** writes from tail backward, emits the batch payload at head. `multi_batch.zig:284-489`.
- **`MultiBatchDecoder`:** validates trailer integrity (alignment, sentinel padding, payload-size match), then exposes a `pop()` iterator. `multi_batch.zig:120-282`.

**We port this file with byte-for-byte the same trailer layout.** A TB reviewer reading our `framework/multi_batch.zig` should recognize it instantly.

---

## The one named departure: heterogeneity

TB's batches are **strictly homogeneous** — one operation per VSR message. Every event in a batch is the same type (all `create_transfers`, all `lookup_accounts`, etc.). TB's `Header.operation` is a single field per message; the trailer carries no per-event op tag (`multi_batch.zig:285` `init` takes one `element_size`).

**Tiger-web's HTTP requests are heterogeneous by nature.** Different connections submit different routes (GET /products/:id, POST /orders, PUT /products/:id). The framework's batching collects requests **across pipeline slots** in a single tick — N requests with N different routes is the common case.

**Departure decision: shift the per-item semantic from `element_count` to `byte_count`.** Concretely:

- TB: `TrailerItem.element_count = number_of_events` (events are fixed-size; payload bytes implicit).
- Tiger-web: `TrailerItem.byte_count = number_of_bytes` (each "batch" is one variable-size HTTP request; payload bytes explicit).
- TB: `MultiBatchEncoder.init` takes `element_size`; we take **no element size** — every request is its own variable-length blob.
- TB: trailer item is `u16` (events fit in u16 count). We use **u32** because HTTP request bodies can exceed 64KB and we want to avoid splitting a single request into multiple batches.

This single change to the trailer item width cascades through the encoder/decoder but preserves the layout shape (postamble at tail, trailer items LIFO above postamble, payload at head). **No other departure.**

The op/route lives **inside each request's payload**, exactly as it does today (tiger-web's per-request CALL already includes operation+id+body; that doesn't change for batching). The trailer is purely framing.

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
| Atomic batch at I/O layer (one SHM round-trip per batch) | Verbatim |
| Pipeline depth — multiple batches in flight per pipeline slot | Verbatim (slot_count = pipeline_slots) |
| One opportunistic-batching trigger only (no time-based flush) | Verbatim |
| Batch is replay-deterministic by virtue of one-message-one-journal-entry | Verbatim |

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

**Each sub-request carries its own operation+id+body** (existing CALL format unchanged). The trailer is pure framing.

**Constraints (mirroring TB):**
- `batch_count_max = maxInt(u16) - 1 = 65534`
- Per-request size: bounded by `frame_max - trailer_overhead - other_requests`
- Trailer overhead: `2 + N × 4` bytes (postamble + N TrailerItems)
- Padding: 0..3 bytes to align trailer items to 4-byte boundary

---

## Lifecycle — port from TB's `state_machine.zig:906-2644`

| Stage | TB (`state_machine.zig`) | Tiger-web equivalent |
|---|---|---|
| Validate | `input_valid()` decodes trailer, `batch_valid()` per sub-batch (lines 906-985) | `validate_call_batch()` decodes trailer, asserts each `byte_count > 0`, total ≤ frame_max |
| Prefetch | `prefetch()` walks `body_decoder.payload` (1061-1149) | Tiger-web sends the batch CALL to sidecar; sidecar runs prefetch per request |
| Journal | One prepare = one journal entry (atomic at message level, journal.zig:25) | One CALL frame's writes = one WAL batch (one fsync, atomic) |
| Commit | `execute_multi_batch()` builds reply encoder, iterates `body_decoder.pop()`, calls op-specific executor per sub-batch (2450-2644) | Sidecar iterates request decoder, dispatches each request to its handler, builds reply via `MultiBatchEncoder` |
| Reply | Same trailer-encoded format; `reply_encoder.add(bytes_written)` per sub-batch | RESULT frame uses identical trailer; tiger-web demultiplexes replies to N originating connections by trailer index |

**Pair assertion:** `batch_count(CALL) == batch_count(RESULT)`. Same shape as TB's invariant that `prepare.batch_count == reply.batch_count`.

---

## Client API (auto-batching trigger)

TB pattern (`tb_client/context.zig:520-587`):
- One request in flight per client.
- New packets check the pending queue for a same-op root with room; if found, append; otherwise enqueue as new root.
- No time-based flush. Trigger is purely "another request is in flight."

**Tiger-web port:**
- Pipeline slots have one CALL in flight each. Today: 1 slot, 1 CALL.
- Multi-request batching: when a CALL is in flight on slot K and new HTTP requests arrive on other connections, they accumulate into the **next** CALL for slot K.
- When the in-flight RESULT arrives, the accumulated requests become the next CALL — sent as a batched frame.
- No time-based flush; trigger is "the in-flight CALL completed and we have ≥1 pending request."
- Heterogeneity allows accumulating any pending request, regardless of route (the TB same-op check at `context.zig:536` is removed in the port — this is the named departure).

**No change to tiger-web's existing pipeline slot machinery.** Batching layers on top: each slot's "next CALL" becomes a batch builder rather than a single request.

---

## Bounds & backpressure

- `frame_max` (existing) caps per-CALL bytes. Already 256 KiB.
- `batch_count_max = 65534` — should never hit in practice.
- Per-request body size bounded by `http.body_max` (existing).
- **Backpressure:** when a slot has N pending requests and the next request would exceed `frame_max`, that request waits for the slot to free up. Same shape as today's "pipeline slot full" suspend behavior.

**Sim test invariants:**
- `assert(call_batch_count == result_batch_count)` (pair assertion)
- `assert(total_payload + trailer_size ≤ frame_max)` (bounded)
- `assert(byte_count > 0 for every trailer item)` (no zero-length sub-requests)

---

## Error semantics

TB pattern (`tigerbeetle.zig:450-468`): per-event sparse results `{index, error_code}` — events that succeed emit no entry; events that fail emit a `{batch_index, error_code}`.

**Tiger-web port: dense, not sparse.** Each HTTP request must produce a full HTTP response (status + headers + body). The reply trailer encodes one `byte_count` per request, in order. There's no "skip on success" — every request gets a reply slot.

**Per-request errors are encoded in the response body**, exactly as today (an HTTP 200 with an error message in the body, per the framework's always-200 convention). No batch-level error codes; a malformed batch frame is a protocol violation handled by `MultiBatchDecoder.init` returning `error.MultiBatchInvalid` (TB analog at `multi_batch.zig:160-220`).

---

## Replay / determinism

- **Unit of replay = the CALL frame.** Same as TB's "one prepare = one journal entry."
- All requests in a batch are committed atomically as one WAL entry. Replay re-applies them in trailer order.
- Per-request order within a batch is the order they appear in the payload (tiger-web's pipeline slot enqueues in arrival order).
- Crash recovery: a partial-batch on disk (header without complete body) is rejected via CRC mismatch — no half-batch state. Same as TB.

This preserves the determinism guarantee. **Batching does not weaken replay.**

---

## Phased implementation plan

### Phase 0 — Spec
- ✅ TB research synthesis (this doc, sections above)
- 🔴 Land this plan as `docs/plans/sidecar-batching.md`
- 🔴 Update `decision-multi-language-sidecar.md` with a "Batching" section pointing here

### Phase 1 — Port `multi_batch.zig`
- 🔴 Copy `tigerbeetle/src/vsr/multi_batch.zig` to `src/framework/multi_batch.zig`
- 🔴 Apply the named departure: change `TrailerItem` from `u16` to `u32`, rename semantic from `element_count` to `byte_count`, drop `element_size` from `MultiBatchEncoder.init`
- 🔴 Port the tests verbatim, plus add tiger-web-specific edge cases (heterogeneous request types in one batch)
- 🔴 Document every diff from TB at the top of the file (cp-discipline)
- **Done when:** `framework/multi_batch.zig` round-trips through encode/decode for empty, single-batch, multi-batch, max-batch, padding-edge cases.

### Phase 2 — Wire to SHM frames
- 🔴 Update `framework/wire.zig` (CALL/RESULT primitives) to encode/decode batched frames
- 🔴 Single-request CALLs become a batch of 1 (uniform path)
- 🔴 Tiger-web side: update `sidecar_dispatch.zig` to build batched CALLs and parse batched RESULTs
- 🔴 Sidecar side: update TS sidecar's `dispatchHandleRender` to iterate requests via `MultiBatchDecoder`, build replies via `MultiBatchEncoder`
- 🔴 Pair assert `batch_count(CALL) == batch_count(RESULT)`
- **Done when:** existing benchmarks run unchanged through the new framing (batch-of-1 = today's behavior).

### Phase 3 — Auto-batcher
- 🔴 Update slot-state machine: when a slot has a CALL in flight, new requests accumulate into the slot's next-CALL builder
- 🔴 On RESULT arrival, demultiplex N replies back to N originating connections by trailer index
- 🔴 Trigger: only "in-flight CALL completed and ≥1 pending request"
- 🔴 No time-based flush
- **Done when:** measured throughput matches projection (~2.6× single-request).

### Phase 4 — Validation
- 🔴 Run full bench sweep: native + sidecar (TS, Zig) at single-request and batched
- 🔴 Document scaling factor: does it match the 2.6× projection?
- 🔴 Verify replay still works (sim tests)
- 🔴 Verify CFO fuzzers exercise the batching paths
- **Done when:** the throughput numbers in this doc's "Why batching" table get updated with measured post-batching values.

### Phase 5 — Cleanup & spec close-out
- 🔴 Remove the multi-process direction from `decision-multi-language-sidecar.md` (or downgrade to "for users with documented needs"); batching obviates most cases
- 🔴 Update MEMORY.md `project_shm_benchmarks.md` with the new numbers and "batching delivered the gain that multi-process would have"
- 🔴 Delete this plan file (per `docs/plans/` lifecycle).

---

## Risks

| Risk | Likelihood | Mitigation |
|---|---|---|
| TB `multi_batch.zig` doesn't port cleanly (Zig stdlib differences, struct layout assumptions) | Low — it's pure data manipulation | cp first; trim only by named justification (per CLAUDE.md cp-discipline rule) |
| Heterogeneity departure surfaces a TB-design decision we're missing | Medium | Document the departure, ship it, watch for issues during prototype |
| 2.6× projection doesn't materialize (other bottleneck appears) | Medium | If under 2× post-prototype, profile the new hot path before continuing |
| Auto-batcher's "trigger only on in-flight completion" causes latency under low load | Low — same shape as TB's | At c=1 a single request still pays the round-trip; that's expected |
| Sim/replay break because of the new batching path | Low — single-request remains a batch of 1, same path | Sim tests should pass without modification; assert this is true |

---

## Effort estimate

- Phase 1 (port multi_batch.zig): ~half day. Mechanical port + tests.
- Phase 2 (wire): ~1 day. Touches `wire.zig`, `sidecar_dispatch.zig`, TS sidecar.
- Phase 3 (auto-batcher): ~1-2 days. Slot machinery + demultiplexing.
- Phase 4 (validation): ~half day.
- Phase 5 (cleanup): ~hour.

**Total: ~3-4 days of focused work.**

---

## Open questions

1. **Trailer item size: u32 vs u16?** u32 supports request bodies up to 4 GiB. u16 caps at 64 KiB which is plenty for HTTP headers but not for large file uploads. Recommendation: **u32** to match modern HTTP body sizes; the trailer is small even with N=1000 requests (4000 bytes overhead).

2. **Should single-request CALLs become batch-of-1 immediately, or keep the unbatched path as a fast path?** TB removed the unbatched path entirely (deprecated). Recommendation: **batch-of-1 only**; one path is simpler.

3. **Per-request opcode: in payload or trailer?** TB puts op in the message header (homogeneous batches). Tiger-web puts op in each request payload (heterogeneous). **Recommendation: payload**, matches today's CALL format. Trailer stays pure framing.

4. **Worker dispatch under batching?** A batch of 4 requests might collectively dispatch 0-4 worker calls. Worker dispatch becomes part of the batch's RESULT trailer, demultiplexed alongside the response. Inherits TB's atomic-at-batch-layer guarantee. Spec when implementing Phase 3.
