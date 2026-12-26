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
writes. `Server.mutation_turn` names the slot that is. Which one is next
is not a matter of who is ready first: every operation that may write is
given its time before anything of it runs, joins a queue in the order of
those times, and only the first in the queue takes the turn. So
mutations commit in the order of their times
(`decision-operation-time.md`). Reads take no turn and use every free
slot; a read that runs beside a mutation sees the rows either before or
after it, which is a valid order for two requests that overlapped.

This is TigerBeetle's prepare and commit, kept to the part of our
pipeline that needs it: the primary gives an operation its timestamp and
its place when it prepares it, several are prepared at once, and they
commit one at a time in that order.

## The queue and the turn

`server_mutations.zig` holds both. `Server.mutation_queue` is the slots
of the mutations in flight, in the order of their times; a slot is in it
at most once, so it is bounded by the pipeline slots.

What a mutation needs before its first CALL decides how it starts:

| Path | Joins the queue | Takes the turn |
|---|---|---|
| Sidecar, two trips | when it takes its slot | after its first trip, before its declared queries run |
| An operation a worker submitted (named or failure) | when it takes its slot | the same |
| Sidecar, one trip | when it takes its slot, only with the queue empty | at once: its rows go with its first CALL |
| Zig handler | the same, before its prefetch; its `route` is given no time | at once |
| Cron that writes | when it starts, the same | at once |

The first two run `route` and `prefetch` before they need a row, so
their first trips overlap with each other and with the mutation that has
the turn. One whose first trip is over and whose place is not the first,
or that finds the turn taken, waits in its slot
(`.execute_route_prefetch`).

The last three are **barriers**. Their rows are read before their first
CALL, so they can start only when no mutation before them is left. One
that finds the queue not empty gives its slot back, having run nothing,
and waits: a connection in `mutation_waiting`, a cron as due
(`mutation_cron_waits`). While a barrier waits, every mutation that
comes after it waits behind it; otherwise a steady load of two-trip
writes would keep the queue from ever emptying. Once a barrier has
started, two-trip writes start their first trips behind it.

A one-trip mutation whose `route` reroutes it, or whose prefetch falls
back to two trips, is first already and keeps the turn over both.

A place is left in one function (`Mutations.leave`) however the
operation ends: committed, failed, timed out, its client gone, its
process dead. The next one is woken then. Nothing is given back but the
place: a time that was not used is a gap, and no order depends on there
being none.

**A request whose path names a read and a write.** Two routes can share
a method and a path, and the handlers' `route` functions decide. Such a
request joins as a two-trip mutation if any of them writes
(`Mutations.request_kind`, from the route table, at no cost for a GET,
which no write may have). If it turns out to be the read, it leaves the
queue at its route result and reads at the time it was given. A route
result that names a write when no route of the request does is refused as
a violation: its phases ran at a read's time, with no place in the queue.

## Who goes next

`Mutations.resume_waiting`, run after every dispatch that finishes a
mutation and on every tick:

1. the first in the queue, if its first trip is over and nobody has the
   turn;
2. an operation for a worker's end, if one is ready (`submitted_start`),
   the oldest dispatch's first;
3. a cron that is due (`cron_try_start`);
4. the connections in `mutation_waiting`, oldest first, as far as each
   may start.

A poll (`poll_sidecar`) tries the second and third, in the same order.
They come before the connections because they are otherwise looked for
only on a poll, and under load the queue may never be seen empty on one.
A worker's end cannot hold requests up for long: each resolves a
dispatch that an earlier committed request made, and its commit always
appends the log entry that does.

**What one waits for.** A mutation waits for those before it, each of
which ends within the sidecar's response timeout. A slow or silent first
trip therefore holds up every write behind it for up to that timeout,
also those of another request process. That is the price of the order.
It was so before for a mutation that was slow with the turn; what is new
is that a first trip counts too.

Waiting mutations hold slots, which reads need. The number is bounded by
the slots, and the measurement of reads beside writes below shows no
loss.

## What was tried

- **The turn taken after the first trip, by whoever was ready first**
  (until 2026-12-25). Fast, and its times were not in the order of the
  commits: the time was taken before the first CALL, so a later one could
  commit first.
- **The turn held over both trips**, taken together with the time
  (built 2026-12-25, never released). Right, and no first trips
  overlapped: `create_order` at 64 connections went from 60k to 38k a
  second.
- **Asking a prefetch again under the turn** when another mutation has
  committed since. One more trip under contention, and one operation
  would see two times.
