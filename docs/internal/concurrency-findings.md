# Concurrency: what more slots and more sidecars buy (2026-12-05)

Measured for the owner. Nothing was changed by it; what it suggests is
in `docs/plans/todo.md` under "After the per-project compile".

## What it says

- **Two pipeline slots are enough for reads. More add nothing.** One
  slot gives 62,000 product pages a second; two give 84,000; four,
  eight, sixteen and thirty-two give the same or slightly less. The
  default is 4.
- **A second, third or fourth sidecar process adds nothing to any
  workload measured**, and each one takes a whole processor core all
  the time, idle or not, and about 190 MB. The server and one sidecar
  already fill the one path every request takes.
- **The server is the limit for reads**: it sits at 91 to 97% of one
  core. Throughput does not move between 8 and 120 connections; only
  the wait grows, in step with the connections.
- **Writes run at 25,000 to 27,000 a second whatever the slots**, as
  designed: one mutation at a time. But some three-second runs stalled
  (2,700 to 18,000 a second, with a slowest percentile of 26 to 205
  ms). **The cause is the drive, not the server** (found later the
  same day; "Write stalls" below).
- **Sixteen or more slots make mixed traffic worse.** Nine reads to
  one write: 74,000 a second at 2 to 8 slots with a slowest percentile
  near 1 to 2 ms; 66,000 at 16 and 32 slots with it at 8 to 17 ms.
- **Orders that start a worker: about 1,200 to 1,600 a second are
  accepted, the rest are refused (503).** (Since 2026-12-10 a refusal
  is the failure page, nothing applied, not a 503.) The limit is the 16 workers
  that may be unfinished at once, with a worker that takes 10 ms. With
  four sidecars fewer orders are refused but fewer are accepted too
  (about 1,100 a second), each takes 7 to 63 ms, and the server is at
  96%. **That is not explained either.**
- **Memory**: the server takes 31 MB with one slot, 51 with four, 77
  with eight, 108 with sixteen, 128 with thirty-two. A sidecar takes
  185 to 220 MB.
- **Idle**: the server uses no processor time. A sidecar uses a whole
  core, because it polls shared memory without sleeping.

## How it was measured

The TypeScript example (`examples/ecommerce-ts`) with its real Node
sidecar, a server built in ReleaseSafe for each pair of
`-Dpipeline-slots` and `-Dsidecar-count`, a database on an NVMe drive
(ext4), one machine with 28 cores that was doing other work at the
time. The client is closed-loop: each connection sends one request and
waits for the answer. Runs are three seconds each, so a figure is good
to a few percent and a single odd run is not a finding.

Workloads: `get` one product page (one round trip to the sidecar);
`list` the product list; `search` (two round trips); `write` create a
product; `mixed` nine `get` to one `write`; `order` create an order,
which dispatches a worker that waits 10 ms and completes.

The scripts and raw series are outside the repository
(`~/.cache/tiger-conc-bench/`); they are a client of about a hundred
lines of Node and a loop over the builds.

## Figures

Requests a second, and in brackets the median and the slowest
percentile in milliseconds. One sidecar unless said.

### Reads

