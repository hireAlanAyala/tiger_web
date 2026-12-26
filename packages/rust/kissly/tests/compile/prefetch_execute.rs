// expect: 6: error[E0599]: no method named `execute` found for mutable reference `&mut
// A prefetch writes nothing: its db has no execute.
use kissly::prelude::*;

pub fn prefetch(_: &PrefetchCtx<NoData>, db: &mut PrefetchDb) {
    db.execute("DELETE FROM todos", params![]);
}
