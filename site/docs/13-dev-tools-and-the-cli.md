# Dev tools

Because every phase is pure, Kissly can run your code in ways other frameworks can't. Here's what comes with it.

- **Replay:** play any failure back exactly as it happened, and step through what each phase saw and decided.
- **The REPL:** run any single phase on its own, with recorded, generated or hand-written inputs. Replay one handle, try a different row in prefetch, or check what render shows for a status.
- **Replay diffs:** when a replay's answer changes, Kissly shows exactly what moved, like `stock: 8` becoming `stock: 9`.
- **Editable recordings:** save a request as plain text, change it, and run it again to try a "what if".
- **Regression tests:** keep the recordings of bugs you fixed. `kissly replay tests/` runs them all after every change.
- **Fuzzing:** Kissly throws random but valid user inputs at your operations to find the cases you didn't think of.
- **Simulation:** days of traffic, crashes and slow disks, run in minutes. The same seed gives the same run every time, so anything it finds can be played back.
- **Workload generators:** describe how your users behave in ordinary code, like signing up, adding todos and deleting them, and simulation plays it out at scale.
- **Fault injection:** worker timeouts, dropped connections and storage errors, injected on purpose and the same way every run.
- **Failures by hash:** every failure simulation finds gets a short reference that brings back the exact run.
- **Failure shrinking:** a failure found after fifty thousand steps is cut down to the few steps that still cause it.
- **The CFO:** short for continuous fuzzing orchestrator. It keeps fuzzing and simulating your code around the clock, and saves every failure it finds for you to replay.
- **Load testing:** `kissly benchmark` runs a mix of your operations at full speed and tells you how they hold up.
- **Tracing:** follow a single request through every phase, with the reference from its failure page.

## The CLI

Kissly is built for the terminal first. Everything the runtime and the server can do, you can do with a command, so people and AI can build, test and run an app from the same place.

Every command prints plain, exact results, and exits with a code that says how it went. That makes each one easy to script.

The CLI and its errors are inspired by Rust's. An error points at the exact line, says what went wrong in plain words, and suggests the fix:

<div class="codehilite"><pre><span class="er">error[K012]</span><span class="eb">: prefetch only runs queries</span>
<span class="ep">  --&gt;</span> src/todos.rs:14:5
<span class="ep">   |</span>
<span class="ep">14 |</span>     <span class="n">db</span><span class="p">.</span><span class="n">save</span><span class="p">(</span><span class="n">todo</span><span class="p">);</span>
<span class="ep">   |</span>     <span class="er">^^^^^^^^^^^^^ this saves to the database</span>
<span class="ep">   |</span>
<span class="ep">   =</span> <span class="eh">help</span>: move it into <span class="c1">`// [handle] .add_todo`</span></pre></div>

### Build and run

```sh
kissly new todos        # start a new app
kissly dev              # run it, and rebuild on every change
kissly check            # check every phase against its limits
kissly start            # run it in production
```

### Look inside

```sh
kissly failures         # list what went wrong, newest first
kissly replay 4f2a      # play one failure back exactly
kissly repl .add_todo   # run one operation's phases by hand
kissly trace :3000      # follow requests through every phase
```

### Test

```sh
kissly replay tests/    # rerun every saved bug
kissly fuzz             # throw random, valid inputs at every operation
kissly simulate         # run days of traffic in minutes
kissly cfo              # keep fuzzing and simulating around the clock
kissly benchmark        # measure how fast your app runs
```

### Manage the database

```sh
kissly schema apply schema.sql
```

### Scripting

Because every command exits with a clear code, you can chain them. This reruns your saved bugs, then the simulator, and starts the app only when both pass:

```sh
kissly replay tests/ && kissly simulate && kissly start
```
