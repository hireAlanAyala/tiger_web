# Production

## Environments: Local + Prod

No staging. Two environments: local development and production.

Staging solves one problem: "will this work in production?" This
system answers that question locally:

- **Real data.** Pull the prod database or WAL, test against it.
- **Same execution model.** Single-threaded, deterministic, same
  binary, same SQLite — local and prod are identical.
- **Migration testing.** Start the new build on a copy of the prod
  database: it applies the migrations and says how long each took.
- **Fault injection.** Sim tests with PRNG-driven faults are more
  thorough than staging traffic.

Staging would drift from prod (different data, timing, load), require
maintenance, and solve a problem already solved by deterministic
local testing.

## Deploy

Merge to main triggers deploy to a single VPS, one deploy at a time.
Sequential by construction — git merge order is deploy order, and the
migrations' numbers are the order they are applied in.

### Deployment steps

1. Stop the old binary. A new one started beside it is refused: one
   server holds a database.
2. When there is a migration, copy the database and its log
   (`docs/guide/build-dev-deploy.md`, "Backups").
3. Start the new binary. It applies the migrations it has and the
   database lacks (`decision-database.md`, "A start").
4. Server starts serving.

Downtime is the restart — milliseconds, and the migrations' time.

### Rollback

Without a migration between the two: start the old binary.

With one: the old binary refuses the database, which is newer than it.
Put back the copy made before the migration, database and log together,
and start the old binary; what was written since is lost. When that is
too much to lose, go forward instead: a new build, with a migration that
undoes the change. A migration may drop and rebuild tables (owner,
2026-12-17), so an old binary on new tables is no longer safe, and the
server does not try to tell when it would be.

### Schema migrations

See [decision-database.md](decision-database.md).

## Single VPS, Single Writer

The tick loop owns all database mutations. No concurrent writers,
no locks, no coordination. The VPS is the deployment target, SQLite
is the database, the binary is the single process. Everything is one.
