import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// A login code lives ten minutes (request_login_code.ts). One that has
// expired is refused at sign-in all the same (verify_login_code.ts);
// this takes it out of the table, so that the table holds only codes
// someone may still use.
//
// A run deletes at most 16 codes: what one handle may write is bounded
// (21 writes), and a cron runs again a minute after this run ends. More
// codes expired than one run takes are taken by the runs that follow.
// The oldest go first; codes that expired at the same millisecond are
// taken in order of their email, so which 16 a run takes is decided by
// the rows and not by how SQLite happened to read them.
//
// `expires_at` is in milliseconds since the epoch, as `ctx.now` is:
// request_login_code.ts writes `ctx.now` plus ten minutes.

// [cron] .purge_login_codes
// every 1m

// [prefetch] .purge_login_codes
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    expired: db.queryAll(
      `SELECT email FROM login_codes
       WHERE expires_at < ?1
       ORDER BY expires_at, email
       LIMIT 16`,
      ctx.now,
    ),
  };
}

// [handle] .purge_login_codes
export function handle(ctx: HandleContext, db: WriteDb): string {
  for (const code of ctx.prefetched.expired) {
    db.execute("DELETE FROM login_codes WHERE email = ?1", code.email).expectRows(1);
  }
  return "ok";
}
