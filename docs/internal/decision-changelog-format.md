# Decision: CHANGELOG.md Format and Release Cadence

Mirrors TigerBeetle's CHANGELOG.md format and release-engineering discipline. Locked 2026-05-06 as part of Roadmap v1 Phase 1 (`docs/plans/release.md`).

## Format

`CHANGELOG.md` lives at the repo root. Each release is a top-level section. New entries land under an unreleased heading until the release manager runs `zig build scripts -- changelog` to bump and prepare the next version.

```markdown
# Changelog

Breaking-change tracking: see GitHub issues labeled `breaking-change`.

## TigerWeb 0.1.1

Released: 2026-05-13

### Safety And Performance
- [#1234](https://github.com/.../pull/1234)

  One-paragraph description of what changed and why it matters.

### Features
- [#1235](https://github.com/.../pull/1235)

  Description.

### Internals
- [#1236](https://github.com/.../pull/1236)

  Description.

### TigerTracks 🎧
- [Song Title](https://www.youtube.com/watch?v=...)

## TigerWeb 0.1.0

Released: 2026-05-06

[earlier entries...]
```

## Categories

| Category | Use for |
|---|---|
| `Safety And Performance` | Correctness fixes, perf improvements that affect users |
| `Features` | User-visible new capabilities |
| `Internals` | Refactors, build, docs, infra — not user-visible |
| `TigerTracks 🎧` | One inaugural song per release (TB convention; mirrored verbatim) |

**Conditional inclusion.** A category section appears only if it has entries. Empty categories are omitted. Mirrors TB's actual behavior (e.g. TigerBeetle 0.16.74 omitted Features).

## Per-PR discipline

Every PR that changes handler/codegen/schema/framework code adds an entry under the unreleased heading. The entry:
- Is a single bullet linking to the PR.
- Has a 1-3 sentence description focused on **why** (per CLAUDE.md tone-and-style).
- Is categorized by the PR author into one of the three content categories.

**Enforcement.** TB's discipline relies on:
1. The release manager's review on Monday — the changelog scaffold (auto-emitted by `changelog.zig`) lists every merge as a placeholder bullet; missing descriptions are visually obvious.
2. The 128-merge `@panic("suspiciously many PRs merged")` safety net inside `changelog.zig`.

We adopt the same discipline. **No tidy rule, no separate merge-coverage check** — TB doesn't have one and the scaffold + human review covers the case.

## Release cadence

**Weekly, Mondays.** The release manager runs:

```sh
zig build scripts -- changelog   # generates next entry, bumps patch
# review + edit the generated entry, fill in TigerTracks song
zig build scripts -- release     # builds binary + publishes adapter packages + tags
```

**Exception:** if there are no merges since the last release, skip the week.

The cadence is mechanical, matching TB's pattern (e.g. TB 0.16.73 → 0.16.74 = 7 days apart).

## Release identity

| Form | Where used | Example |
|---|---|---|
| `TigerWeb` (CamelCase) | Display, prose, CHANGELOG headings, log scopes, module names | `## TigerWeb 0.1.0` |
| `tigerweb` (lowercase, no separator) | Tag prefix, npm/crates package names, build-options module | `tigerweb-{sha}`, `tigerweb_options` |
| `tiger-web` (kebab-case) | Binary CLI name only | `./tiger-web start` |

Mirrors TB's `TigerBeetle` / `tigerbeetle` / `tigerbeetle` triplet.

## Tags

Each release pushes two refs:
- `v{tag}` — the version tag (`v0.1.0`, `v0.1.1`, …).
- `tigerweb-{sha}` — sha-named ref for traceability.

Per `tigerbeetle/src/scripts/release.zig:824-825`. The version tag is the user-facing reference; the sha-tag is for archaeology.

## Branch model

**Two-branch (TB-shape):**
- `main` — development. Every PR lands here.
- `release` — released code. Updated by `release.zig` via `git push origin {sha}:release` as part of cutting.

`changelog.zig` computes "merges since last release" via `origin/release..origin/main`. `release.yml` and `release_validate.yml` workflows check out `ref: release`.

## See also

- `docs/plans/release.md` — Phase 1 implementation plan
- `docs/plans/roadmap_v1.md` — overall foundation sequence
- `tigerbeetle/CHANGELOG.md` — format reference
- `tigerbeetle/docs/internals/releases.md` — TB's release manager flow
