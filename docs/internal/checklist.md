# Post-implementation checklist

After implementing a feature, walk through these before committing.

## Domain constraints
- [ ] Variable-length output capped by a constant in `message.zig`, not the renderer
- [ ] State machine enforces the cap; renderer asserts it
- [ ] Buffer sizes derived at comptime from the domain constant

## Assertions
- [ ] Preconditions asserted at public entry — private helpers trust the caller
- [ ] No runtime assert for something comptime can check
- [ ] No re-checking what a caller already proved (unless pair assertion from a different code path)
- [ ] Pair assertions where data flows between two code paths (write path → storage → read path). The read side asserts what the write side promised. Example: `bind_param` writes u128 as 16-byte big-endian BLOB; `read_column` asserts `column_type == SQLITE_BLOB` and `column_bytes == 16`. Catches schema drift, column reordering, or a type change on one side without updating the other.
- [ ] **Cheap by construction:** every `assert(...)` in a hot path evaluates a scalar comparison or struct-field access. No `std.mem.eql`, `std.mem.indexOf`, `list.contains`, function calls, or O(N) walks inside an unconditional `assert()`. TB's hot-path asserts (`replica.zig`) are entirely scalar — that's how they ship ReleaseSafe in production at high throughput.
- [ ] **Expensive paranoia is gated by `constants.verify`.** Anything that walks a structure, copies bytes, or calls a non-trivial function as part of a check goes inside `if (constants.verify) { ... }`. Examples in the codebase: `framework/list.zig:70-71`, `framework/queue.zig:102`. Examples from TB: `pipeline.verify()`, `manifest.assert_no_invisible_tables(...)`, `list.contains(link)`. `constants.verify` is OFF in ReleaseSafe and ReleaseFast by default; ON in Debug; opt-in via `-Dconfig-verify=true` for fuzz/sim/integration.
- [ ] **`defer self.invariants()` is hot-path-aware.** The body must be cheap (a handful of scalar checks). If it walks state (counts elements, iterates lists, etc.), wrap the call as `defer if (constants.verify) self.invariants();` so production strips it. TB's `replica.zig` has *one* such site in 12K lines; if your file has many, audit whether each is actually invariant-shaped or just defensive-code-shaped.
- [ ] **Asserts pulled out of hot paths.** Per-request validations (HTTP parse, route match, body parse) should validate at the boundary once, then trust internally. A 50-assert request budget at 20K rps = 1M assert evaluations per second — even at 5ns each, that's 5% of CPU.

## Tests
- [ ] New encoding path covered by fuzzer
- [ ] New state transition exercised by sim
- [ ] Worst-case sizing validated (comptime derivation or unit test)
- [ ] New type in bind_param/read_column has a fixed-input round-trip test and is covered by the seeded round-trip fuzzer
- [ ] Test assertions check the **actual system invariant**, not a proxy for it. Assert on the system's real output contract (response body content, database state, observable side effects) — never on implementation details or assumed protocol behavior that the system doesn't actually use. A test that checks a proxy can pass for months while hiding a real bug, and actively misdirects debugging toward phantom infrastructure issues.
  - Case study: a sim test used HTTP status codes (404 vs 200) to distinguish "delete won" from "update won" in a race. The server always returns 200 — status is in the body. The 404 branch was dead code. The test only passed when the update won the race, and the failure was misdiagnosed as a SimIO multi-connection bug for an entire debugging session. Fix: check `body_contains("Product not found") or body_contains("Updated")` — the actual observable contract.
- [ ] **New fuzzer registered in CFO.** Adding `foo_fuzz.zig` and wiring it into `src/fuzz_tests.zig` is half the job. The fuzzer also needs an entry in `src/scripts/cfo.zig`'s `Fuzzer` enum AND weights table, or it gets zero continuous-fuzzing coverage and rides on smoke-seed luck alone. Tag names must match `fuzz_tests.zig` exactly — CFO calls `tiger-fuzz {tag_name}` and silently fails dispatch on mismatch.
- [ ] **Fuzz generator input distribution matches the property under test.** If `inject_X_frame` is meant to test the X rejection path, its input distribution must not cover the Y rejection path by accident (e.g., a "corrupt-frame" generator that flips length-prefix bytes triggers oversized rejection instead of CRC rejection). Constrain the generator's range so every input deterministically reaches the property under test; don't add a second test for Y.

## Concepts
- [ ] No intermediate abstraction that just forwards a value without transforming it (exception: capability restriction wrappers like ReadOnlyStorage that subtract methods are structural, not indirection)
- [ ] Decision made at the layer that has the information (not forwarded through a wrapper)

## Hardening

After the checklist passes, do two focused passes:

**Assertions pass.** Read the code and inventory every invariant the code assumes during execution. If an invariant isn't asserted at the correct outermost boundary, add an assertion. Inner code should be able to trust outer assertions. Then review: what would the TigerBeetle team say about these assertions?

**Test pass.** Look for code that would benefit from:
- Fixed-input unit tests — prevents regression on known cases
- Seed unit tests — finds unhandled edge cases when input data is unpredictable
- Simulation tests — ensures integration across the full stack

**Mutation pass (when shipping a new fuzzer).** Verify the assertions are real, not theatrical: temporarily introduce a synthetic bug in the production code path the fuzzer claims to cover (e.g., disable a CRC check, inject an off-by-one, drop a class of input). Run the fuzzer; confirm it panics AT THE EXPECTED ASSERTION LINE, not at some unrelated check. Revert the mutation. Curated mutation testing only proves the bugs you imagined are caught — see `feedback_mutation_testing_for_assertion_confidence` memory for caveat — but it's the cheapest way to flip "I think the fuzzer covers X" into "I verified the fuzzer covers X for these specific bugs."

## Audit (periodic)

Derived from SQLite's testing page, filtered through TB's principles. These aren't per-feature checks — run them periodically against the whole codebase.

### Function length (70-line limit)
- [ ] No function in `state_machine.zig`, `server.zig`, `connection.zig`, `storage.zig`, `app.zig` exceeds 70 lines. TB: "Art is born of constraints." If a function is too long, centralize control flow in the parent and move non-branchy logic to helpers.

### Hot-loop extraction
- [ ] Hot loops use standalone functions with primitive args (no `self`). TB: "the compiler doesn't need to prove that it can cache struct's fields in registers." Check `server.zig` tick, `connection.zig` recv/send paths, `state_machine.zig` prefetch/execute.

### Argument passing
- [ ] Function args > 16 bytes passed as `*const` when the callee doesn't need a copy. Prevents accidental stack copies and catches caller bugs where an alias is mutated mid-call.

### In-place construction
- [ ] Large structs initialized in-place via out-pointer (`fn init(target: *Self) void`), not returned by value. Prevents intermediate copies and assumes pointer stability.
