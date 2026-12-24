# Speed

Kissly is fast, and it keeps checking its own work.

## Fast

A Kissly server answers up to 113,000 requests a second on a two-core machine.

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
<p>Requests a second on the same two-core machine, 64 connections.</p>
</div>

Each process runs on one core and owns its own database, so adding cores adds speed.

Kissly's runtime uses fixed memory. It sets aside all the memory it needs when it starts, and never asks for more while it runs. That makes it one of the fastest and safest server runtimes: no pauses to manage memory, and no running out of memory under heavy traffic.

Measure your own app with:

```sh
kissly benchmark
```

## Checked

The CFO, Kissly's continuous fuzzing orchestrator, never stops testing.

- **Years of traffic in a day:** an agent can put about 57 years of simulated traffic through an app in one day.
- **Billions of checks:** more than 149 billion simulated operations have been checked against the app's rules and an independent answer key.
- **Bad data never saves:** when anything is off, the app stops instead of saving it.
- **One number to replay:** every failure comes back as a single number that plays it back exactly.

!!! note "Notes"
    The numbers on this page were measured on one machine. Your own numbers depend on your hardware and your app.