| slots | get, 8 conns | get, 64 | get, 120 | list, 64 | search, 64 |
|---|---|---|---|---|---|
| 1 | 62,895 (0.12 / 0.33) | 61,609 (0.99 / 1.55) | 62,245 (1.87 / 2.23) | 22,063 (2.85 / 3.42) | 13,304 (4.76 / 5.93) |
| 2 | 84,073 (0.09 / 0.29) | 84,236 (0.72 / 1.06) | 83,138 (1.38 / 1.78) | 39,943 (1.56 / 1.86) | 20,028 (3.10 / 3.83) |
| 4 | 83,572 (0.09 / 0.24) | 84,857 (0.72 / 1.01) | 84,233 (1.38 / 1.67) | 40,440 (1.54 / 2.10) | 20,721 (3.05 / 3.35) |
| 8 | 78,296 (0.10 / 0.20) | 84,027 (0.74 / 0.98) | 84,048 (1.41 / 1.62) | 40,804 (1.55 / 1.76) | 20,984 (3.03 / 3.24) |
| 16 | 80,392 (0.10 / 0.19) | 81,626 (0.78 / 1.00) | 80,558 (1.47 / 1.81) | 39,426 (1.60 / 2.07) | 21,119 (3.01 / 3.21) |
| 32 | 79,832 (0.10 / 0.19) | 79,590 (0.79 / 1.03) | 79,898 (1.48 / 1.77) | 40,040 (1.57 / 2.07) | 20,992 (3.02 / 3.56) |
| 8, 2 sidecars | 80,718 (0.10 / 0.18) | 84,092 (0.75 / 0.95) | 84,099 (1.41 / 1.66) | 40,843 (1.55 / 1.74) | 20,965 (3.03 / 3.48) |
| 8, 4 sidecars | 84,785 (0.09 / 0.18) | 83,685 (0.75 / 1.04) | 83,771 (1.41 / 1.67) | 40,361 (1.57 / 1.80) | 20,458 (3.07 / 4.10) |

One connection alone gets 42,000 to 45,000 `get` a second (median
0.02 ms) in every build.

### Writes and mixed traffic

| slots | write, 8 conns | write, 64 | write, 120 | mixed, 64 | mixed, 120 |
|---|---|---|---|---|---|
| 1 | 26,277 (0.20 / 4.70) | 18,937 (1.71 / 9.10) | 2,745 (3.44 / 205) | 57,206 (1.08 / 1.47) | 57,406 (2.04 / 2.40) |
| 2 | 25,618 (0.20 / 4.85) | 23,625 (1.72 / 14.5) | 7,894 (3.43 / 179) | 74,270 (0.83 / 1.13) | 74,060 (1.57 / 1.95) |
| 4 | 26,633 (0.20 / 4.73) | 25,385 (1.71 / 8.66) | 24,959 (3.34 / 11.0) | 73,756 (0.84 / 1.15) | 74,204 (1.58 / 1.91) |
| 8 | 26,292 (0.20 / 4.73) | 25,255 (1.72 / 8.56) | 24,746 (3.36 / 11.3) | 73,516 (0.85 / 1.09) | 72,942 (1.62 / 1.93) |
| 16 | 26,313 (0.20 / 4.71) | 25,757 (1.69 / 8.56) | 16,339 (3.34 / 127) | 67,345 (0.16 / 8.26) | 65,739 (0.16 / 16.9) |
| 32 | 26,517 (0.20 / 4.72) | 25,274 (1.70 / 8.58) | 11,586 (3.37 / 152) | 65,656 (0.16 / 8.39) | 65,982 (0.16 / 16.9) |

The stalled write runs are not tied to a build. Four slots at 120
connections, six runs in a row: 27,000, 25,600, 17,100, 18,600,
24,800, 24,600 a second, with the slowest percentile between 10 and
71 ms.

### Write stalls: the drive

Measured with a 100 ms timeline of answers, every `fsync` the server
made (strace), and the kernel's dirty pages and the drive's counters
every 50 ms. Four slots, one sidecar, 32 connections, 40 s.

- **A stall is a slow `fsync`.** Normally SQLite's checkpoint syncs
  take 1 to 4 ms; in a stall each takes about 100 ms, the drive
  reports 50 to 120 s of write time a second (deep queues), and
  answers fall from 24,500 a second to 2,500 to 9,000 for seconds at a
  time.
- **The drive does it without the server.** A script writing what the
  server writes (370 MB/s, a sync after every 2 MB) stalls the same
  way after about 12 s: syncs from 1.5 ms to 45 ms, 42 MB/s. The drive
  is a WD SN770 (no DRAM of its own) behind disk encryption, its
  filesystem 97% full; sustained writes past its fast cache are known
  to do this on such drives.
