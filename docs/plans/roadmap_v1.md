# Roadmap v1 — Foundations First, Then Throughput

**Status:** active. Created 2026-05-06.
**Supersedes:** `roadmap_v0.md` (feature track) for now. v0 resumes after Phase 4 of this roadmap lands.

## Why this exists

The sidecar batching investigation (round 3 audit) surfaced that several "obvious next steps" rest on primitives we don't have yet. Trying to ship batching without those primitives produces grafted shapes — Option A persisting bytes nobody reads, theatrical pair-assertions, audit-flagged WAL-contract collisions. The right fix is to build the primitives first, then the throughput work lands cleanly.

The throughline: **TigerWeb claims deterministic single-writer correctness as its value proposition.** That property is structural or it's aspirational. Aspirational determinism is a marketing claim; structural determinism is built up phase-by-phase, with each layer trusting the one below it because every layer was built to be trusted (per CLAUDE.md philosophy).

Past pattern from MEMORY.md (`feedback_tb_port_effort_inflation`, `feedback_match_tb_optimize_default_exactly`, `feedback_diff_tb_before_extending_tidy`): **every TB shortcut compounded into 3× rework cost.** This roadmap is the no-shortcut path.

## High-level sequence

```
Release engineering
        ↓
Input log
        ↓
Replay determinism
        ↓
Sidecar batching
```

Four phases, in order. Each phase's substrate is the prior phase's deliverable. Skipping ahead breaks something downstream.

## Phase 1 — Release engineering ✅ landed (Phase 7 cut deferred)

**Plan:** done — primitives landed across commits `6013ea2..58b7d02`. Phase 7 (first cut) deferred; tracked in `docs/plans/todo.md` item 17.

**Goal:** every binary has a versioned, ordered, human-meaningful identity. The same identity is stamped on persisted state in later phases. Cannot be forgotten — build-time gate errors if code changed without a changelog entry.

