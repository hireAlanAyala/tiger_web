# A client that stops reading: what closes it (measured 2026-12-11)

Two reviews said the server has no deadline on sending a response, so
a client that stops reading holds its connection and, for a page over
64 KiB, one of the eight large response buffers, forever. Measured: it
does not. The kernel closes such a connection about 92 seconds after
the client last took any of the response, the send fails, and the
buffer goes back to the pool. No mechanism was added.

## Why

Every accepted connection gets the TCP options of `set_tcp_options`
(`src/framework/io.zig`, called from `maybe_accept` in `server.zig` on
every fd `try_accept` returns). One of them is `TCP_USER_TIMEOUT`,
90,000 ms. On Linux it bounds how long sent data may stay
unacknowledged, and also (since a 2021 fix for zero windows, so on any
current kernel) how long data may wait untransmitted because the peer's
receive window is zero: a client that keeps its socket open and does not read is
answered by zero-window probes, and when they have gone on for 90 s the
connection is aborted. The pending send completes with an error,
`send_callback` closes the connection (`do_close`), and `do_close`
gives back the borrowed buffer (`send_buffer_release`). If the whole
response is already in the kernel's send buffer, the send has
completed, the buffer was given back then, and the abort ends the
receive that follows instead (`recv_callback`, `do_close`).

## What was run

Linux 7.3.4 (Arch), ReleaseSafe server built by `tiger-web build` for a
scaffolded TypeScript project with one added handler, `GET /big`, whose
page is 100,000 bytes of text (100,011 with its tags): over a
connection's 64 KiB, so it borrows a large buffer. One sidecar,
`--log-debug`, the server's default 8 large buffers. A Python client
(`stall.py`, kept outside the repository) that every second counts the
server's established connections (`ss`), makes one fast `GET /big`
(full page or the failure page), and follows the server's log.

1. **Loopback (MTU 65,536).** Nine clients with `SO_RCVBUF` 1 KiB send
   `GET /big` and never read. Loopback's send buffer takes the whole
   100 KB page at once, so no send was left pending and no large
   buffer stayed held: the fast client got the full page throughout.
   The nine connections were closed 93 s after the request
   (`recv: peer closed or error`, the receive after the completed
   send).
2. **Loopback at MTU 1,500, in an unprivileged network namespace**
   (`unshare -rn`, where the server and the clients run alone), so the
   send buffer is that of an ordinary network link. Nine stalled
   clients as above, and one more that vanishes (an `nft` rule drops
   every packet to and from its port once its request is in). Eight of
   the stalled clients held all eight large buffers: the ninth, the
   vanished one and every fast request for `/big` got the failure page
   (445 bytes; the server warned "all 8 large response buffers are in
   use", 94 times). 93 s after the requests, the eight pending sends
   failed together (`send: error`), and from then on the fast client
   got the full page again.
3. **Two clients that vanish** (MTU 1,500; small window, then every
   packet dropped): both sends failed 92.5 s after the drop began.
4. **One client that vanishes with its window open** (default receive
   buffer, packets dropped right after its request): closed 94 s
   later.

Every server process was stopped by its pid and process group at the
end of each run; none was left behind.

## The bound, and what it does not cover

- A client that takes no byte of the response for 90 s is closed
  within a few seconds after that (the zero-window probes back off; the
  abort is checked when a probe is due): 92.5 to 94 s measured. A
  machine that vanishes is closed the same way.
- **A client that keeps reading, however slowly, is not closed.** Each
  byte it takes is progress and starts the 90 s again: a client that
  reads a few bytes every minute holds its buffer as long as it likes.
  A deadline counted as time without progress, which `docs/plans/todo.md`
  asked for, is the kernel's timeout; one that also closes this client
  must bound the life of a send or its rate, which a slow but honest
  link also hits.
- **A keep-alive connection idle between requests is never closed
  while its peer lives.** `SO_KEEPALIVE` (first probe after 60 s idle,
  then every 10 s) is answered by a live peer: two such connections were
  open and idle after 200 s in runs 1 and 2. A peer that has vanished
  does not answer, and `TCP_USER_TIMEOUT` then decides when to close it
  (with keepalive on, it replaces the probe count): about 90 s after the
  last thing it heard (from the code and `tcp(7)`; not measured).
- **A connection that sent half a request and stopped is not closed
  either** while its peer lives (same runs): the server has nothing to
  send, so only keepalive runs. Both hold one of the 128 connections,
  not a large buffer.

## What follows for the pool

The count stays 8 (`constants.response_large_buffers_max`). The owner
held it at 8 until the server had a deadline on a send; that deadline
exists, in the kernel: a client that stops reading holds a buffer for
at most about 92 s. Eight stalled clients still refuse every large
page for that long (run 2), and a client that trickles holds one with
no bound: a larger count does not close either, it only raises the
number of clients they take.
