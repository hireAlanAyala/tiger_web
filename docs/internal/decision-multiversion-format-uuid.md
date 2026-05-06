# Decision: Multiversion Format UUID

Locked 2026-05-06 as part of Roadmap v1 Phase 1 (`docs/plans/release.md`).

## The constant

```zig
const multiversion_uuid = "tigerweb-multiversion-5c0e4073-4565-43c0-9d17-67e9c7ae8946";
```

Lives in `src/framework/multiversion_full.zig` (cp from `tigerbeetle@5d934474:src/multiversion.zig`).

## Why we don't reuse TigerBeetle's UUID

TB's `src/multiversion.zig:651` defines:

```zig
const multiversion_uuid = "tigerbeetle-multiversion-1768a738-ef69-4605-8b5c-c6e63580e345";
```

This UUID identifies *TigerBeetle's* multiversion binary format. It's embedded in TB's bundled binaries; tooling uses it to detect "this is a TigerBeetle multiversion artifact." It is an **identity claim**, not a code primitive.

When we cp TB's multiversion machinery, we cp the *parsing/bundling code* — but the artifacts our binary produces are TigerWeb artifacts, not TigerBeetle artifacts. Reusing TB's UUID would have our binaries claim TigerBeetle identity, which is dishonest and creates concrete failure modes:

1. **Tooling failure mode (Safety):** TB ships customer tools that inspect multiversion bundles. Those tools UUID-detect TB format. Our binary claiming TB's UUID could pass detection but fail (or "succeed" with wrong assumptions) at processing.
2. **Format-version coupling:** if TB rotates their UUID for a format-version bump, sharing UUIDs couples our format-version timeline to theirs.
3. **Honesty principle (Explicit):** the UUID identifies the project that produced the binary. TB's UUID for our binary lies via metadata.

The UUID's job is to identify *our* format. Same mechanism (UUIDs identify formats), our identity.

## What we don't change

We DO cp the parsing/bundling machinery verbatim from TB. That code is generic — it reads/writes the format regardless of which UUID is embedded. Only the UUID *value* differs.

This is exactly TB's pattern applied to our format. It's not a divergence from TB's design; it's TB's design with our identity.

## Generation

Generated 2026-05-06 via `uuidgen`:

```
5c0e4073-4565-43c0-9d17-67e9c7ae8946
```

The full constant string follows TB's prefix-then-uuid format: `tigerweb-multiversion-<uuid>`.

## Stability

This UUID is **stable**. It does not rotate with package releases (those use the `Release` triple). It rotates only when:

- The TigerWeb multiversion binary format itself bumps a major version (e.g., we change the on-disk layout or header schema in a non-backwards-compatible way).
- A security incident requires invalidating the format namespace.

If either event happens, generate a new UUID, update this doc with the rotation rationale, and treat the rotation as a major-version event in CHANGELOG.md.

## See also

- `src/framework/multiversion_full.zig:651` (the constant definition with cp-discipline comment)
- `tigerbeetle/src/multiversion.zig:651` (the TB original we replaced)
- `docs/internal/decision-changelog-format.md` — release engineering substrate
- `docs/internal/decision-package-naming.md` — related identity decisions (npm/crates names)
- `docs/plans/release.md` — Phase 1 plan in which this decision was made