**Why first:** Logs (Phase 2), checkpoints (Phase 2), and replay assertions (Phase 3) all need to stamp + check `Release`. Without the type and the discipline established, those phases either invent placeholder versions (rework) or skip the version-isolation property (which defeats Phase 3's whole purpose).

**Deliverables:**
- `Release` + `ReleaseTriple` types (cp from TB's `src/multiversion.zig:173-267`)
- `Multiversion` interface, `single_release`, `ReleaseList` (cp from TB's `src/multiversion.zig:22-171`)
- **Multiversion bundling machinery** — `parse_elf`, `parse_macho`, `parse_pe`, `MultiversionOS`, embedded-binary handling (~1900 lines from TB's `multiversion.zig`). Adopted at v0.1.0; dormant with N=1 release, activates at N≥2.
- `CHANGELOG.md` with TB-shape format including TigerTracks 🎧 + breaking-change-tracking header
- `changelog.zig` script (cp from TB's `src/scripts/changelog.zig`)
- `release.zig` script (cp from TB's `src/scripts/release.zig`, Zig-only build path; pushes `main:release` per release cut)
- `-Dconfig-release` build option + comptime parse (cp from TB's `build.zig` + `src/config.zig`)
- `.github/workflows/release.yml` and `release_validate.yml` (cp from TB; use `ref: release`)
- **Two-branch git model** (`main` for development; `release` updated by release.zig per cut)
- **CFO branch split** (cp from TB's `src/scripts/cfo.zig:690, 815-847`; 40/40/20 budget split + 3× weekend boost)
- Devhub seed-record tagging by branch

**Estimated scope:** 3-4 weeks (with TB-port effort inflation: 3.5-5 weeks). Phase 0 absorbs pre-flight inventory + `vsr` → `tiger_web` namespace mapping + `upstream-tb-sha.txt` recording + ops prereqs filing + executable-against-fixtures validation harness — real work that de-risks every later phase.

**Out of scope:** none. Audit pass surfaced that earlier deferrals (CFO branch split, multiversion bundling, two-branch model) all had imminent triggers — deferring them was the divergence-then-burn pattern. Adopt now.

## Phase 2 — Input log

**Plan:** to be written when Phase 1 lands.

**Goal:** every committed CALL frame is appended to a durable input log, stamped with the binary's `Release`. The log is the source of truth for replay (Phase 3) and for future audit/forensics consumers.

**Why second:** Replay (Phase 3) needs an input log to read from. The log entries need `Release` stamps, which is why Phase 1 comes first.

**Deliverables (anticipated):**
- Append-only input log file format (length-prefixed, CRC-checked frames + `Release` stamp per entry)
- SQLite checkpoint mechanism using WAL2 mode for online snapshots
- `Release`-tagged checkpoint metadata table
- Validation harness: append-only log fuzzer (random write/read/recover patterns; assert no corruption)
- Recovery state machine that pairs checkpoint + replayable log range

**Anticipated scope:** 1-2 weeks (with effort inflation: 1.5-2.5 weeks).

**Out of scope (deferred):** the actual replay consumer. Phase 2 builds the log; Phase 3 reads it.

## Phase 3 — Replay determinism

**Plan:** to be written when Phase 2 lands.

**Goal:** crash recovery re-executes handlers from the input log, producing byte-identical SQLite state. Within a single `Release`, replay is structurally deterministic. Handler purity becomes a hard contract enforced at compile time and in tidy.

**Why third:** Recovery rewrite needs the input log (Phase 2) and `Release` stamps (Phase 1) to make the version-isolation gate work.

**Deliverables (anticipated):**
- Validation harness: determinism fuzzer (random input streams; assert byte-identical state across re-runs of the same `Release`)
- Handler purity comptime checks (no `std.time`, no `std.os.environ`, no PRNG outside seeded sources, etc.)
- Tidy rule: SQL strings rejected if they contain `CURRENT_TIMESTAMP`, `RANDOM()`, etc.
- Recovery rewrite in `main.zig`: read latest checkpoint → replay input log entries with matching `Release` → assert convergence
- Refuse-to-start on `Release` mismatch with operator error message; paves the way for future multiversion bundling
- Worker dispatch idempotence as documented hard contract + fuzzer coverage

**Anticipated scope:** 2-3 weeks (with effort inflation: 3-4 weeks).

**Property unlocked:** every assertion in every handler runs on every recovered prepare. Recovery becomes integrity audit. Cross-path assertions (commit vs replay) actually fire on both paths.

## Phase 4 — Sidecar batching

**Plan:** `docs/plans/sidecar-batching.md` (existing; will be revised against the post-foundation substrate before implementation starts).

**Goal:** amortize the 16.5µs per-request SHM round-trip across N requests. Projected 2.6× sidecar throughput at N=4.

**Why last:** with Phase 3's replay determinism in place, the audit's WAL-contract concerns disappear — the CALL frame in the input log is the input log entry; replay re-decodes it via `MultiBatchDecoder`; sub-batch boundaries are inline data; Option A is structural rather than grafted; `dispatch_count_delta` cross-path assertion fires at commit AND replay.

**Anticipated scope post-foundation:** 4-7 days (down from the 5-6 days estimated against the old substrate, because the audit's significant issues resolve themselves).

**Pre-implementation step:** the existing `docs/plans/sidecar-batching.md` will be revised to reflect the post-foundation substrate. Several sections become simpler (Option A), some stricter (release-tagged frames), some can be removed entirely.

## Cross-phase principles

**Validation harness first.** Every phase lands a fuzzer or comptime check before the implementation. TB's discipline: build the failure detector before the thing it detects. Per `feedback_verify_compensating_layers_run` in MEMORY.md.

**cp first, trim second.** When porting TB primitives (Release, Multiversion, changelog generator, release script), start from the TB file in its entirety and remove with named justification. Per CLAUDE.md "Porting from TigerBeetle" section. Document deletions at the top of the trimmed file.

**Each phase to main as it completes.** Don't batch the whole sequence into a long-running branch. Quality improves visibly with each phase. The framework is shippable at every phase boundary.

**Effort estimates pre-inflated.** Per `feedback_tb_port_effort_inflation` in MEMORY.md, foundation-shape ports run 25-50% over first-look. Phase estimates above include inflation; they're realistic, not optimistic.

**Re-read TIGER_STYLE.md before each phase.** Per `feedback_pre_phase_tiger_style_reread` — 20 minutes of upfront re-read cuts the land-then-retrofit round count substantially. Treat this as a hard prerequisite to Phase 1, 2, 3, 4 each.

## Total scope

| Phase | Optimistic | With inflation |
|---|---|---|
| Release (with multiversion bundling, two-branch, CFO split, executable Phase 0) | 3-4 weeks | 3.5-5 weeks |
| Input log | 1-2 weeks | 1.5-2.5 weeks |
| Replay determinism | 2-3 weeks | 3-4 weeks |
| Batching (post-foundation) | 4-7 days | 1-1.5 weeks |
| **Total** | **7-9.5 weeks** | **9-13 weeks** |

## Risk

The user-visible throughput ceiling stays at ~32K sidecar rps for 6-9 weeks under this plan. Mitigations:

- Each phase's deliverable improves the framework on its own merits (release engineering, audit log, deterministic recovery) — not all gains are deferred to Phase 4.
- The existing batching plan is parked, not abandoned. It can be picked up at any phase boundary if external pressure (demos, customer commitments) makes throughput urgent. Doing so trades structural cleanliness for time.
- Phase 4 itself shrinks because foundation work resolves several audit-flagged concerns, partially offsetting the deferred timeline.

## Active plans

| Plan | Status |
|---|---|
| `docs/plans/release.md` | deleted 2026-05-07 — Phase 1 primitives landed; Phase 7 cut deferred to `todo.md` item 17 |
| `docs/plans/sidecar-batching.md` | parked — Phase 4 of this roadmap; will be revised against post-foundation substrate before implementation |
| `docs/plans/multi-language-adapters.md` | independent — multi-language adapter work, parallel concern |
| `docs/plans/roadmap_v0.md` | parked — feature roadmap, resumes after Phase 4 lands |
| `docs/plans/todo.md` | independent — broader backlog |

## Update log

- **2026-05-06** — Roadmap v1 created. Foundation-first sequence (Release → Logs → Replay → Batching) supersedes feature track for the next 7-9.5 weeks. v0 preserved as `roadmap_v0.md` and resumes after Phase 4 lands. Phase 1 plan started at `docs/plans/release.md`.
- **2026-05-06 (later)** — Phase 1 sub-phases 0+1 complete: pre-flight, build options, baseline, decision docs (incl. `decision-multiversion-format-uuid.md`), and verbatim cp of `tigerbeetle/src/multiversion.zig`. Commits `5c600e4`, `6013ea2`, `7fe91a2`, `4a6464c`. Phase 1 sub-phases 2-7 remain (split + trim + workflows + scripts + first cut).
