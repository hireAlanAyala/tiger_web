# Phase 0 — Operational prerequisite checklist

Items required for a clean first release cut at Phase 7. Targeted to land by
**end of Phase 3** so they don't block Phase 7.

Filed 2026-05-06 as part of Phase 0 pre-flight.

## Required before Phase 7

| # | Item | Owner | Target | Status | Verification command |
|---|---|---|---|---|---|
| 1 | `breaking-change` GitHub label created on the repo | Repo admin | End of Phase 3 | ✅ Complete (2026-05-06) | `gh label list \| grep breaking-change` |
| 2 | GitHub Releases write permission for the release workflow | Repo admin | Verified before Phase 5b lands | ✅ Complete (admin=true, push=true) | `gh api repos/:owner/:repo --jq '.permissions.push'` returns `true`; or first dry-run of release.yml |
| 3 | `docs/internal/decision-package-naming.md` drafted | Plan author | **Done in Phase 0** (plan author work; no reason to defer) | ✅ Complete | `test -f docs/internal/decision-package-naming.md` |
| 4 | `docs/internal/decision-changelog-format.md` drafted | Plan author | **Done in Phase 0** (plan author work; no reason to defer) | ✅ Complete | `test -f docs/internal/decision-changelog-format.md` |
| 5 | `upstream-tb-sha.txt` exists at repo root | Plan author | Phase 0 | ✅ Complete (`5d934474...`) | `test -f upstream-tb-sha.txt` |

## Out of scope for Phase 7 (deferred)

| # | Item | Trigger |
|---|---|---|
| A | `NPM_TOKEN` secret for `tigerweb-node` publish | When there's a real consumer for the npm package (external user, hosted demo, internal team adopting the TS sidecar). Deferred 2026-05-06: release.yml currently invokes `release --language=zig` to skip the npm publish path entirely. To re-enable: (1) generate npm token on npmjs.com (granular access, write to `tigerweb-node` package), (2) `gh secret set NPM_TOKEN`, (3) drop `--language=zig` from `.github/workflows/release.yml` (so `LanguageSet.initFull()` runs all languages), (4) restore `NODE_AUTH_TOKEN: ${{ secrets.NPM_TOKEN }}` env in release.yml. Trusted-publisher OIDC flow (TB's actual approach, no long-lived token) is the preferred re-enable path. |
| B | `CARGO_TOKEN` for crates.io publish | When Rust adapter implementation lands (`multi-language-adapters.md` Phase 5) |
| C | Two-branch CFO budget split actually consumes weights | Phase 5d |
| D | release-branch fast-forward in CI vs manual operator | Always automated via `release.zig`'s `git push origin {sha}:release` (per locked decisions) |

## Verification at Phase 7

Phase 7's first action is to verify items 1-5 are complete. If any are
missing, that's a Phase 0/3 escape — investigate why the earlier phase
didn't catch it, fix root cause, then proceed.

## Notes

- **`tigerweb-sidecar` vs `@tigerweb/sidecar`**: Phase 3's
  `decision-package-naming.md` locks the choice. Recommendation per
  TB-shape: `tigerweb-sidecar` (lowercase, no scope) matches TB's
  `tigerbeetle-{client}` pattern exactly. Confirm during Phase 3.
- **GitHub Releases permission** is typically default for repo admins
  but worth verifying once the workflow is staged before Phase 5b
  lands its `release.yml` cp.
- **`breaking-change` label** can be created in seconds via GitHub web
  UI or `gh label create`. Trivial; just don't forget.
