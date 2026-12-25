# Decision: nothing large in a pipeline slot, nothing large on the stack of a request

## What goes wrong without it

A build with safety (ReleaseSafe, what production runs) writes a pattern
over memory that is given the value `undefined`, all of it. A slot is
reset whole after every request, and it held the two buffers of a
sidecar's answer: about 400 KB written for every request. The functions
that build a CALL held the rows and the arguments as locals: 250 to
500 KB more for every CALL. Nobody read any of it.

It cost about two fifths of the throughput of a page, and was found
three weeks after it arrived, because nothing refused it.

## The rules

1. **A slot is small.** What of it is large is its `PipelineSlot.Memory`:
   the message, the declarations and the handle answer. One for each
   slot, allocated once at start, the slot's own for the server's life.
   It is never lent and never moved. The slot holds pointers into it.
2. **A slot is reset by being initialised again**, with one struct
   literal (`PipelineSlot.init`). A field with no default does not
   compile until it is named there. Bounds checked at compile time, on
   the slot's size and on each field's, refuse a large field put back.
3. **The message is built in place** and read through `msg()`, which
   asserts there is one (`msg_set`). It is passed by pointer.
4. **A CALL is written where it is sent**: in its slot's request area of
   the shared memory. Its rows must be read first, because the frame's
   layout needs their length, so they go into one buffer for the server
   (`call_rows`), whose `acquire` asserts nobody else holds it. An
   answer to a worker's query is written in place too, rows and all.
5. **Nothing is filled in production.** In a build that checks
   (`constants.verify`: Debug, `test-sidecar`) a slot's memory is filled
   with the pattern when the slot is let go, and `call_rows` when it is
   released.

## Why one visitor's bytes do not reach another

In production a buffer keeps the bytes of the request before it. Every
buffer is written from its start for the length in use and read for
that length, and the lengths are asserted in production. What lies past
the length is not read; a read of it is a failed assertion.

In a build that checks, what lies there is the pattern and not a
well-formed page or row, so a read that slips past an assertion changes
the bytes of a page or a CALL. The tests compare both exactly
(`sim_sidecar_answers.zig`, "slot buffers").

Zeroing the buffers instead is the cost this removes. Zeroing only what
was used needs a second length for each buffer, new state to get wrong,
against a read the asserts already stop.

## Why a slot owns its memory

The declarations and the message are held while a slot waits for the
mutation turn (`decision-mutation-turn.md`), across ticks, and every
slot can be waiting at once. A pool smaller than the slots would add a
refusal; a pool as large as the slots is ownership with bookkeeping.

The handle answer is used within one dispatch, so one buffer for the
server would do: 262 KB less for every slot after the first. It would
make "an answer never waits" a rule of memory, and two open items would
break it (batching SQLite transactions, waiting for a large response
buffer). It stays with the slot.

## Where this follows TigerBeetle, and where not

As there: large memory allocated once and held by pointer
(`message_pool.zig`), an owner that keeps its buffer for life
(`message_buffer.zig`), a reset by one literal that names the buffers
(`StateMachine.reset`), `ScratchMemory`, the fill on release under
verify and nothing in production.

Ours:

- `ScratchMemory.release` fills the buffer under verify. TigerBeetle's
  holds sort keys; ours holds one visitor's rows before another's.
- `reset` calls `init`, where theirs repeats the literal: a slot let go
  is a new slot by construction.
- The bounds at compile time. The mistake was invisible once.

## What it leaves

`docs/plans/todo.md`, "Memory written for every request".
