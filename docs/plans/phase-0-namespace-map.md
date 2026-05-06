# Phase 0 — `vsr` → `tiger_web` namespace mapping

When TB code references symbols outside its file, those references go via
imports. This map enumerates every cross-module import in the TB files Phase
1-7 will cp from, and classifies the destination on TigerWeb's side.

Recorded 2026-05-06. TB SHA: `5d934474eac1c0e7bb975b9a3f23dff1b5166c55`.

## Classification scheme

- **(A) Already in TigerWeb** — direct mapping; no new code needed.
- **(B) Cp from TB in Phase 1+** — needs to be brought along with named approval.
- **(C) No analog / trim required** — TigerWeb has no equivalent; permission-gated trim.
- **(D) Stdlib** — language standard library; no mapping needed.

## Imports in `tigerbeetle/src/multiversion.zig`

| TB import | Classification | TigerWeb destination |
|---|---|---|
| `builtin`, `std`, `os`, `posix`, `elf` | (D) Stdlib | Same |
| `stdx` | (A) | TigerWeb's existing `src/framework/stdx/` (CLAUDE.md confirms) |
| `assert`, `maybe` from stdx | (A) | Same — already available |
| `constants` (TB's `src/constants.zig`) | (A) | `src/framework/constants.zig` (existing, 9.2k) |
| `IO` from `io.zig` | (A) | `src/framework/io.zig` (existing) |
| `Timeout` from `vsr.zig:708` | **(B)** | **Cp `Timeout` + its transitive deps from `vsr.zig`** (boundary cp, sub-50%). TB's `Timeout` is the right primitive for periodic polling with backoff (used by `MultiversionOS` for "has a new binary appeared on disk?" checks); the same semantics apply to TigerWeb's hot-replacement use case. **Default = cp**, not "trim with replacement." Constants may need calibration (TB's `rtt_ms` semantic is replica-coordination; ours is poll-interval) but the structure ports verbatim. See "Transitive dependencies" section below. |
| `vsr/checksum.zig` (re-exported as `pub const checksum`) | (A) | `src/framework/checksum.zig` (existing) |

## Imports in `tigerbeetle/src/scripts/changelog.zig`

| TB import | Classification | TigerWeb destination |
|---|---|---|
| `std` | (D) | Same |
| `stdx` | (A) | Same |
| `Shell` from `../shell.zig` | (A) | `src/shell.zig` (existing, confirmed via inventory) |
| `Release`, `ReleaseTriple` from `../multiversion.zig` | (B → A after Phase 1) | After Phase 1 lands, will be `src/framework/release.zig` |

## Imports in `tigerbeetle/src/scripts/release.zig`

| TB import | Classification | TigerWeb destination |
|---|---|---|
| `builtin`, `std` | (D) | Same |
| `stdx` | (A) | Same |
| `Shell` from `../shell.zig` | (A) | `src/shell.zig` |
| `multiversion` from `../multiversion.zig` | (B → A after Phase 1) | `src/framework/multiversion.zig` |
| `changelog` from `./changelog.zig` | (B → A after Phase 4) | `src/scripts/changelog.zig` |

## Imports in `tigerbeetle/src/scripts/cfo.zig` (sub-50% boundary cp — only branch-split feature)

The branch-split feature at lines 690 + 815-847 references in-file types. **Default for each = investigate existing `cfo.zig` first; if analog exists, map (A); if not, cp from TB (B).** No "trim with replacement" option per TB review — substituting a similar-looking-but-semantically-different existing type is the divergence pattern.

| TB symbol | Classification | TigerWeb destination |
|---|---|---|
| `SeedRecord.Template.Branch` (enum: `.main`, `.release`, `.pull`) | **(A or B — investigate)** | **Phase 5d action:** read existing `cfo.zig`'s `SeedRecord.Template` definition. If it already has a `Branch` enum with these three variants, map (A). If not or if it has different variants, cp the enum from TB (B). |
| `Fuzzer.weights.get` | **(A or B — investigate)** | **Phase 5d action:** check if our existing `cfo.zig` has per-fuzzer-weight lookup. If yes, map; if no, cp from TB. |
| `task_count_main` / `task_count_pull` / `task_count_release` accumulator pattern | **(B)** | New variables; addition. |
| `tasks.list.items[*].seed_template.branch` field access | **(A or B — investigate)** | Depends on existing `SeedRecord.Template` shape. If absent, cp the field. |
| `tasks.list.items[*].seed_template.commit_timestamp` field access | **(A)** likely | Likely already there for time-based logic. Verify during Phase 5d. |
| `std.time.timestamp()` for `release_soon` calc | (D) | Stdlib |

## Transitive dependencies (recursive enumeration per TB review)

TB review flagged that direct-import enumeration isn't enough — every cp pulls in dependencies that may have their own dependencies. Recursive at least one level deep until each leaf is stdlib or A-classified.

### Via `vsr.Timeout` (cp from `vsr.zig:708`)

| Symbol | Source | Classification | Action |
|---|---|---|---|
| `stdx.PRNG` | TB stdx | (A) | TigerWeb has `src/framework/prng.zig` (per CLAUDE.md, "matches TigerBeetle's stdx.PRNG") |
| `exponential_backoff_with_jitter` | `vsr.zig` (function near `Timeout`) | (B) | Cp into TigerWeb alongside `Timeout`. Boundary cp from `vsr.zig`. |
| `constants.rtt_ticks` | TB `constants.zig:722` | (B with calibration) | Cp the *declaration*. Calibrate value for TigerWeb's poll-interval semantics (TB derives from VSR `rtt_ms`; ours derives from poll cadence). Surface for approval. |
| `constants.rtt_multiple` | TB `constants.zig:728` | (B with calibration) | Cp + calibrate. |
| `constants.backoff_min_ticks` | TB `constants.zig:731` | (B with calibration) | Cp + calibrate. |
| `constants.backoff_max_ticks` | TB `constants.zig:732` | (B with calibration) | Cp + calibrate. |
| `constants.tick_ms` | TB `constants.zig` | (A) | TigerWeb has `tick_ms = 10` already (`src/framework/constants.zig:113`). Map. |
| `constants.rtt_max_ticks` | TB `constants.zig` | (B with calibration) | Cp + calibrate. |
| `fatal` (used by `MultiversionOS` panic paths) | `vsr.zig` | (B) | Small helper; cp. |

### Via `checksum` re-export (`vsr/checksum.zig`)

| Symbol | Classification | Notes |
|---|---|---|
| `checksum` module | (A) | TigerWeb has `src/framework/checksum.zig` — already TB-ported per CLAUDE.md ("matches TB's vsr/checksum.zig"). Re-export at `tiger_web.checksum` for parity. |

### Via `IO` (`io.zig`)

| Symbol | Classification | Notes |
|---|---|---|
| `IO` | (A) | TigerWeb has `src/framework/io.zig`. Map. |

### Via `MultiversionOS` (the bundling machinery — Phase 2 cp scope)

`MultiversionOS` itself uses `Timeout` (covered above), `IO` (A), and various `os`/`posix` syscalls (D — stdlib). The recursive walk should continue during Phase 1 cp itself; each newly-surfaced dependency is recorded here and flagged for approval if it's not (A) or (D).

### Via `Shell` (`shell.zig`) — used by `changelog.zig` and `release.zig`

TigerWeb already has `src/shell.zig` (confirmed via inventory). Recursive check: TigerWeb's `shell.zig` is a TB port already — its API surface (per CLAUDE.md: "exec, exec_stdout, spawn_server_read_port") covers what TB's `release.zig` calls. Map (A); no transitive cp needed.

## Imports in build-option insertions (Phase 6)

| TB symbol | Classification | TigerWeb destination |
|---|---|---|
| `b.option`, `b.addOptions` (build.zig) | (D) | Build system — already used in TigerWeb's `build.zig` |
| `vsr.ReleaseTriple.parse` (config.zig:271-295) | (B → A after Phase 1) | `tiger_web.ReleaseTriple` (after Phase 1 adds the export) |
| `vsr.Release.from` (config.zig) | (B → A after Phase 1) | `tiger_web.Release.from` |
| `constants.config.process.release` (main.zig usage) | (B) | New — Phase 6 inserts the comptime parse into `src/framework/constants.zig` and exposes via `constants.config.process.release` |

## What `tiger_web.zig` (the hub) must export after Phase 1

Mirroring `vsr.zig`'s public-export pattern. After Phase 1+2 land, `src/tiger_web.zig` must add:

```zig
// New exports added by Phase 1+2:
pub const Release = @import("framework/release.zig").Release;
pub const ReleaseTriple = @import("framework/release.zig").ReleaseTriple;
pub const Multiversion = @import("framework/multiversion.zig").Multiversion;
pub const ReleaseList = @import("framework/multiversion.zig").ReleaseList;
pub const checksum = @import("framework/checksum.zig"); // already exists; re-export here for vsr-shape parity
```

The `checksum` re-export is a TigerWeb adjustment — TB has `pub const checksum = @import("vsr/checksum.zig");` inside `multiversion.zig` itself; we put the re-export at the hub for cleaner consumer ergonomics (`tiger_web.checksum` rather than `framework/checksum.zig`).

## Surfacing summary (TB-corrected)

Per TB review: framing as "cp OR trim with replacement" is the divergence pattern. **Default = cp the dependency.** "Map to existing TigerWeb" is only correct when there's a real semantic analog (verified by reading both sides), not a "looks similar" substitution.

The two phase-action items:

1. **Phase 1 — `vsr.Timeout` cp scope:** cp `Timeout` + `exponential_backoff_with_jitter` + the 4 backoff constants from TB's `vsr.zig` + `constants.zig`. **Calibration permission gate per constant** (rtt_ms semantics differ between VSR replica-coordination and TigerWeb poll-interval); each constant value surfaced for approval.
2. **Phase 5d — CFO existing-state investigation:** read existing `cfo.zig` first; for each `SeedRecord.Template.Branch` / `Fuzzer.weights` reference, decide map-to-existing (A) or cp-from-TB (B) based on whether the existing TigerWeb type has matching semantics, not just matching name. Approval per decision.

These aren't "decisions" in the sense of weighing alternatives — they're permission gates around mechanical actions whose default is cp.

## Done when

- ✅ Every cross-module TB import in Phase 1-7 sources enumerated
- ✅ Each classified (A/B/C/D)
- ✅ Permission-gate decisions surfaced (`Timeout`, CFO `Branch`/`Fuzzer.weights`)
- ✅ Required additions to `src/tiger_web.zig` enumerated
