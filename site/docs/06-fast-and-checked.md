# Speed

Kissly is fast, and it keeps checking its own work.

## Fast

A Kissly server answered up to 113,000 requests a second on a two-core machine.

<div class="compare">
<table id="cmp-table">
<thead><tr><th>Operation</th><th>Kissly</th><th>Fastify</th></tr></thead>
<tbody>
<tr><td>Get an order</td><td>113,000</td><td>97,000</td></tr>
<tr><td>Get a product</td><td>98,000</td><td>78,000</td></tr>
<tr><td>Create a product</td><td>59,000</td><td>38,000</td></tr>
<tr><td>List orders</td><td>84,000</td><td>28,000</td></tr>
<tr><td>A typical mix</td><td>57,000</td><td>38,000</td></tr>
</tbody>
</table>
<p>Requests a second for the example shop with TypeScript handlers, on the same two-core machine, 64 connections.</p>
</div>

A server runs on one core, with its handlers on another. To use more cores, you run more servers, each with its own database, and split your data between them.

Kissly's server sets aside all the memory it needs when it starts, and never asks for more while it runs. So it has no pauses to manage memory, and doesn't run out of memory under heavy traffic.

## Checked

Kissly's own server is tested the way TigerBeetle tests itself.

- **Simulation:** the whole server runs against simulated connections, disks and handlers, with dropped connections, storage errors and crashes injected on purpose.
- **Fuzzing:** each boundary, like the HTTP parser, the log and the failure record, is fed random and damaged input.
- **One number to replay:** every run comes from one seed, so a failure it finds plays back exactly from that number.
- **Around the clock:** the CFO, a continuous fuzzing orchestrator, keeps running the fuzzers on new seeds and reports the seeds that fail.
- **Bad state never saves:** the server is full of assertions, and when one fails, it stops instead of carrying on in a wrong state.

!!! note "Notes"
    The numbers on this page were measured once, on one machine. Your own numbers depend on your hardware and your app.
