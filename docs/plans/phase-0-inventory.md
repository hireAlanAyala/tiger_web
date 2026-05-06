# Phase 0 — TigerWeb file inventory

Pre-flight inventory of every file touched by Phase 1-7 of `release.md`. Records
existing-vs-new + integration notes per target. Read-only investigation; no
commits beyond this file.

Recorded 2026-05-06. TB SHA at investigation time: see `upstream-tb-sha.txt`.

## Phase 1 + 2 — multiversion port

| Target | Status | Integration notes |
|---|---|---|
| `src/framework/multiversion_full.zig` | New (Phase 1 cp target; renamed to `multiversion.zig` in Phase 2 per TB-review reframe) | No conflicts; clean cp from `tigerbeetle/src/multiversion.zig`. |
| `src/framework/release.zig` | New (Phase 2 split) | No existing `release.zig` in framework dir. |
| `src/framework/multiversion.zig` | New (Phase 2 split) | No existing file. |
| `src/tiger_web.zig` | **Exists** (14 lines) | Currently re-exports `main` + `scanner`. Phase 1 must add `Release`, `ReleaseTriple`, `Multiversion`, `ReleaseList` to this hub. The `vsr.X` mapping table (Task #3) will key off this. |

## Phase 3 — CHANGELOG.md

| Target | Status | Integration notes |
|---|---|---|
| `CHANGELOG.md` | **New** (no existing file at repo root) | Fresh creation. |
| `docs/internal/decision-changelog-format.md` | New | No existing file. |
| `docs/internal/decision-package-naming.md` | New | No existing file. |

## Phase 4 — changelog.zig

| Target | Status | Integration notes |
|---|---|---|
| `src/scripts/changelog.zig` | **New** (no existing) | Fresh cp from `tigerbeetle/src/scripts/changelog.zig`. |

## Phase 5a — release.zig

| Target | Status | Integration notes |
|---|---|---|
| `src/scripts/release.zig` | **New** (no existing) | Fresh cp from `tigerbeetle/src/scripts/release.zig`. |

## Phase 5b/c — GitHub Actions workflows

| Target | Status | Integration notes |
|---|---|---|
| `.github/workflows/release.yml` | **New** (only `ci.yml` exists today) | Fresh cp. |
| `.github/workflows/release_validate.yml` | **New** | Fresh cp. |

## Phase 5d — CFO branch split

| Target | Status | Integration notes |
|---|---|---|
| `src/scripts/cfo.zig` | **Exists** (71k — sizable file) | **Sub-50% cp per cp-discipline threshold**: cp the branch-split feature (`tigerbeetle/src/scripts/cfo.zig:690, 815-847`) + identified in-file dependencies into our existing `cfo.zig`. Dependency identification is a per-trim-style permission gate — surface each candidate dependency for approval before applying. |

## Phase 5d (continued) — devhub branch tagging

| Target | Status | Integration notes |
|---|---|---|
| `src/scripts/devhub.zig` | **Exists** (30k) | Add per-branch seed tagging. Likely surgical insertion of new fields/branches; per-line additions surfaced for approval if they touch existing logic. |

## Phase 6 — `-Dconfig-release` build option + comptime parse

| Target | Status | Integration notes |
|---|---|---|
| `build.zig` | **Exists** | Already uses the `b.addOptions()` pattern (line 174-189 register `build_options` module). Phase 6 adds `config_release` and `config_release_client_min` as additional options in the same `build_options` module — surgical insertion, follows existing pattern. |
| `src/framework/constants.zig` | **Exists** (9.2k) | **Plan correction:** plan says `src/constants.zig`; actual location is `src/framework/constants.zig`. Phase 6's comptime parse insert goes here. |
| `src/main.zig` | **Exists** | No existing `Release` infrastructure (the two `release` matches are atomic memory ordering, not version). Phase 6 inserts the startup log per TB's `main.zig:299-305, 331`. |

## Phase 7 — first release cut

No new files; verifies Phase 0-6 deliverables.

## Other pre-existing infrastructure worth noting

- `src/tiger_web.zig` is the public module hub (analogous to TB's `vsr.zig`). Will gain `Release`, `ReleaseTriple`, `Multiversion`, `ReleaseList` exports in Phase 1.
- `build.zig`'s `build_options` module already plumbs framework-wide config; `config_release` slots in alongside existing options like `config_verify`.
- `.github/workflows/ci.yml` (7.7k) exists; release workflows are additions, not modifications.

## Plan corrections discovered during inventory

1. **`src/constants.zig` doesn't exist** — actual path is `src/framework/constants.zig`. Plan Phase 6 references should be updated.
2. **`src/scripts/cfo.zig` is 71k** — sizable file; the sub-50% boundary cp will need careful dependency tracking against existing structure.

## Done when

- ✅ Every Phase 1-7 target enumerated with status
- ✅ Integration notes recorded for existing files
- ✅ Plan corrections surfaced for follow-up
