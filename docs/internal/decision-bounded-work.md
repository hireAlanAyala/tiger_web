# Decision: a request's memory and work are bounded by what it uses, and three guards hold it

## What goes wrong without it

A request once wrote about 400 KB whatever it used: buffers sized for
the largest request were inside a struct written whole, and were locals
declared `undefined`, which a build with safety fills
(`decision-slot-buffers.md`). The server served about half the pages it
could, for three weeks, and nothing said so: every test passed, and CI's
machines are too noisy for a threshold on throughput.

## The rules

1. **A slot is small**, and what of it is large is behind pointers.
   Bounds at compile time in `PipelineSlot`.
2. **What a slot, a connection and the server hold is written down**, in
   bytes: the memory snapshot.
3. **A request writes in proportion to the bytes it uses.** No write of a
   size fixed at compile time over 4096 bytes runs for a request that is
   served, but where the ledger says why.
4. **Raising a limit shows its cost in the commit that raises it.** The
   snapshot's numbers change, or the ledger's lines, or both.
5. **Throughput does not fall by more than 7% from the last commit
   measured** without someone deciding it.

## The three guards

| Guard | Rules | Runs | Cannot see |
|---|---|---|---|
| Write ledger, `src/write_ledger.txt` | 3, 4 | `build ledger`, a gate | writes whose length is known only at run time; loops that store byte by byte; SQLite; the sidecar; a small write done many times; whether a line is on a request's path (its reason is a person's claim) |
| Memory snapshot, `src/memory_snapshot_test.zig` | 2, 4 | `build test-sidecar`, a gate | what SQLite and node hold; whether the memory is touched |
| `compare` | 5 | by hand, on one quiet machine | anything between two measurements; writes, workers, streams and two trips, which its load does not take |

### The write ledger

