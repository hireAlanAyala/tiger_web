# The throughput of the example's server, as measured

Written by `./zig/zig build scripts -- compare`, one line for each pass of
a clean tree; only a line measured on main is committed
(`decision-bounded-work.md`). The product page through the
real sidecar, 64 connections, on the owner's machine: the medians of five
runs of each. The last line's head is the next comparison's base. Numbers
of two lines are of two days: only a line's ratio compares code.

| date | base | head | base, requests/s | head, requests/s | ratio |
|---|---|---|---|---|---|
| 2026-12-25 | 67bf1b5f2cb7 | 9057c8514161 | 102030 | 102256 | 1.002 |
