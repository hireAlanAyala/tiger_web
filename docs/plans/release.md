# Plan: Release Engineering — Phase 1 of Roadmap v1

**Status:** active. Created 2026-05-06. Decisions locked 2026-05-06.
**Roadmap:** `docs/plans/roadmap_v1.md` Phase 1 of 4.
**Goal:** every binary has a versioned, ordered, human-meaningful identity, derivable from `CHANGELOG.md` and stamped at build time. The `Release` type and discipline established here are the substrate for Phase 2 (input log) and Phase 3 (replay determinism).

**Approach:** **match TB exactly.** The `Release`, `Multiversion`, `ReleaseList`, `ReleaseTriple`, `ChangelogIterator`, `-Dconfig-release` build-option pattern, comptime release parsing, `Release.minimum`-for-dev-builds discipline, and weekly-Monday cadence are all ports from TB with named trims. Where I had previously sketched TigerWeb-specific glue (build-time content-hash gate, `release.lock` file, `release.generated.zig`), I removed all of it after verifying TB's actual code: TB has none of those mechanisms because the `-Dconfig-release` build option + `Release.minimum = .{0, 0, 1}` default + production-runs-released-binaries discipline delivers the same properties structurally. Matching TB exactly is simpler and structurally correct.

## Cp-discipline (load-bearing rule)

**Every mechanism in this plan must be `cp`'d from TB in its entirety, then trimmed down in a separate step. Never rewrite from memory. Never trim during the cp.**

The discipline has two stages:

**Stage 1 — `cp` the whole mechanism verbatim.** One git commit per TB file (or per coherent feature, see threshold rule below), with the content matching TB byte-for-byte (modulo the project-name substitution `TigerBeetle` → `TigerWeb` and equivalent renames). Do not delete anything. Do not "trim while copying." If a section of the cp'd file references TB-internal types or modules we don't have yet, keep the reference and stub the dependency minimally — but do NOT remove the reference itself. The cp commit must produce a file (or feature insertion) that, while perhaps not yet usable, is structurally identical to TB's.

**The 50% threshold — when to cp a whole file vs stop at the feature boundary:**

- **≥50% kept → cp the entire TB file.** TB's file is the substrate. Cp it whole, then trim what doesn't fit. This is the default; it preserves TB's invariants, comments, and helper functions even when we'd otherwise miss them.
- **<50% kept → stop at the feature boundary.** When the feature we want is a small section of a much larger TB file (e.g., CFO branch split inside `cfo.zig`, or build-option declarations inside `build.zig`), cp the coherent feature plus its in-file dependencies (helper functions, constants, types it references). Don't drag the rest of TB's file into ours. Document the boundary explicitly in the cp commit message: "cp from `tigerbeetle/<file>:<lines>` (feature: <name>); dependencies: <list>."

The threshold is "would we keep ≥50% of TB's file content?" not "is the file large?" — a small TB file we'd keep entirely is still whole-file cp; a large TB file we'd keep almost all of is also whole-file cp.

**Why the threshold matters:** below 50%, the trim work to remove TB-irrelevant code becomes the dominant effort, and the trimmed file ends up looking nothing like TB's anyway. The fidelity-to-TB benefit of whole-file cp evaporates. Above 50%, the cp anchors the file structurally to TB's — every later edit is a diff against the verbatim baseline, and TB upstream changes can be surfaced via a re-cp + diff.

**Stage 2 — Trim with named justifications, in a separate commit, with per-deletion permission.** Each deletion is a discrete edit with a comment in the commit message and (where appropriate) inline in the file: `// cp-discipline: deleted <X> (Principled/Flaw fix/Tracked follow-up): <reason>`. The trim commit's diff is reviewable against the verbatim cp commit; a TB engineer reading both should be able to validate every deletion.

**Per-trim permission gate.** During the trim stage, the plan author surfaces each candidate deletion to the user with: (a) what's being deleted (file:line range or symbol), (b) the proposed justification bucket, (c) the named reason. The user approves or rejects before the deletion happens. **No batch trims; one approval per deletion.** This makes every trim decision auditable and prevents momentum-deletions where an early "approve all of these" turns into deletions the user wouldn't have approved individually. The pre-named trim items in the phases below are *candidates*, not commitments — discovered during cp, surfaced for permission, then applied.

**Why two stages, not one:**

- Cp-then-trim-in-one-commit hides which decisions are TB's and which are ours. Reviewers can't distinguish "TB does it this way" from "we changed it during cp."
- Incremental trim during cp risks deleting load-bearing code before understanding the whole mechanism. TB's primitives are tightly coupled; deletions that look safe in isolation often break invariants documented elsewhere in the file.
- Per `feedback_diff_tb_before_extending_tidy` in MEMORY.md: every cp'd file needs a clean baseline to diff against later. The verbatim cp commit IS that baseline.

**TB SHA tracked in `upstream-tb-sha.txt`.** A single-line file at repo root records the TB git SHA we're cp'ing from. Updated whenever any TB file is re-cp'd from a newer TB version. Every cp'd file's header references this SHA. Per **Explicit principle** — don't bury the upstream baseline in commit messages. A future "what changed in TB since we ported?" query is answerable by `git diff <recorded-sha>..HEAD -- <TB-path>`.

**Branching + commits.** Feature branch per phase. Each cp + each approved trim is its own commit (no squash on merge — preserve per-decision history). Merge to `main` with `--no-ff` after review + green CI. Don't accumulate multiple phases on a single branch; merge each phase to main when complete.

