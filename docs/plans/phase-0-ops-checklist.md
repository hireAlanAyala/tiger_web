# Phase 0 — Operational prerequisite checklist

Items required for a clean first release cut at Phase 7. Targeted to land by
**end of Phase 3** so they don't block Phase 7.

Filed 2026-05-06 as part of Phase 0 pre-flight.

## Required before Phase 7

| # | Item | Owner | Target | Status | Verification command |
|---|---|---|---|---|---|
| 1 | `NPM_TOKEN` secret configured in CI for `packages/ts/` publish | Repo admin | End of Phase 3 | 🔴 Pending (external) | `gh secret list \| grep NPM_TOKEN` |
| 2 | `breaking-change` GitHub label created on the repo | Repo admin | End of Phase 3 | 🔴 Pending (external) | `gh label list \| grep breaking-change` |
| 3 | GitHub Releases write permission for the release workflow | Repo admin | Verified before Phase 5b lands | 🔴 Pending (external) | `gh api repos/:owner/:repo --jq '.permissions.push'` returns `true`; or first dry-run of release.yml |
| 4 | `docs/internal/decision-package-naming.md` drafted | Plan author | **Done in Phase 0** (plan author work; no reason to defer) | ✅ Complete | `test -f docs/internal/decision-package-naming.md` |
| 5 | `docs/internal/decision-changelog-format.md` drafted | Plan author | **Done in Phase 0** (plan author work; no reason to defer) | ✅ Complete | `test -f docs/internal/decision-changelog-format.md` |
| 6 | `upstream-tb-sha.txt` exists at repo root | Plan author | Phase 0 | ✅ Complete (`5d934474...`) | `test -f upstream-tb-sha.txt` |

## Out of scope for Phase 7 (deferred)

| # | Item | Trigger |
|---|---|---|
| A | `CARGO_TOKEN` for crates.io publish | When Rust adapter implementation lands (`multi-language-adapters.md` Phase 5) |
| B | Two-branch CFO budget split actually consumes weights | Phase 5d |
| C | release-branch fast-forward in CI vs manual operator | Always automated via `release.zig`'s `git push origin {sha}:release` (per locked decisions) |

## Verification at Phase 7

Phase 7's first action is to verify items 1-5 are complete (item 6 already
done in Phase 0). If any are missing, that's a Phase 0/3 escape — investigate
why the earlier phase didn't catch it, fix root cause, then proceed.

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