The compiler's output names every fill, copy and move with its size.
`src/copyhound.zig` (TigerBeetle's, which reads copies) lists those of a
size fixed at compile time over 4096 bytes in the TypeScript example's
server, built for production, and `src/write_ledger.zig` compares the
list with the committed one. A line that is new, gone, of another size or
held another number of times fails the gate, and so does a line with no
reason. A reason begins with when the write runs: `startup`, `command`,
`failure`, `crash`, `worker` or `request`.

It reads ReleaseSafe, because the fill of an `undefined` local exists
only there, and for x86_64 Linux whatever machine builds it, so that
there is one ledger.

When the gate shows a line you did not expect:

1. Find it in the source. Build the server with its intermediate code
   beside it:

   ```
   ./zig/zig build --release=safe -Dproject=examples/ecommerce-ts/framework/project.generated.zig -Demit-llvm-ir
   ```

   In `zig-out/bin/server.ll` search the size (`i64 262144, i1`). The
   line ends with `!dbg !N`; the line `!N = !DILocation(...)` has the line
   number, and its `scope` and `inlinedAt` lead to the function and to
   who it was inlined into.
2. If a request that is served runs it, take the buffer out: into the
   slot's `Memory`, into one buffer for the server
   (`ScratchMemory`), or write where the bytes are sent.
3. Otherwise `./zig/zig build ledger -Dledger-update` writes the list
   again, keeping the reasons of the lines that did not change. Give each
   new line its reason.

The function named is the one the compiler left the write in, so a line
can move with an edit to another function. When this was built, four
servers of main's history and four small edits to a request's path were
compared: no line moved. A larger edit to `main.server_run` did move
some (#89): the compiler stopped putting four functions of the startup
into it, and 14 lines came back under other names, to be given their
reasons again.

### The memory snapshot

One test that prints what a slot, a connection and the server hold, each
line with the limits it follows from, and the total at 4, 8 and 32 slots.
It is compiled with the types and options of the server a project gets,
not with the simulation's. To update it:

```
SNAP_UPDATE=1 ./zig/zig build test-sidecar
```

### The comparison

```
./zig/zig build scripts -- compare
```

builds the example's server at the last commit measured and in the
working tree, runs the two in turn, and compares the medians. Under 0.93
it fails. The base run against itself comes first: apart by more than 3%,
the machine is too busy, and there is no verdict; nor is there one
while the cores it runs on are at work for others, which slows both
versions alike. A pass of a clean tree
adds a line to `throughput-log.md`, whose last line names the next base.
The base is not the parent commit, so that five losses of 3% do not pass
one by one.

Run it before pushing a change to a request's path, and when the gates
say the last line is over 50 commits old, or that there is none.

A line is committed only when its head is a commit of main. A branch is
squashed when it is merged, so its commits are not in main's history, and
a line that names one is no base for the next comparison. So:

- on main, after a merge: compare, and commit the line;
- on a branch, before the merge: `--base=<commit of main>`, and the line
  it adds is not committed.

### Our own machine, or a rented one

| Work | Where |
|---|---|
| Building, gates and tests | our own; at most four full runs of the gates at once, which `gates.sh` holds to by itself |
| Counting instructions | our own; other work on the machine barely changes the count |
| "Is it roughly faster?" | our own, when nothing else runs |
| A speed we act on or publish | rented, with processors of its own; one question for each machine, an hour unless more is needed |
| Full gates when the four places are taken and the queue is long | rented, the shared kind |

No key and nothing personal goes to a rented machine. It is taken down
when its question is answered, not when its time is up.

### On a rented machine

**A speed is compared only with another speed of the same machine, taken
in turn with it.** A machine nobody has measured on first runs a version
whose speed is known: if that is slow there too, it is the machine.

It was learned on 2026-12-27. A new machine served 18,000 product pages a
second where the last one had served 42,000, and it looked like a loss of
half. The same compiled files, copied to a machine of the old kind, served
41,700. The new one shared its processors with other customers and had
older ones, and its runs of one version lay 10% apart, so it could not
have shown a loss of 1% either.

- Speed: a machine whose processors are reserved. One version's runs lie
  1 to 2% apart there.
- Gates and tests: the shared kind is right. It has more cores for less.
- Copy the compiled versions to the second machine, do not build them
  again: then the machine is the only thing that differs.

## Where this follows TigerBeetle, and where not

As there: static allocation, a limit on everything, sizes derived from
limits, snapshots in the source, and `copyhound.zig` itself.

Ours: copyhound also reads fills and moves, it is a gate, and the
comparison fails. TigerBeetle runs copyhound by hand and reads its
throughput from a chart. Here the mistake went three weeks unseen.

## Not built, and why

- **A rule on the source's text** ("no large local"): it matches one
  spelling. The ledger reads what was compiled.
- **Instructions per request**: a fill is few instructions and much
  memory traffic, so the count misses exactly this.
- **A threshold on CI's throughput**: 3,000 to 24,000 requests a second
  for the same code.
- **Finding the request's path in the compiler's output**: inlining and
  calls through pointers make it wrong without saying so.
- **An allocator that asserts nothing is allocated after start**: it
  waits for the first application that runs for days, or for one such
  allocation to be found.
- **`compare` on a rented machine**: it waits until a second person needs
  the verdict.

## Limits: each one named, and nothing is cut

Owner, 2026-12-07 ("i like the limits"), in the code since 2026-12-09. The numbers:
`../guide/reference-limits.md`. Why each is what it is stands beside its constant,
most of them in `src/dte/protocol.zig`.

**What a buffer inside can hold is at least everything Kissly says is valid. Every
limit a developer can meet has a name, is checked where their code went over it, and
again by the server. Nothing is ever cut to fit.**

*Why.* A prefetch's queries were copied into a buffer sized by accident for something
else, cut in silence, and read past their end: a long search stopped the server.
Looking for its like found more: a value over 4 KB read from the database, a page over
64 KB, a page the SDK cut to fit, a statement that names `?256`, rows the sidecar could
not read and that reached a handler as missing.

- **An action's answer has one budget** for its status, writes, workers and page,
  with no fixed share for each.
- **A route's data is held to the project's `body_max`**, one number the developer
  sets, and not sized for the worst case: an address of 8 KB could make up to 49 KB of
  JSON. A project that takes long input raises it.
- **A page over 64 KB borrows a 128 KB buffer**, one of 8. Every connection with a larger
  buffer of its own was turned down (`decision-send-buffer-size.md`). 16 was
  proposed, and the owner kept 8 until a send had a deadline; it has one now
  (`send-stall-findings.md`) and 8 stays. Share of large pages refused, by how many
  buffers there are, measured 2026-12-09:

  | Slow clients (8 KB window, 20 KB a second) | 1 | 4 | 8 | 16 | 32 |
  |---|---|---|---|---|---|
  | 4, near | 11% | 1 to 2.6% | 0 | 0 | 0 |
  | 16, near | 38% | 5 to 7% | 0.9 to 3.7% | 0.1 to 1.5% | 0 |
  | 4, a 20 ms round trip | 99% | 43 to 44% | 0 | 0 | 0 |
  | 16, a 20 ms round trip | 99.9% | 98% | 71% | 43% | 0 |

  Fast clients never held one long, and small pages were never refused. The clients
  were simulated, asked again at once, and every page was 100 KB. As many stalled
  clients as there are buffers can hold them all, whatever the number.
- **What an answer over a limit gets**: `decision-sidecar-fault-model.md`.

Left, and small:

- **Zig handlers in the server are held to other limits.** Their page is at most the
  connection's 64 KB, and one past its render buffer stops the server; a read
  cuts a text longer than its field, with a warning; `queries_max` does not bind them.
- The buffer for a prefetch's queries, 128 KB a slot, is used only when a request takes
  two trips. It could share the answer's buffer: the two are never needed at once.

What the limits did to an application of our own, good and bad:
`rules-that-shaped-the-compiler.md`.