**`vsr` namespace mapping.** TB's `multiversion.zig` and friends import a `vsr` module that re-exports cross-module primitives (Release, ReleaseTriple, checksum, etc.). TigerWeb's analog is the `tiger_web` module hub. Mapping rule: `vsr.X` → `tiger_web.X` only for symbols where TigerWeb has an actual equivalent. **Do not invent `tiger_web.X` equivalents for `vsr.X` symbols with no TigerWeb analog** (e.g., `vsr.replica.Replica` — we're not VSR; cp must surface the absence and trim per the per-trim gate). A namespace-mapping table is a Phase 0 deliverable.

**Bucket categories for trim justifications** (per CLAUDE.md "Porting from TigerBeetle"):

- **Principled** — TB's answer doesn't fit our domain (e.g., multi-language client orchestration → we have one Zig binary).
- **Flaw fix** — TB has a known weakness we can cheaply improve.
- **Tracked follow-up** — temporary state with a known end condition.

Deletions without one of these justifications revert to TB's code. Surgical additions get a comment explaining why they're ours and not TB's.

**Files this rule applies to in Phase 1:**

- `tigerbeetle/src/multiversion.zig` → `src/framework/release.zig` + `src/framework/multiversion.zig` (cp whole file first, then split)
- `tigerbeetle/src/scripts/changelog.zig` → `src/scripts/changelog.zig`
- `tigerbeetle/src/scripts/release.zig` → `src/scripts/release.zig`
- `tigerbeetle/src/scripts/cfo.zig` (the branch-split additions only, ~50 lines) → modifications to `src/scripts/cfo.zig`
- `tigerbeetle/src/config.zig` (the comptime-parse block at 271-295) → modifications to `src/framework/constants.zig`
- `tigerbeetle/build.zig` (the option declaration + plumbing) → modifications to `build.zig`
- `tigerbeetle/.github/workflows/release.yml` and `release_validate.yml` → `.github/workflows/`

Each file gets two commits: cp, then trim. If you find yourself typing code that "should match TB," stop and `cp` it instead.

**See also:**
- `docs/plans/roadmap_v1.md` — overall foundation sequence
- TB references (the plan's source of truth — cp from these, do not rewrite):
  - `tigerbeetle/src/multiversion.zig:22-94` — Multiversion interface + single_release impl
  - `tigerbeetle/src/multiversion.zig:121-171` — ReleaseList bounded array
  - `tigerbeetle/src/multiversion.zig:173-243` — Release type
  - `tigerbeetle/src/multiversion.zig:245-267` — ReleaseTriple
  - `tigerbeetle/build.zig:118-122` — `-Dconfig-release` and `-Dconfig-release-client-min` option declarations
  - `tigerbeetle/build.zig:170-171` — sentinel defaults (`"65535.0.0"` for dev builds)
  - `tigerbeetle/build.zig:401-405` — `b.addOptions()` plumbing into the `vsr_options` module
  - `tigerbeetle/src/config.zig:271-295` — comptime parse of the build option into typed `Release`
  - `tigerbeetle/src/tigerbeetle/main.zig:299-305, 331` — startup-time read + log
  - `tigerbeetle/src/scripts/changelog.zig` — generates next changelog entry from git merges
  - `tigerbeetle/src/scripts/release.zig:62-180, 285-286` — orchestrates build + publish; passes `-Dconfig-release={triple}`
  - `tigerbeetle/CHANGELOG.md` — format reference
  - `tigerbeetle/docs/internals/releases.md:68-72` — branch-model documentation (release manager's manual fast-forward step)

---

## What ports verbatim

| TB construct | TB location | TigerWeb destination | Trim? |
|---|---|---|---|
| `Release` (extern struct, u32 value, format/parse/from/triple/less_than/max/testing) | `multiversion.zig:173-243` | `src/framework/release.zig` | None — verbatim |
| `ReleaseTriple` (extern struct, layout-compatible with Release) | `multiversion.zig:245-267` | `src/framework/release.zig` | None — verbatim |
| `Multiversion` interface + vtable | `multiversion.zig:22-94` | `src/framework/multiversion.zig` | Drop VOPR-specific cases; keep vtable shape |
| `single_release` impl | `multiversion.zig:60-94` | `src/framework/multiversion.zig` | None — verbatim |
| `ReleaseList` bounded array | `multiversion.zig:121-171` | `src/framework/multiversion.zig` | None — verbatim |
| `ChangelogIterator` + format helpers | `scripts/changelog.zig` | `src/scripts/changelog.zig` | Keep verbatim including `TigerTracks` section (see Locked Decisions below). |
| Release script orchestration | `scripts/release.zig:62-180` (entry + main flow) | `src/scripts/release.zig` | Trim hard — drop multi-language client builds (~700 lines), keep Zig binary build + git tag + GitHub release |
| `Release.minimum` for development builds | `multiversion.zig:184` | `src/framework/release.zig` | None — verbatim. Substrate for "no `release.lock` needed" structural property. |

**Total verbatim lines: ~250.** Plus ~150 lines of trimmed-but-faithful changelog/release scripts.

---

## How the running binary knows its `Release` (mechanism, verbatim TB)

Verified trace from TB:

1. Engineer runs `zig build scripts -- release` → `src/scripts/release.zig:62-180` reads `CHANGELOG.md`, parses the latest `## TigerBeetle X.Y.Z` heading via `ChangelogIterator`, derives the `release_triple`.
2. The release script invokes `zig build` with the triple as a flag: `-Dconfig-release={release_triple}` (`release.zig:285-286`).
3. `build.zig:118-122` declares the option: `b.option([]const u8, "config-release", ...)`.
4. `build.zig:170-171` provides a sentinel default for non-release builds: `"65535.0.0"` (the development-major reservation per `multiversion.zig:190`).
5. `build.zig:401-405` plumbs the option through `b.addOptions()` into the `vsr_options` build-options module.
6. `src/config.zig:271-295` does a `comptime` parse: `vsr.ReleaseTriple.parse(build_options.release)` → `vsr.Release.from(release)` → embedded as `constants.config.process.release` (a typed scalar, comptime-known).
7. `main.zig:299-305, 331` reads `constants.config.process.release` at startup and logs it.

**Net:** the binary's release is a comptime build-option string, parsed at compile time into a typed `Release`. Not a generated file. Not patched post-build. Not parsed from `CHANGELOG.md` at startup (only the release script reads `CHANGELOG.md`). Local dev builds without the flag get `65535.0.0` (`Release.minimum` neighborhood — the development-major distinguisher).

TigerWeb ports this exact mechanism. No `release.generated.zig`. No alternate path.

## What we add (zero TigerWeb inventions for v0.1.0)

After audit, we drop both the tidy rule AND the previously-proposed release-script merge-coverage check. **TB has neither.** TB's actual discipline for "every PR has a changelog entry" is:

1. `changelog.zig` runs `git log --merges --first-parent` and emits a scaffold listing every merge as a placeholder bullet.
2. The release manager fills in the bullets (categorizing each merge into Safety And Performance / Features / Internals).
3. Visual review of the scaffold is the enforcement — you can see if a bullet is empty.
4. The only programmatic safety net is `else @panic("suspiciously many PRs merged")` after 128 iterations (catches "we forgot to release for ages").

We match this exactly. **No tidy rule. No release-script merge-coverage check.** The scaffold + human review + 128-merge safety net are TB's mechanism. Solo and small-team development uses the same mechanism — the human reviewer is the same person who pressed the button.

**No `release.lock` file. No build-time content-hash gate. No `release.generated.zig` file. No tidy rule. No merge-coverage check.** TB has none of these. The `-Dconfig-release` build option + dev-build sentinel default + production-runs-released-binaries discipline + scaffold-emission discipline deliver every property we need.

The only TigerWeb-specific deliverables are name substitutions (`TigerBeetle` → `TigerWeb`, `tigerbeetle-{sha}` → `tigerweb-{sha}`, etc.) and the cp-trims documented per phase below.

---

## Locked decisions (2026-05-06)

Resolved by matching TB exactly:

| Question | Decision | Source |
|---|---|---|
| TigerTracks 🎧 section in CHANGELOG.md | **Yes — verbatim TB shape:** `### TigerTracks 🎧` with a song-link bullet per release. | TB's `CHANGELOG.md` per-release pattern. |
| Release cadence | **Weekly, Mondays.** Run `zig build scripts -- changelog` then `zig build scripts -- release`. **Exception:** if no merges since last release, skip the week. | TB's mechanical weekly cadence (e.g. 0.16.74 → 0.16.73 = 7 days apart). |
| `release.lock` / build-time hash gate | **Drop entirely.** Use `-Dconfig-release` build option (TB pattern). Default `"65535.0.0"` for dev builds. | TB's `build.zig:118-122, 170-171` and `config.zig:271-295`. |
| Binary-stamping mechanism | **`-Dconfig-release` build option → `b.addOptions()` → `vsr_options` module → comptime parse in `config.zig` → typed `Release` scalar.** No generated file. | Verified trace through TB's `build.zig`, `config.zig`, `main.zig`, `release.zig`. |
| Categories in CHANGELOG.md | **Conditional inclusion.** A category section appears only if it has entries; never empty headers. Available categories: `Safety And Performance`, `Features`, `Internals`, `TigerTracks 🎧`. | TB's actual changelog (e.g. 0.16.74 omitted the Features section). |
| Project name | **`TigerWeb`** (CamelCase, single word, mirrors `TigerBeetle`). Used in CHANGELOG headings (`## TigerWeb 0.1.0`), prose, log scopes, and module names. **Tag prefix and npm/crates package names use lowercase no-separator form `tigerweb`** (e.g. `tigerweb-{sha}` matches TB's `tigerbeetle-{sha}`). The `tiger-web` binary name (with hyphen) stays as-is for CLI ergonomics; that's a runtime concern, not the project's canonical identifier. | Naming convention locked 2026-05-06: `TigerWeb` for display/prose, `tigerweb` for tags/packages/modules, `tiger-web` for binary CLI. |
| Branch model | **Two-branch (TB-shape) at v0.1.0.** `main` for development; `release` updated by `release.zig` pushing `main:release` per release cut. `release.yml` and `release_validate.yml` use `ref: release`. `changelog.zig` uses `origin/release..origin/main` verbatim. | TB-shape from day one. Adoption cost is tiny (one `git push` line in release.zig + cp the workflows verbatim). Reviewer's earlier "moving target with no observers" critique mitigated by automating the push in release.zig (no human discipline required). |
| CFO branch split | **Adopt at v0.1.0.** `cp` from `tigerbeetle/src/scripts/cfo.zig:690, 815-847`. Iterates `[2]SeedRecord.Template.Branch{ .main, .release }`, splits fuzz budget 40/40/20 main/PRs/release with 3× release-branch weekend boost. Devhub tags seed records by branch. | Triggers I previously listed for CFO branch split ("first production user," "14-day drift," "first hotfix") are all imminent enough that deferring is the divergence-then-burn pattern. Adopt now. |
| Multiversion bundling | **Adopt at v0.1.0.** `cp` the full ~1900 lines of binary-format machinery (`parse_elf`, `parse_macho`, `parse_pe`, `MultiversionOS`, embedded-binary handling) from `tigerbeetle/src/multiversion.zig`. With N=1 release, `single_release` is the active code path; bundling machinery is dormant but in place. Activates when v0.2.0 ships and we want to bundle multiple versions in one binary. | Same imminent-trigger problem as the others — every production HTTP server user implicitly needs zero-downtime deploys (each restart drops requests + closes SSE streams). Adopt the foundation now even though the consumer is N≥2 releases away; cost of retrofit later (weeks of cp + integration) far exceeds cost of porting now (~2 weeks). |
| Multi-language adapter publish orchestration | **Adopt at v0.1.0.** Keep TB's full multi-language orchestration in `release.zig`. Adapt the `Language` enum from TB's `{ dotnet, go, java, node, python, rust, zig, docker }` to TigerWeb's `{ node, rust /* + go, ruby, php future */ }`. Per-language publish blocks point at our adapter packages (`packages/ts/` for node; `packages/rust/` when implemented). Lock-step version with framework `Release`. **If `packages/ts/` doesn't match TB's expected structure, change `packages/ts/` to match — not the orchestration.** | TigerWeb has multi-language adapter packages with the same publish-orchestration shape as TB's clients. Earlier "Principled trim" framing was wrong — we DO have multi-language consumers, just a different list. Recycling the orchestration removes a real divergence and gives us TB's lock-step versioning discipline for free. |
| Enforcement of "every PR adds a changelog entry" | **Match TB exactly: scaffold-emission + human review + 128-merge panic.** `changelog.zig` lists every merge as a placeholder bullet; reviewer fills in. Programmatic safety net is `else @panic("suspiciously many PRs merged")` per TB. **No tidy rule. No release-script merge-coverage check** (verified in audit — TB doesn't have one either). | TB's actual discipline per `src/scripts/changelog.zig` and the release manager flow in `docs/internals/releases.md`. |
| Tags created at release time | **`v{tag}` (version tag) AND `tigerweb-{sha}` (sha-named ref).** Both pushed by `release.zig`. | TB pushes both `v{tag}` and `tigerbeetle-{sha}` (`release.zig:824-825`). The sha-tag is for traceability; the version-tag is the release reference. Match exactly. |
| GitHub Actions release workflow | **Port `.github/workflows/release.yml` and `release_validate.yml` from TB.** | TB has both; release.yml triggers publish, release_validate.yml runs validation. Both check out `ref: release` (TB's two-branch model). TigerWeb ports both with `ref: main` until two-branch model adopted. |
| CHANGELOG.md "Subscribe to tracking issue" header | **Skip for v0.1.0.** Add later if/when we have an equivalent tracking-issue convention for breaking-change notifications. | TB's CHANGELOG.md links to tracking issue #2231 for breaking-change subscribers. We don't have an equivalent convention; adding one preemptively is performative. Tracked follow-up. |

---

## Wire-format implication

`Release` is `extern struct { value: u32 }`, layout-compatible with `ReleaseTriple { patch: u8, minor: u8, major: u16 }`. This is the canonical 4-byte stamp that Phase 2 (input log) will write on every entry and Phase 3 (replay) will check on recovery. We commit to this byte layout in Phase 1 so Phase 2 can adopt it without negotiation.

The byte layout is decided by TB; we adopt it verbatim. No discussion.

---

## Phased implementation

### Phase 0 — Pre-flight + executable validation harness

Per CLAUDE.md `feedback_verify_compensating_layers_run`: build the failure detector before the thing it detects. Per `feedback_preflight_consumer_shape_before_porting`: read OUR side first before cp'ing TB's. Phase 0 establishes both: pre-flight inspection of TigerWeb state, plus tests that **run against placeholder fixtures today** and re-point at real code as Phases 1+ land. No aspirational tests.

#### 0a. Pre-flight inventory + setup

- ✅ **Inventory existing TigerWeb files** — landed as `docs/plans/phase-0-inventory.md`. Surfaced one plan correction (`src/constants.zig` → `src/framework/constants.zig`).
- ✅ **Record TB SHA** — `upstream-tb-sha.txt` records `5d934474eac1c0e7bb975b9a3f23dff1b5166c55`.
- ✅ **Build the `vsr` → `tiger_web` namespace mapping table** — landed as `docs/plans/phase-0-namespace-map.md`. Includes recursive transitive-dependency enumeration per TB review. Two surfaced approval gates: `vsr.Timeout` (Phase 2), CFO `Branch`/`Fuzzer.weights` (Phase 5d).
- ✅ **Operational prerequisite checklist** filed as `docs/plans/phase-0-ops-checklist.md`. Status:
  - [ ] npm publish credentials (`NPM_TOKEN` secret) configured in CI — external, target end of Phase 3
  - [ ] `breaking-change` GitHub label created on the repo — external, target end of Phase 3
  - [ ] GitHub Releases write permission for the release workflow — external, target before Phase 5b
  - [x] `docs/internal/decision-package-naming.md` drafted — landed in Phase 0 per TB review (locks `tigerweb-sidecar`)
  - [x] `docs/internal/decision-changelog-format.md` drafted — landed in Phase 0 per TB review

#### 0b. Infrastructure verification

**TB review reshaped this phase** (2026-05-06): the original plan had stubs as test fixtures, which TB review correctly identified as invented mechanism (we'd be writing minimal contracts in our own words and testing against them — exactly the rewriting-from-memory the cp-discipline forbids). Real unit tests for `Release`, `ReleaseTriple`, `changelog.zig` come along with their cp commits in Phase 1 and Phase 4 (TB's tests cp verbatim with the code).

Phase 0b instead verifies that the **infrastructure substrate** for those later tests works. No invented contracts; no stubs.

- ✅ **Build options wired** — `build.zig` has `-Dconfig-release` and `-Dconfig-release-client-min` per `tigerbeetle@5d934474:build.zig:118-122, 170-171, 401-405`. Defaults: `"65535.0.0"` (verbatim) and `"0.0.0"` (calibrated). Inline cp-discipline comments document origin + calibration.
- ✅ **Smoke-verified the option round-trips at build time** — `zig build -Dconfig-release=0.1.0` succeeds; `zig build` (no flag) succeeds with the default.
- ✅ **All four CI gates green on current main as the baseline** — `unit-test`, `test`, `fuzz -- smoke`, `tidy`. Pre-existing line-length breakage at `src/zig_sidecar.zig:263` fixed during baselining (required for change-detection).
- ✅ **Tangential cleanup landed:** `config_verify` build option renamed to `config-verify` (kebab-case per TB convention). Old form `-Dconfig_verify=true` correctly fails; new form `-Dconfig-verify=true` accepted. (Commit `7fe91a2`.)

**✅ Phase 0 complete** (commits `6013ea2` foundation, `7fe91a2` rename). Four pre-flight items filed; build options wired; baseline green.

### Phase 1 — `cp` the entirety of TB's `multiversion.zig`

**One commit, verbatim.** No trimming yet.

- ✅ `cp tigerbeetle/src/multiversion.zig src/framework/multiversion_full.zig` — 2218 lines (TB's 2195 + 18-line cp-discipline header + 5 lines of inline cp-discipline comments).
- ✅ **Project-name substitutions applied** (pre-approved by cp-discipline rule):
  - 4 comment-only refs (`tigerbeetle`/`TigerBeetle` → `tigerweb`/`TigerWeb`)
  - line 651 `multiversion_uuid` — replaced TB's UUID with TigerWeb-identity UUID per `docs/internal/decision-multiversion-format-uuid.md`. New UUID: `5c0e4073-4565-43c0-9d17-67e9c7ae8946`.
- ✅ **Path adjustment applied** (cp-discipline "equivalent rename"): `vsr/checksum.zig` → `checksum.zig` (TigerWeb's checksum is in `framework/`, same dir).
- 🟡 **Imports not yet resolved** — deferred to Phase 2 trim (per cp-discipline two-stage rule). Specifically: `@import("./vsr.zig").Timeout` will resolve via boundary-cp from `vsr.zig:708` + 4 backoff constants from `constants.zig` + `exponential_backoff_with_jitter` helper. Each surfaced for permission gate.
- ✅ **Commit landed** as `4a6464c`: `release: cp tigerbeetle/src/multiversion.zig verbatim (Phase 1)`.

**✅ Phase 1 complete.** File byte-equivalent to TB modulo the documented substitutions and the path rename. File deliberately not yet wired into build targets; Phase 2 wires it.

### Phase 2 — Wire + fix imports via permission gates

**Reframed 2026-05-06 per TB review.** Earlier plan called for splitting `multiversion_full.zig` into `release.zig` + `multiversion.zig`. **TB doesn't split** — their `src/multiversion.zig` is one file with Release + ReleaseTriple + Multiversion + bundling all together (their `changelog.zig` and `release.zig` import `Release` directly from `multiversion.zig`). The split was a TigerWeb-original structural divergence rationalized by "easier reasoning" — exactly the pattern `feedback_imminent_triggers_are_rationalization` warns about. **Match TB's file structure.**

**Sub-phase 2a — Mechanical (no permission gates):**
- 🔴 Rename `src/framework/multiversion_full.zig` → `src/framework/multiversion.zig`. Drop the temporary `_full` suffix; cp baseline is anchored in commit `4a6464c`.
- 🔴 Wire into build targets — add to the unit-test modules array in `build.zig` (per existing pattern at line ~402), wire into sim infrastructure if applicable.
- 🔴 Update `src/tiger_web.zig` to re-export `Release`, `ReleaseTriple`, `Multiversion`, `ReleaseList`, `MultiversionOS`, `checksum` (matches TB's `vsr.zig` re-export pattern).

**Sub-phase 2b — Compiler-driven discovery:**
- 🔴 `zig build` to surface every missing import / type / constant / helper. The Phase 0 namespace map (`docs/plans/phase-0-namespace-map.md`) is the answer key; each compile error gets resolved per the map's classification.

**Sub-phase 2c — Resolution per error type, with permission gates:**

For each compile error, the resolution is one of:

| Error type | Resolution | Gate? |
|---|---|---|
| Path-rename (e.g., import path differs but symbol exists in TigerWeb) | Apply directly | No (pre-approved as "equivalent rename") |
| Symbol exists in `tiger_web` hub or `stdx` | Map import | No |
| Missing TB-internal type (e.g., `vsr.Timeout`) | Boundary cp from TB source + transitive deps | **Yes** — surface each as candidate cp; each transitive dep is its own gate |
| Missing TB-internal constant (e.g., `constants.multiversion_binary_size_max`) | Boundary cp + value calibration | **Yes** — cp the declaration; calibrate value per TigerWeb context |
| Trim candidate (e.g., VOPR vtable case, cluster-specific code path) | Delete with named justification | **Yes** — per-trim permission |
| Verbatim-preserve (extern structs, public methods, `development_major`, `Release.minimum/zero`, binary-format parsers) | No action | N/A |

**Known surfaced gates** (per Phase 0 namespace map):

1. **`vsr.Timeout` from `vsr.zig:708`** + transitive deps:
   - `exponential_backoff_with_jitter` helper
   - 4 backoff constants from `constants.zig`: `rtt_ticks`, `rtt_multiple`, `backoff_min_ticks`, `backoff_max_ticks` (each with calibration — TB values are VSR replica-coordination tuned; ours are HTTP-poll tuned)
   - `rtt_max_ticks`
   - `fatal` helper if `MultiversionOS` panic paths use it

2. **Missing TB-internal constants** referenced by the cp'd file:
   - `constants.multiversion_binary_size_max`
   - `constants.multiversion_binary_platform_size_max`
   - `constants.multiversion_poll_interval_ms`
   - `constants.vsr_releases_max`
   - `constants.config` struct (cluster + process subfields)

3. **Candidate trims** (each surfaced individually for permission):
   - VOPR-specific Multiversion vtable cases
   - Cluster-replica-specific code paths

**Sub-phase 2d — Verification:**
- 🔴 `zig build unit-test` runs the ported `Release` + `Multiversion` tests; they pass.
- 🔴 `multiversion.zig` header comment documents TB origin + every approved deletion's justification.
- 🔴 All four CI gates green.

**Done when:** `multiversion.zig` compiles + tests pass; cp-discipline header documents every approved-and-applied deletion + every cp transitive dep; binary-format parsers compile (even if `single_release` is the only path exercised today); tiger_web.zig re-exports the public API per TB's `vsr.zig` pattern.

### Phase 3 — Initialize `CHANGELOG.md`

**Reframed 2026-05-06 per TB review.** Earlier draft pre-populated `## TigerWeb 0.1.0` with `Released: 2026-05-06`. **Wrong-shape per TB.** TB's pattern (per `tigerbeetle/src/scripts/changelog.zig:71-80`): on first run with no prior release, the heading is `## TigerBeetle (unreleased)`. The `Released:` date is filled by `release.zig` at actual cut time, not at file-initialization time. Phase 7 promotes the unreleased heading to a versioned one with the cut date. **Phase 3 just initializes the file shape.**

- 🔴 Create `CHANGELOG.md` at repo root with TB-shape format. Follow `tigerbeetle/CHANGELOG.md` exactly.
- 🔴 **Top-of-file header (one line):** `Breaking-change tracking: see GitHub issues labeled \`breaking-change\`.` — establishes the contract that breaking changes will be communicated, without requiring a tracking-issue infrastructure first.
- 🔴 First entry: `## TigerWeb (unreleased)` heading. **No `Released:` date** — Phase 7's release-script fills that at actual cut time per TB's pattern.
- 🔴 Body of the unreleased entry: an `### Internals` section listing the foundation work landed in Phases 0-2 (commits `5c600e4`, `6013ea2`, `7fe91a2`, `4a6464c`, `e1328a1`, `5ca0cb1`). Each as a bullet with the commit SHA + 1-2 sentence description, per TB's per-PR-bullet pattern.
- 🔴 `### TigerTracks 🎧` section with placeholder bullet `- TODO: pick song before release cut` — operator fills before Phase 7 cuts.
- 🔴 Categories (TB-shape, conditional inclusion): `Safety And Performance`, `Features`, `Internals`, `TigerTracks 🎧`. A category section appears only if it has entries; never empty headers. For v0.1.0 inaugural entry, only `Internals` and `TigerTracks 🎧` apply.
- ✅ **Format + discipline documented** in `docs/internal/decision-changelog-format.md` (landed in Phase 0 per TB review).

**Done when:** `CHANGELOG.md` exists, parses cleanly with the ported `ChangelogIterator` (Phase 4), top heading is `## TigerWeb (unreleased)` per TB's first-run pattern, breaking-change-tracking header in place, body lists foundation work in `### Internals`, `### TigerTracks 🎧` placeholder for operator. GitHub label `breaking-change` (operator-task; tracked in Phase 0 ops checklist).

### Phase 4 — Port `changelog.zig` (cp commit, then trim commit)

**Two commits per the cp-discipline rule.**

Commit 1 — verbatim cp:
- 🔴 `cp tigerbeetle/src/scripts/changelog.zig src/scripts/changelog.zig` — byte-identical except project-name substitutions in heading-writes.
- 🔴 Commit message: `release: cp tigerbeetle/src/scripts/changelog.zig verbatim`.

Commit 2 — trim with named justifications:
- 🔴 Adjust project name from `TigerBeetle` to `TigerWeb` everywhere it appears.
- 🔴 **Keep TigerTracks verbatim** — locked decision.
- 🔴 **Keep `origin/release..origin/main` git command verbatim** — two-branch model is now adopted at v0.1.0.
- 🔴 Wire into `zig build scripts -- changelog`.

**Done when:** `zig build scripts -- changelog` reads existing `CHANGELOG.md`, computes merges via `origin/release..origin/main`, writes a new entry with patch+1 bumped, leaves a TigerTracks placeholder, and the new file parses cleanly.

### Phase 5 — Port `release.zig` + GitHub Actions workflows (cp then trim per file)

**Three files, each with cp commit then trim commit.**

#### 5a. `release.zig`

Commit 1 — verbatim cp:
- 🔴 `cp tigerbeetle/src/scripts/release.zig src/scripts/release.zig` — byte-identical except project-name substitutions.

Commit 2 — trim with named justifications, **per-trim permission gate**:

**Adaptations** (data-only, no deletions — apply directly without per-trim approval):
- 🔴 Adapt the `Language` enum's *list* from TB's `{ dotnet, go, java, node, python, rust, zig, docker }` to TigerWeb's `{ node, rust }` for v0.1.0. Keep the enum-slot machinery so adding `{ go, ruby, php }` later is one-line.
- 🔴 Adapt per-language publish blocks for languages we have:
  - `node`: `cd packages/ts && npm version {release} && npm publish`
  - `rust`: stub `@panic("rust adapter not yet implemented")`

**Candidate trims** (surface each individually for user approval):
- 🔴 Drop language-publish blocks for languages we lack adapters in (dotnet, java, python, others discovered during cp). Each block surfaced individually with file:line range + Principled justification ("no adapter package for this language exists in TigerWeb").
- 🔴 If `packages/ts/`'s structure doesn't match TB's release-orchestration expectations, the *change to `packages/ts/`* is itself surfaced as a permission-required edit. Each modification (package.json key change, script rename, directory move) is its own approval. No blanket "adapt packages/ts/ as needed" license — every concrete change goes through the gate.
- 🔴 Other discoveries during cp review: each surfaced for approval before applying.

**Preserve verbatim** (no trim approval needed):
- Multiversion-bundle building (adopted at v0.1.0)
- `git push origin {release_sha}:release` line
- `ChangelogIterator` reads, `release_triple` extraction, `-Dconfig-release={release_triple}` build invocation
- Both tag pushes (`v{tag}` + `tigerweb-{sha}`), GitHub release upload
- `--no-changelog` flag, `--devhub` flag, `release_triple_client_min`

**Required:**
- 🔴 Header comment documents which TB lines came from where, the language-list adaptation, and every approved `packages/ts/` change.
- 🔴 Wire into `zig build scripts -- release`.

#### 5b. `.github/workflows/release.yml`

Commit 1 — verbatim cp:
- 🔴 `cp tigerbeetle/.github/workflows/release.yml .github/workflows/release.yml` — byte-identical except project-name substitutions.

Commit 2 — trim with named justifications, **per-trim permission gate**:
- 🔴 **Keep `ref: release`** — two-branch model adopted at v0.1.0. (No trim, no approval needed.)
- 🔴 **Candidate trims** (surface each job individually for user approval): multi-language client publish jobs that target languages we lack adapters for. Each job's YAML block surfaced with file:line range + Principled justification.

#### 5c. `.github/workflows/release_validate.yml`

Same two-commit pattern as 5b. Keep `ref: release`. Drop multi-language validation jobs.

**Done when:** `zig build scripts -- release` cuts the version from `CHANGELOG.md`, invokes `zig build -Dconfig-release={triple}`, produces a binary logging `release={triple}` at startup, tags as both `v{triple}` and `tigerweb-{sha}`, pushes the release branch via `git push origin {release_sha}:release`, uploads to GitHub Releases. Both workflows trigger on tag push and check out `ref: release`.

### Phase 5d — CFO branch split

Adopted at v0.1.0 per locked decisions. **Sub-50% cp** (we'd keep ~5% of TB's `cfo.zig`); per cp-discipline threshold, stop at the feature boundary.

Commit 1 — verbatim cp of the branch-split feature with dependencies:
- 🔴 `cp` the branch-iteration loop from `tigerbeetle/src/scripts/cfo.zig:690` (the `for ([2]SeedRecord.Template.Branch{ .main, .release }) |branch|` block) into our `src/scripts/cfo.zig`.
- 🔴 `cp` the budget-split logic from `tigerbeetle/src/scripts/cfo.zig:815-847` (`weight_main`, `weight_pull`, `weight_release` + `release_soon` 3× weekend boost + per-task weight assignment).
- 🔴 **Identify in-file dependencies during cp** and surface each for approval before applying:
  - `SeedRecord.Template.Branch` enum — does TigerWeb's `cfo.zig` already have a `Branch` enum, or do we need to cp this from TB? Surface the diff.
  - `Fuzzer.weights.get` helper — does TigerWeb's existing `cfo.zig` have an equivalent fuzzer-weight lookup? Surface the diff.
  - `task_count_main` / `task_count_pull` / `task_count_release` accumulator pattern — does TigerWeb's existing task model fit, or does this require structural changes? Surface for approval.
- 🔴 Commit message: `release: cp tigerbeetle/src/scripts/cfo.zig:690+815-847 (feature: branch split); dependencies: <list approved by user>`.

Commit 2 — adapt (no trims; this commit is additive):
- 🔴 **Keep all weights verbatim:** `weight_main = 1_000_000`, `weight_pull = 1_000_000`, `weight_release = 500_000 * (if (release_soon) 3 else 1)`. Dimensionless ratios; nothing to adjust.
- 🔴 Update `src/scripts/devhub.zig` to tag seed records by branch (per-branch trends in devhubdb). This is an addition to existing devhub code; per-line additions surfaced for approval if they touch existing logic, but adding new fields/branch-aware code paths flows naturally.

**Done when:** CFO iterates both branches; budget split active; devhub displays per-branch fuzz trends; `release_soon` weekend boost activates the Friday before Monday's release cut.

### Phase 6 — `-Dconfig-release` build option + comptime parse

**Sub-50% cp** (we'd keep <5% of TB's `build.zig` / `config.zig` / `main.zig`); per cp-discipline threshold, stop at the feature boundary. Each insertion is a verbatim `cp` of the relevant TB line range with in-file dependencies surfaced for approval. Inline comment on each insertion: `// cp-discipline: from tigerbeetle/<file>:<lines>`.

**In-file dependencies to identify during cp** (each surfaced for approval before applying):
- TB's `build.zig` references types and helpers (`b.option`, `b.addOptions`, struct field names) — these are stdlib/build-system, not TB-original. No additional cp needed.
- TB's `config.zig:271-295` references `vsr.ReleaseTriple.parse` and `vsr.Release.from` — Phase 1 cp's these as part of `multiversion.zig`; the comptime-parse insertion depends on Phase 1 landing first.
- TB's `main.zig:299-305, 331` references `constants.config.process.release` — depends on Phase 6's `config.zig` insertion landing first.

- 🔴 `cp` the option declaration from TB's `build.zig:118-122` into our `build.zig`:
  ```zig
  .config_release = b.option([]const u8, "config-release", "Release triple."),
  ```
- 🔴 `cp` the sentinel default from TB's `build.zig:170-171`:
  ```zig
  .config_release = build_options.config_release orelse "65535.0.0",
  ```
- 🔴 `cp` the `b.addOptions()` plumbing from TB's `build.zig:401-405` to expose the option as a `tigerweb_options` module.
- 🔴 `cp` the comptime parse from TB's `src/config.zig:271-295` into `src/framework/constants.zig`:
  ```zig
  const release = vsr.ReleaseTriple.parse(build_options.release) catch {
      @compileError("invalid release version");
  };
  base.process.release = vsr.Release.from(release);
  ```
- 🔴 `cp` the startup log from TB's `main.zig:299-305, 331` into `src/main.zig`. Adjust scope name (`.main` not `.replica`) — **Principled** (different scope hierarchy).

**Done when:** `zig build` defaults to `release=65535.0.0`; `zig build -Dconfig-release=0.1.0` produces a binary that logs `release=0.1.0` at startup.

### Phase 7 — First release cut

**Operational prerequisite verification** (these were filed in Phase 0 and targeted to land by end of Phase 3 — Phase 7 verifies they are in fact complete):

- 🔴 Confirm npm publish credentials configured in CI (`NPM_TOKEN` secret).
- 🔴 Confirm GitHub Releases write permission for the release workflow.
- 🔴 Confirm `decision-package-naming.md` exists and locks the npm package name + crates.io name.
- 🔴 Confirm `decision-changelog-format.md` exists.
- 🔴 Confirm `breaking-change` GitHub label exists.
- 🔴 Confirm `upstream-tb-sha.txt` is current (matches the TB version we last cp'd from).
- 🔴 Confirm any `packages/ts/` modifications from Phase 5a are merged.

If any of these are missing at Phase 7, that's a Phase 0/3 escape — investigate why the earlier phase didn't catch it, fix root cause, then proceed.

**Cut steps:**

- 🔴 Cut `TigerWeb 0.1.0` as the first real release using `zig build scripts -- release` on a Monday (per cadence decision). Pick inaugural TigerTracks song before cutting.
- 🔴 Confirm both tags (`v0.1.0` and `tigerweb-{sha}`) push to GitHub.
- 🔴 Confirm `release` branch fast-forwarded to the release commit via `release.zig`'s `git push origin {sha}:release`.
- 🔴 Confirm release.yml workflow triggers and publishes the binary to GitHub Releases.
- 🔴 Confirm `packages/ts/` published to npm at `<package-name>@0.1.0` (lock-step with framework version).
- 🔴 Confirm release_validate.yml runs against `ref: release`.
- 🔴 Verify devhub picks up the version stamp + branch tag (per-branch trends).
- 🔴 Verify CFO begins fuzzing both `main` and `release` branches per the budget split.
- 🔴 Run all four CI gates (`unit-test`, `test`, `fuzz -- smoke`, `ci -- smoke`) per `feedback_run_all_four_gates`.

**Done when:** four gates green; both tags on GitHub; `release` branch updated; release.yml succeeded; npm package published; release_validate.yml green; devhub displays the version with branch-tagged trends; CFO actively fuzzing both branches; CHANGELOG.md has its first TigerTracks entry.

---

## Bounds & comptime asserts

- `comptime assert(@sizeOf(Release) == 4);`
- `comptime assert(stdx.no_padding(Release));`
- `comptime assert(@sizeOf(ReleaseTriple) == @sizeOf(Release));`
- `comptime assert(@alignOf(Release) == @alignOf(ReleaseTriple));`
- `comptime assert(release.value != Release.zero.value);` — the build's `Release` is non-zero (zero is reserved per TB convention).

These are TB's own assertions, ported verbatim from `multiversion.zig:176-180`.

---

## Risks

| Risk | Likelihood | Mitigation |
|---|---|---|
| TB's `multiversion.zig` doesn't trim cleanly (cross-references into deferred code) | Medium | cp first; trim only by named justification. If a reference into deferred code surfaces, document it as a "deferred dependency" marker and stub minimally. |
| Multi-language client orchestration in TB's `release.zig` is more entangled than expected | Low | Trim is mechanical; the entanglement TB has is for go/java/rust/etc. publish targets which we lack entirely. The Zig path is self-contained. |
| Tidy rule's docs-only-exemption heuristic produces false positives | Low | Phase 0 fixtures exercise this; tune in Phase 7 against historical PRs. Acceptable failure mode is "user has to add a tiny changelog entry" — not destructive. |
| `<last-tag>..origin/main` git command misses merges before the first tag | Low | Bootstrap-only: until 0.1.0 is cut, `changelog.zig` has nothing to diff against. Document inline; first run uses `--no-changelog` flag (TB precedent) to skip the diff. |
| Drift between TB's `multiversion.zig`/`changelog.zig`/`release.zig` and our cp'd versions | Medium | Per `feedback_diff_tb_before_extending_tidy` in MEMORY.md: before extending any cp'd file, diff against current TB to catch upstream changes. Apply this discipline whenever Phase 1-5 code is touched. |

---

## Effort estimate

- Phase 0 (pre-flight inventory + namespace map + TB SHA + ops checklist + executable validation harness): ~1-1.5 days (was half-day; pre-flight + fixtures take real time but de-risk every later phase)
- Phase 1 (cp `multiversion.zig` verbatim): ~half day (mostly resolving imports + stubs)
- Phase 2 (split + trim `multiversion.zig`, **keeping bundling**): ~1.5-2.5 weeks (the bundling machinery is ~1900 lines; integration with TigerWeb's IO/constants takes real work)
- Phase 3 (`CHANGELOG.md` initialization): ~quarter day
- Phase 4 (`changelog.zig` cp + trim): ~half day
- Phase 5a (`release.zig` cp + trim): ~1 day
- Phase 5b/c (workflows cp + trim): ~half day
- Phase 5d (CFO branch split): ~1-2 days (cp from cfo.zig + devhub seed-tagging)
- Phase 6 (build-option insertions): ~half day
- Phase 7 (first release cut): ~half day

**Total: 3-4 weeks. With effort inflation (`feedback_tb_port_effort_inflation`): 3.5-5 weeks.**

(Up from the prior 2.5-3.5 weeks because Phase 0 now does real pre-flight work — TigerWeb file inventory, `vsr` → `tiger_web` namespace mapping, ops prereqs filed, `upstream-tb-sha.txt` recorded, and validation harness runs against placeholder fixtures rather than waiting on Phase 1+. The Phase 0 cost compounds positively: every later phase has a known baseline to integrate against, no mid-execution discovery surprises.)

---

## Done when

- `Release` + `ReleaseTriple` cp'd from TB and tested.
- `Multiversion` interface cp'd with `single_release` impl; bundling deferred with named-justification comment in the file.
- `CHANGELOG.md` exists, parses, format documented in `docs/internal/decision-changelog-format.md`. Includes inaugural TigerTracks entry.
- `-Dconfig-release` build option implemented per TB's `build.zig:118-122, 170-171, 401-405`; comptime parse implemented per TB's `config.zig:271-295`; startup log implemented per TB's `main.zig:299-305, 331`.
- `zig build` defaults to `release=65535.0.0`. `zig build -Dconfig-release=X.Y.Z` produces a binary that logs `release=X.Y.Z` at startup.
- `zig build scripts -- changelog` and `zig build scripts -- release` work end-to-end.
- `changelog.zig` emits a placeholder bullet for every merge since last tag (scaffold-emission discipline matches TB exactly; no merge-coverage check, no tidy rule). 128-merge `@panic` safety net per TB.
- `.github/workflows/release.yml` and `release_validate.yml` ported from TB; trigger on tag push.
- `CHANGELOG.md` has top-of-file `Breaking-change tracking: see GitHub issues labeled \`breaking-change\`.` header; the `breaking-change` GitHub label exists.
- `TigerWeb 0.1.0` cut as the first release on a Monday (per cadence decision); both tags (`v0.1.0` + `tigerweb-{sha}`) on GitHub; devhub displays the version.
- All four CI gates green.
- Every cp'd file has a header documenting which TB file it came from, what was deleted, and the named justification for each deletion.
- This plan file deleted (per `docs/plans/` lifecycle).

After this entire release plan (Phases 0-7) lands, **Roadmap v1 Phase 2** (input log; `docs/plans/input-log.md`) starts.

---

## Update log

- **2026-05-06 (Phase 0a)** — pre-flight landed: `phase-0-inventory.md`, `phase-0-namespace-map.md`, `phase-0-ops-checklist.md`, `upstream-tb-sha.txt` (TB SHA `5d934474eac1c0e7bb975b9a3f23dff1b5166c55`). Two decision docs drafted early per TB review: `decision-changelog-format.md`, `decision-package-naming.md`. Plan correction surfaced: `src/constants.zig` → `src/framework/constants.zig` (corrected throughout plan).
- **2026-05-06 (Phase 0b)** — build options wired (`-Dconfig-release`, `-Dconfig-release-client-min`); round-trip verified. Four-gate baseline green (`unit-test`, `test`, `fuzz -- smoke`, `tidy`). Pre-existing line-length breakage at `src/zig_sidecar.zig:263` fixed during baselining. **Tangential cleanup:** `config_verify` build option renamed to `config-verify` matching TB convention (commit `7fe91a2`). Phase 0b reshaped per TB review (dropped invented stub fixtures; `Release`/`ReleaseTriple` tests deferred to Phase 1+ where TB cp brings them).
- **2026-05-06 (Phase 1)** — `tigerbeetle/src/multiversion.zig` cp'd verbatim to `src/framework/multiversion_full.zig`. Project-name substitutions applied. New decision doc landed: `docs/internal/decision-multiversion-format-uuid.md` locks TigerWeb's multiversion-format UUID (`5c0e4073-4565-43c0-9d17-67e9c7ae8946`) per TB review (TB's UUID is an identity claim, not a code primitive — our format gets its own UUID via the same mechanism). `vsr.Timeout` import resolution deferred to Phase 2 trim. Commit `4a6464c`.

## Effort actuals

| Phase | Estimated (with inflation) | Actual |
|---|---|---|
| Phase 0 | ~1-1.5 days | ~1 day |
| Phase 1 | ~half day | ~1 hour (mechanical cp + UUID decision) |
| Phase 2 | ~1.5-2.5 weeks | TBD |
| Phase 3-7 | Per estimates | TBD |
