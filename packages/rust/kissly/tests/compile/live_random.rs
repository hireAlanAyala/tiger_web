// expect: 7: error[E0609]: no field `random` on type `&kissly::LiveHandleCtx<kissly::NoData, ()>`
// expect: 11: error[E0609]: no field `now` on type `&kissly::LivePrefetchCtx<kissly::NoData>`
// Nor random.
use kissly::prelude::*;

pub fn handle(ctx: &LiveHandleCtx<NoData, ()>, db: &mut WriteDb) {
    db.execute("INSERT INTO seen (id) VALUES (?1)", params![ctx.random.id("seen")]);
}

pub fn prefetch(ctx: &LivePrefetchCtx<NoData>, _: &mut PrefetchDb) -> i64 {
    ctx.now
}
