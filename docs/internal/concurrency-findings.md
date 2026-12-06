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
  ms). **The cause is not known.**
- **Sixteen or more slots make mixed traffic worse.** Nine reads to
  one write: 74,000 a second at 2 to 8 slots with a slowest percentile
  near 1 to 2 ms; 66,000 at 16 and 32 slots with it at 8 to 17 ms.
- **Orders that start a worker: about 1,200 to 1,600 a second are
  accepted, the rest are refused (503).** The limit is the 16 workers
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
71 ms. A write waits for the disk (SQLite's log and ours), so the
first thing to rule out is the drive and the other work on the
machine; the second is the order in which waiting mutations are taken
up.

At 16 and 32 slots the median of mixed traffic falls to 0.16 ms while
the slowest percentile rises to 17 ms: reads overtake a write that is
waiting, and with many slots they can keep doing so.

### Orders (a worker per order)

Accepted orders a second; the rest of the requests were refused with
503 because 16 workers were already unfinished.

| build | 1 conn | 8 conns | 32 | 64 | 120 |
|---|---|---|---|---|---|
| 4 slots, 1 sidecar | 1,040 | 1,251 | 1,574 | 1,592 | 1,599 |
| 8 slots, 4 sidecars | 1,026 | 1,177 | 1,171 | 1,062 | 1,281 |
| 16 slots, 4 sidecars | 1,032 | 914 | 1,174 | 1,270 | 1,501 |

Sixteen workers of 10 ms each is 1,600 a second, which is what one
sidecar reaches. A refusal closes the connection, so a client that is
refused pays for a new connection as well.

## What it suggests

Recorded as open items, not done:

1. Find the cause of the write stalls before anything else here: it is
   the one result that could be a defect.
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
