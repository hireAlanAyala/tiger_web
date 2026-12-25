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
   ./zig/zig build --release=safe -Dproject=examples/ecommerce-ts/tigerweb/project.generated.zig -Demit-llvm-ir
   ```

   In `zig-out/bin/tiger-web.ll` search the size (`i64 262144, i1`). The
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
- **A rented machine**: it waits until a second person needs the verdict.
