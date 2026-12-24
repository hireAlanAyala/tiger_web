# Dev tools

Because every phase is pure, Kissly can run your code again in ways other frameworks can't. Here's what comes with it.

- **Failure pages that explain themselves:** under `tiger-web dev`, a failure page shows what your handler threw and the two commands that read and replay it. A server you deploy shows only the reference.
- **The failure record:** `tiger-web failures` lists what went wrong, newest first, and shows one failure in full by its reference: what your handler was given and what it threw.
- **Replay:** run your handlers again on a recorded request, exactly as they saw it, and step through it with a debugger (`NODE_OPTIONS=--inspect-brk`).
- **Replay diffs:** when a replay's answer changes, Kissly shows what moved: the status, each write, each worker asked for, and the page from the first place it differs.
- **Editable recordings:** save a request as plain text with `--export=<file>.json`, change it, and run it again to try a "what if".
- **A determinism check:** `tiger-web replay --all` plays back every recorded request, each in a fresh process, and names those whose answer changed.
- **Tracing:** capture a Chrome Tracing file from a running server.

## The CLI

Kissly is built for the terminal first. Everything is a command of one program, `tiger-web`, so people and AI can build, check and run an app from the same place.

The CLI and its errors are inspired by Rust's. An error points at the exact line, says what went wrong in plain words, and suggests the fix:

<div class="codehilite"><pre><span class="er">error[clock_read]</span><span class="eb">: a handler reads the machine's clock</span>
<span class="ep"> --&gt;</span> src/orders.ts:3:17
<span class="ep">  |</span>
<span class="ep">2 |</span> <span class="k">export</span> <span class="k">function</span> <span class="nx">render</span><span class="p">(</span><span class="nx">ctx</span><span class="p">)</span> <span class="p">{</span>
<span class="ep">3 |</span>   <span class="k">const</span> <span class="nx">today</span> <span class="o">=</span> <span class="nx">Date</span><span class="p">.</span><span class="nx">now</span><span class="p">();</span>
<span class="ep">  |</span>                 <span class="er">^^^^^^^^^^ `Date.now()` reads the clock</span>
<span class="ep">  |</span>
<span class="ep">  =</span> <span class="eh">in</span>: [render] .get_order
<span class="ep">  =</span> <span class="eh">why</span>: a handler run again on the same operation (a live page, a replay, a test) must give the same answer
<span class="ep">  =</span> <span class="eh">help</span>: use the operation's time: `req.now` in a [route], `ctx.now` in a [prefetch], [handle] or [render]</pre></div>

### Build and run

Start a project, install its packages, and run it in development. `dev` rebuilds on every change:

```sh
tiger-web new --ts todos
cd todos
npm install
tiger-web dev src/
```

Build the server you ship. This is also where every phase is checked against its rules:

```sh
tiger-web build src/
```

Run it in production. What follows `--` is the command that runs your handlers:

```sh
tiger-web start --db=app.db -- sh -c 'exec npx tigerweb-sidecar "$SHM" "$SOCK"'
```

### Look inside

List what went wrong, play one failure back by its reference, and capture a trace of a running server:

```sh
tiger-web failures tiger_web.db
tiger-web replay tiger_web.db 3f9a0c51
tiger-web trace --max=50mb :3000
```

### Manage the database

```sh
tiger-web schema --db=app.db apply schema.sql
```

### Scripting

`replay` exits with 0 when every answer is the one recorded, 1 when one differs and 2 when it was refused, so you can chain it. This checks a test run's recorded requests, and builds the server only when they pass:

```sh
tiger-web replay --all test.db && tiger-web build src/
```