- **The server does not stall when the disk does not.** The same load
  with the database on a RAM disk: 35,600 a second, and the slowest
  100 ms holds 83% of the median one. On a SATA SSD (SanDisk): 9,900
  a second, slower but steady (the slowest tenth of intervals at 92%
  of the median).

| where the database is | writes a second | slowest 100 ms / median |
|---|---|---|
| RAM disk | 35,569 | 83% (no stall) |
| SATA SSD | 9,889 | 46%; 10th percentile 92% |
| NVMe (home) | 17,263 | 0%; 10th percentile 49% |

**Why so much is written.** About 9.6 KB reaches SQLite's own log per
insert (two 4 KB pages and their frame headers), against 285 bytes in
ours, and the checkpoints write the pages again into the database: 370
MB/s at 24,500 inserts a second. Two pages because the example's
`products` has a BLOB primary key on a rowid table, so an insert
changes the table and its key's index, and every request commits on
its own. This is how SQLite works, not a defect. Committing the
mutations of one tick together ("Batch SQLite transactions per tick",
deferred in `todo.md`) would write each page once per tick rather than
once per request; it is a design change, not made here.

**For benchmarks:** a write figure from this machine says as much
about the drive's state as about the code. Compare writes on a RAM
disk (the server's cost) and state the drive for any figure on disk.

At 16 and 32 slots the median of mixed traffic falls to 0.16 ms while
the slowest percentile rises to 17 ms: reads overtake a write that is
waiting, and with many slots they can keep doing so.

### Orders (a worker per order)

Accepted orders a second; the rest of the requests were refused with
503 because 16 workers were already unfinished (since 2026-12-10: the
failure page, nothing applied).

| build | 1 conn | 8 conns | 32 | 64 | 120 |
|---|---|---|---|---|---|
| 4 slots, 1 sidecar | 1,040 | 1,251 | 1,574 | 1,592 | 1,599 |
| 8 slots, 4 sidecars | 1,026 | 1,177 | 1,171 | 1,062 | 1,281 |
| 16 slots, 4 sidecars | 1,032 | 914 | 1,174 | 1,270 | 1,501 |

Sixteen workers of 10 ms each is 1,600 a second, which is what one
sidecar reaches. The refusals are taken before anything of the order
is committed: three seconds at 64 connections answered 4,742 orders
with 200 and 19,117 with 503, and the database held 4,742 orders, all
paid by their workers. `test-sidecar` asserts the same for one request
(its write, its log entry, its dispatch), from a sidecar's handle and
from a Zig one. A refusal closes the connection, so a client that is
refused pays for a new connection as well.

## What it suggests

Recorded as open items, not done:

1. ~~Find the cause of the write stalls.~~ The drive (above). Left:
   whether to commit a tick's mutations together, which would cut what
   is written per request.
2. Find why four sidecars make orders slower and put the server at
   96%.
3. Consider 2 as the default number of slots, or keep 4 and say that
   it is headroom, not throughput. Do not go past 8.
4. Say in the guide that more sidecar processes do not make a server
   faster today, and what each costs.
5. A sidecar that sleeps when there is no work was explored and set
   aside before ("SHM transport: unified wait" in `todo.md`); a whole
   core for an idle application is the price of that, and it is worth
   the owner knowing the figure.

## Polling: the idle core and the four-sidecar slowdown (2026-12-06)

**Idle.** A sidecar has two poll loops over shared memory: requests
(`shm_client.ts`) and workers (`sidecar.ts`). The request loop backed
off to a 1 ms timer when idle; the worker loop re-armed itself with
`setImmediate` on every turn and never did. That loop was the whole
cost: with it on a timer an idle sidecar uses 0% of a core instead of
100%. The server, idle, uses none.

**Four sidecars.** The request loop went idle after 1,000 empty turns,
which is well under a millisecond, not the "~10 ms" its comment said.
With four sidecars each sees every fourth request, so between two of
them it had gone idle, and each order waited about 1 ms on the timer.
Orders are mutations and the server runs them one at a time, holding
the turn while it waits, so every order paid that millisecond: about
1,000 a second, a median that grew with connections, and the server at
98% polling for answers. Measured by keeping the loop from going idle:
four sidecars then took as many orders as one.

**Changed** (`packages/ts`): both loops go idle after 10 ms without
work by the clock (`idle_after_ms`), and neither while a worker of the
process runs (its completion comes back as a request soon). Alternated
runs, old against new, three seconds each:

| orders a second | 1 conn | 8 conns | 64 conns |
|---|---|---|---|
| 1 sidecar, old | 1,046 to 1,068 | 1,213 to 1,239 | 1,596 to 1,604 |
| 1 sidecar, new | 860 to 864 | 1,101 to 1,128 | 1,590 to 1,599 |
| 4 sidecars, old | 1,016 to 1,025 | 1,185 to 1,206 (median 7 ms) | 1,028 (median 64 ms, server 98%) |
| 4 sidecars, new | 801 to 817 | 1,274 to 1,282 | 1,590 to 1,592 (median 9 ms, server 41%) |

Product pages are unchanged (84,000 a second on either). Idle: 0%.

**Left: one connection takes about 18% fewer orders.** Not explained.
Keeping either loop from ever going idle does not bring it back, so it
is not the backoff itself. A finding that bears on it: the server
polls shared memory without waiting only while a *request* is with the
sidecar (`Server.wait_next`). While only workers run, it waits for
network activity, up to a 10 ms tick, before it sees a worker's
database query or its result. At one connection the only activity is
the client's own retries, so a worker's cycle is long (about 15 to 19
ms for a 10 ms worker) and depends on timing elsewhere. Whether the
server should poll while workers run is a design decision (it would
spin for as long as a worker runs, up to its deadline); not made here.

## Slots, again: more workloads, the database on a RAM disk (2026-12-06)

Three runs of each, 64 connections, 3 s, one sidecar, the database on a
RAM disk so the drive does not decide writes. Requests a second (range
over the three), median and slowest percentile in ms.

| slots | dashboard (3 queries) | search (2 trips) | mixed 9:1 | write |
|---|---|---|---|---|
| 1 | 16,251-16,455 (3.88 / 4.2-4.5) | 13,014-13,164 (4.85 / 5.2-6.0) | 57,173-57,837 (1.07 / 1.6-1.7) | 40,169-40,545 (1.55 / 2.1) |
| 2 | 27,763-28,001 (2.27 / 2.5-2.8) | 19,954-20,160 (3.15 / 3.5-3.6) | 75,201-76,212 (0.81 / 1.45-1.47) | 38,711-40,181 (1.55 / 2.1-2.2) |
| 4 | 28,430-28,614 (2.22 / 2.4-2.5) | 20,328-20,535 (3.11 / 3.5-3.6) | 74,618-75,675 (0.82 / 1.3-1.4) | 39,206-39,808 (1.59 / 2.1) |
| 8 | 28,256-28,368 (2.24 / 2.4-2.5) | 20,234-20,438 (3.12 / 3.5-3.6) | 72,926-73,735 (0.84 / 1.24-1.29) | 39,101-40,067 (1.56 / 2.1-2.2) |
| 16 | 27,811-27,900 (2.26 / 2.5-2.6) | 20,391-20,584 (3.10 / 3.3-3.5) | 66,821-70,946 (0.16 / 7.9-8.3) | 39,635-39,972 (1.57 / 2.1) |

What it says, on this machine:

- Two slots reach the ceiling on every workload; four and eight are
  within 2% of two. The default (4) costs nothing measurable here, and
  2 would gain nothing measurable. **Nothing here argues for changing
  the default.**
- Sixteen slots raise the slowest percentile of mixed traffic about
  six times again (1.3 to 8 ms): the earlier result holds.
- Writes: 40,000 a second on a RAM disk at any slot count (one
  mutation at a time); the 25,000 measured before was the drive.

Not shown: other hardware. Every figure here is one 28-core machine
with one NVMe drive.

