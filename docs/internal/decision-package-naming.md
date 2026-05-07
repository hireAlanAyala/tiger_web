# Decision: Package Naming Convention

Locked 2026-05-06 as part of Roadmap v1 Phase 1 (`docs/plans/release.md`). Mirrors TigerBeetle's `tigerbeetle-{client}` lowercase-no-separator pattern.

## Project identity (recap)

| Form | Where used | Example |
|---|---|---|
| `TigerWeb` (CamelCase) | Display, prose, CHANGELOG headings, log scopes, module names | `## TigerWeb 0.1.0` |
| `tigerweb` (lowercase, no separator) | Tag prefix, npm/crates package names | `tigerweb-{sha}`, `tigerweb-node` |
| `tiger-web` (kebab-case) | Binary CLI name only | `./tiger-web start` |

## Build-options module name

**Locked: `build_options`** (Zig stdlib convention).

TB uses `vsr_options` because their public hub IS named `vsr`. TigerWeb's hub is named `tiger_web` (with underscore, snake_case Zig file naming) and the build-options module follows the generic Zig convention `build_options` to match the 47+ existing import sites in TigerWeb's source. Renaming would touch every site for purely cosmetic alignment. The doc decision is to keep the existing convention and acknowledge it explicitly.

## npm package — TypeScript adapter

**Locked: `tigerweb-node`** (unscoped).

Mirrors TB's `tigerbeetle-{language}` pattern 1:1 (TB has `tigerbeetle-node`, `tigerbeetle-go`, etc. — unscoped, lowercase, hyphen-separated, suffixed with the *language* not the role). Phase 7 of `release.md` revised this from the prior placeholder `tigerweb-{language}` after `release.zig` (cp from TB) landed `tigerweb-node-{tag}.tgz` as the npm tarball — surfacing the realignment as a Phase 0/3 escape resolved by adopting the TB-shape name.

Rejected alternatives:
- `@tigerweb/node` (scoped) — npm scopes require additional registration; the unscoped form is simpler and matches TB.
- `@tiger-web/node` (kebab in scope) — mixes our binary-CLI form (kebab) with the package form (lowercase-no-separator), creates inconsistency.
- `tiger-web-node` (kebab unscoped) — kebab form is reserved for the CLI binary only; package names use the lowercase-no-separator form.
- `tigerweb` (no language suffix) — too generic; doesn't distinguish from a future `tigerweb-go`, `tigerweb-rust`, etc.
- `tigerweb-{language}` (role suffix) — earlier placeholder; the role name varies (sidecar vs adapter vs runtime) but the *language* is canonical.

## crates.io package — Rust adapter (future)

**Locked (anticipatory): `tigerweb-rust`** (Cargo crate name).

Cargo conventions allow hyphen-separated names; matches the npm form for cross-language consistency. When `multi-language-adapters.md` Phase 5 lands the Rust adapter, this name is reserved.

## Other languages (deferred)

When Go, Ruby, PHP adapters land per `multi-language-adapters.md` Phase 6:

- Go: module path `github.com/<owner>/tigerweb-go` (Go modules use repo paths, not registry names; no separate registration).
- Ruby: rubygems `tigerweb-ruby` (rubygems convention is hyphen-separated).
- PHP: packagist `<vendor>/tigerweb-php` (composer requires vendor prefix).

## Reserved-but-not-published names

To prevent squatting:
- `tigerweb` on npm — register a placeholder package pointing at `tigerweb-node` if it becomes available.
- `tigerweb-cli` — reserved for a possible CLI distribution package.

## Versioning

All adapter packages version **lock-step with the framework's `Release`.** When TigerWeb 0.1.0 ships, `tigerweb-node` ships at 0.1.0. The `release_triple_client_min` in `release.zig` (cp from TB) coordinates min-compatible-adapter-version per release.

This matches TB's pattern: every release publishes every adapter at the same version. No drift between framework and adapter.

## See also

- `docs/internal/decision-changelog-format.md` — release identity + cadence
- `docs/plans/release.md` — Phase 5a uses these names in the multi-language orchestration
- `docs/plans/multi-language-adapters.md` — broader multi-language adapter plan
- `tigerbeetle/src/scripts/release.zig` — per-language publish orchestration we cp from
