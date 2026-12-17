# Decision: one mutation at a time (the mutation turn)

## What goes wrong without it

A handler computes its writes from the rows prefetched for it:
`transfer_inventory` reads both products, then writes
`inventory - quantity` and `inventory + quantity`. With several pipeline
slots, two such requests can both read the rows before either writes.
The second to commit then overwrites the first with values computed
from the old rows.

Measured on 2026-12-04 through the real sidecar, four slots: 2,000
concurrent transfers of 1 were all answered "Transferred" and the
target gained 500. One in four, exactly: one per slot.

This was reachable with several sidecars from the start, and with one
sidecar since a sidecar was allowed to serve every slot at once.
Zig handlers were never affected on their own: they read and write
inside one dispatch.

Since 2026-12-13 the example writes stock relative (`SET inventory =
inventory - ?2`), so its transfers would no longer overwrite each
other. The turn is still what makes a handler's decision hold: the
check it makes on its rows (enough stock) is about the rows its write
lands on (`decision-application-rules.md`).

## The rule

At most one mutation is between reading its rows and committing its
writes. `Server.mutation_turn` names the slot that is. Reads take no
turn and use every free slot; a read that runs beside a mutation sees
the rows either before or after it, which is a valid order for two
requests that overlapped.

This is TigerBeetle's serial commit, kept to the part of our pipeline
that needs it. The `sidecar_*_mutation_seq` counters that preceded it
recorded the order but nothing waited on them; they are gone.

## Where the turn is taken and given back

| Path | Taken | If taken by another |
|---|---|---|
| Sidecar, one trip | before the server runs the predicted queries (`try_dispatch_1rt_slot`, set in `send_combined_for_slot`) | the slot is given back, the connection joins `mutation_waiting` |
| Sidecar, two trips or rerouted | before the declared queries run (`commit_execute_route_prefetch`) | the slot stays in `.execute_route_prefetch` |
| Zig handler | before the handler's prefetch (`commit_prefetch`) | the slot is given back, the connection joins `mutation_waiting` |
| An operation a worker submitted (named or failure) | before its declared queries run (`commit_execute_route_prefetch`), as a request of two trips | the slot stays in `.execute_route_prefetch` |
| Cron that writes | when its CALL goes out (`cron_try_start`, set in `send_combined_for_slot`) | stays due, nothing taken |

Given back in `pipeline_reset` (written, cancelled, or the connection
closed), and in `shm_on_rerouted` when the guessed operation is dropped.

## Who goes next

`resume_mutation_waiter`, run after every dispatch that finishes a
request and on every tick:

1. an operation for a worker's end, if one is ready (`submitted_start`):
   it is started, and takes the turn later, before its queries, as
   above;
2. a cron that is due (`cron_try_start`; since the crons, 4111954);
3. the waiting slot that reached the sidecar first;
4. the head of `mutation_waiting`.

A poll (`poll_sidecar`) tries the same first two, in the same order:
a worker's end, then a due cron.

A worker's end is first because runs are only looked for on a poll,
and under load the turn passes from waiter to waiter without being
seen free on a poll. It cannot hold requests up for long: each resolves
a dispatch that an earlier committed request made. Until 2026-12-17 a
worker's completion took the turn before its CALL went out; an
operation submitted for a worker's end now goes the two-trip road, and
every one of them is a mutation, so its commit always appends the log
entry that resolves its dispatch. A cron comes before
the requests for the same reason: one that writes would otherwise wait
for as long as requests keep coming.

A waiting connection is bounded by the mutations ahead of it, each of
which ends within the sidecar response timeout.

## Cost

64 connections, real sidecar, req/s, before → after:

| | before (wrong answers) | after |
|---|---|---|
| `transfer_inventory` (two writes) | 41k | 30k |
| `create_product`, already exists | 72k | 52k |
| `get_product` | 68k | 70k |
| 32 readers beside 32 writers | — | 43k reads, 23k transfers |

A mutation costs one sidecar round trip with nothing else writing,
about 33 µs. Batching several mutations into one round trip is the way
to get that back, and is not done.

## Tests

`sim_sidecar_concurrency.zig` (a submitted operation's in
`sim_sidecar_workers.zig`), "mutation turn: ...": the second mutation waits
without a slot (one trip) or in its slot (two trips); a read does not
wait; a closing sidecar answers both, on one trip or two, and so does
the response timeout (the slot waiting is answered whichever slot is
found first: no slot is woken until every slot on the closing sidecar
is reset); a worker's submitted operation waits, then goes first. Each was run against the server with the corresponding part
of the fix removed.

## How it is held

`src/mutation_turn_fuzz.zig` (fuzzer `mutation_turn`) keeps up to
seven clients sending read-modify-write transfers between accounts, on
one trip, two trips and the Zig handler, beside reads, while the
simulated sidecar answers in random order after random delays, from
the rows its CALL carried. Writes and handles fail, sidecars go silent
or restart, and clients leave, at swarm ratios. The order of commits
is the log's: the server writes an entry in the transaction just
before its COMMIT, one at a time, and recovery replays that order. The
fuzzer reads each entry as it is written, replays it into a serial
model, asserts the entry's writes are the ones the model computes from
the state before it, and compares the database with the model. A
request told it applied committed exactly once; one told nothing
changed never did; the sum of the accounts never changes; a read shows
some state the model passed through while it was in flight. With the
turn's exclusion removed on any one path (and the server's own
assertions on the turn silenced), it fails within about a hundred
requests on most seeds.