- **Letting the SDK say whether `now` was read**, and moving the time
  when it was not. It makes the order depend on every SDK telling the
  truth about its handlers.

## Cost

64 connections, real sidecar, req/s, before → after:

| | before (wrong answers) | after |
|---|---|---|
| `transfer_inventory` (two writes) | 41k | 30k |
| `create_product`, already exists | 72k | 52k |
| `get_product` | 68k | 70k |
| 32 readers beside 32 writers | — | 43k reads, 23k transfers |

The queue against the version before it (d823cb0b, where a two-trip
mutation took the turn after its first trip, whoever was ready first),
measured 2026-12-25 on the owner's machine: real sidecar, server and
sidecar on a core each, the database in memory, 64 connections, req/s:

| | before | with the queue |
|---|---|---|
| `create_order` refused (two trips) | 61.2k | 61.3k |
| `create_order` committed, without its worker | 15.4k | 15.3k |
| `transfer_inventory` (one trip) | 30.9k | 31.1k |
| those two alternating on each connection, the order refused | 40.2k | 39.0k |
| those two alternating, the order committed | 21.1k | 20.8k |
| 32 readers beside 32 two-trip writers, in all | 83.6k | 83.1k |
| 32 connections of two-trip writes beside 32 of one-trip | 60.7k and 0 | 19.5k and 19.5k |

With one connection nothing differs by more than 2%.

Measured again with main (d4300ae1) merged, against main alone, six runs
each, the mean and in brackets the lowest and highest:

| | main | with the queue |
|---|---|---|
| `create_order` refused | 60.6k (57.6-62.3) | 59.6k (58.4-60.5) |
| alternating, the order refused | 39.7k (39.4-40.0) | 38.5k (38.0-39.4) |
| alternating, the order committed | 20.0k (19.4-22.0) | 20.3k (19.1-21.9) |
| 32 readers beside 32 two-trip writers | 81.4k (80.5-82.3) | 82.7k (81.5-83.5) |

The refused order alone was 1.7% lower here and equal in the first
measurement: the ranges overlap, so a loss of that size is neither shown
nor ruled out.

**Alternating writes lose 3%** when the order is refused, in both
measurements. The likely cause, not proven: a one-trip write is a
barrier, and while it waits the two-trip writes behind it cannot start
their first trips, so the sidecar has nothing to do beside the mutation
that has the turn. The known way to try to win it back, neither built
nor measured: let one one-trip write be given its time and wait in a
slot, its rows read when it has the turn, so that what comes behind it
can start. It would cost a slot that reads could use.

**The last row was a fault of the version before.** A mutation that
waited in its slot was given the turn before one that waited on its
connection. As long as other clients kept sending two-trip writes, one
was always in a slot, and one-trip writes were not answered at all: 0 in
six seconds. A queue in the order of the times cannot do that.

A mutation costs one sidecar round trip with nothing else writing,
about 33 µs. Batching several mutations into one round trip is the way
to get that back, and is not done.

## Tests

`sim_sidecar_concurrency.zig` (a submitted operation's in
`sim_sidecar_workers.zig`, a cron's in `sim_sidecar_cron.zig`),
"mutation turn: ...": first trips of two mutations are out at once; they
come back in reverse and commit in order; the first fails, times out,
loses its client or turns out to be a read, and the second goes on; a
barrier is not starved by two-trip writes that keep coming, a one-trip
one, a Zig handler and a cron; clients that send only one-trip writes
beside clients that send only two-trip ones are each answered within
three answers to each of the others (in the version before, not at all);
a read does not wait; a closing sidecar
answers the one in flight and those waiting.
`sim_sidecar_mutation_time.zig` has the times.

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
some state the model passed through while it was in flight. The clock
steps back and ahead meanwhile, and each commit's time is after the
last's (`decision-operation-time.md`). It counts the steps in which two
first trips were out at once (`first_trips_overlap`): a server that ran
them one at a time would pass every other check.

Bugs planted to see that it is held (2026-12-25), each caught by a
simulation test, by the fuzzer, or by both: the turn granted in the order
the first trips come back, with the server's assertions and with them
silenced; a place kept after its operation ended; a barrier started
beside others; a time issued after the last committed one, or the same
one twice; nothing waiting behind a barrier, a connection's or a cron's;
a read that keeps its place; first trips sent one at a time; the second
CALL at another time; a restart that forgets the log's last time.
