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
