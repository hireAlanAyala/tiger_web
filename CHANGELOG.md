# Changelog

Breaking-change tracking: see GitHub issues labeled `breaking-change`.

## TigerWeb (unreleased)

### Internals

- [5c600e4](https://github.com/hireAlanAyala/tiger_web/commit/5c600e4)

  Remove unused `is_sse` flag from the framework's `FwCtx` handler context.
  No handler ever read it, and leaving it in place would have leaked into
  the batched CALL wire format and any future WAL persistence. Render-mode
  wrapping is purely a framework-side encode-time decision now.

- [6013ea2](https://github.com/hireAlanAyala/tiger_web/commit/6013ea2)

  Phase 0 foundation for the release-engineering plan: pre-flight inventory
  + namespace mapping + ops checklist + `-Dconfig-release` build options +
  decision docs (changelog format, package naming) + `upstream-tb-sha.txt`
  pinning the TB SHA we cp from. Establishes the substrate for
  every subsequent TB cp.

- [7fe91a2](https://github.com/hireAlanAyala/tiger_web/commit/7fe91a2),
  reverted in commit
  [d6e0e7e](https://github.com/hireAlanAyala/tiger_web/commit/d6e0e7e).

  Brief detour: `config_verify` was renamed to `config-verify` (kebab)
  for internal-consistency with `-Dconfig-release` / `-Dgit-commit`.
  Reverted to match TB exactly per default-toward-TB-shape — TB itself
  is internally inconsistent (snake for `config_verify`, kebab for the
  others) and we now mirror that asymmetry rather than diverge for
  cosmetic uniformity.

- [4a6464c](https://github.com/hireAlanAyala/tiger_web/commit/4a6464c)

  Phase 1: cp `tigerbeetle/src/multiversion.zig` verbatim into
  `src/framework/multiversion_full.zig`. New decision doc locks
  TigerWeb's own multiversion-format UUID; TB's UUID is an identity
  claim, not a code primitive, so our format gets its own.

- [e1328a1](https://github.com/hireAlanAyala/tiger_web/commit/e1328a1)

  Sync the release plan + roadmap with Phase 0/1 actuals. Plan now
  reflects every completed deliverable plus an effort-actuals table
  for future estimate calibration.

- [5ca0cb1](https://github.com/hireAlanAyala/tiger_web/commit/5ca0cb1)

  Phase 2: rename `multiversion_full.zig` → `multiversion.zig`, wire
  into the unit-test build target, and cp `vsr.Timeout` + the backoff
  helper from `tigerbeetle/src/vsr.zig` into `src/tiger_web.zig`. Five
  backoff/RTT constants + `releases_max` (TB's `vsr_releases_max`,
  renamed to drop the TB-internal namespace) cp'd verbatim from TB.
  Earlier plan's split into separate `release.zig` + `multiversion.zig`
  was reverted: TB doesn't split; matching their structure was simpler
  and structurally cleaner.

- [66a033a](https://github.com/hireAlanAyala/tiger_web/commit/66a033a)

  Reframe Phase 3 of the release plan: initialize this CHANGELOG.md
  with a `## TigerWeb (unreleased)` heading per TB's `changelog.zig`
  first-run pattern. Phase 7 (the actual release cut) promotes the
  heading to a versioned one and fills the `Released:` date.

### TigerTracks 🎧

- TODO: pick song before release cut
