// expect: 6: error[E0599]: no method named `query` found for mutable reference `&mut
// A handle reads only its prefetch's rows: its db has no query.
use kissly::prelude::*;

pub fn handle(_: &HandleCtx<NoData, ()>, db: &mut WriteDb) -> Option<i64> {
    db.query("SELECT 1", params![])
}
