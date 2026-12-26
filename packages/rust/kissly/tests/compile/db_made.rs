// expect: 7: error[E0624]: associated function `new` is private
// expect: 9: error[E0624]: associated function `new` is private
// Only the SDK makes a db: a phase cannot make the one it was not given.
use kissly::prelude::*;

pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {
    let mut db = WriteDb::new(false);
    db.execute("DELETE FROM todos", params![]);
    let _ = PrefetchDb::new(&[]);
}
