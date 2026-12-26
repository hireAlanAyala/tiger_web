// expect: 7: error[E0716]: temporary value dropped while borrowed
// SQL is the literal the build reads, never text made at run time.
use kissly::prelude::*;

pub fn handle(ctx: &HandleCtx<NoData, ()>, db: &mut WriteDb) {
    let table = if ctx.now > 0 { "a" } else { "b" };
    db.execute(&format!("DELETE FROM {table}"), params![]);
}
