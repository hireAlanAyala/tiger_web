// expect: 10: error[E0609]: no field `prefetched` on type `&kissly::PrefetchCtx<kissly::NoData>`
// While a prefetch runs there are no rows: its context has none.
use kissly::prelude::*;

pub struct Prefetched {
    pub same: Option<i64>,
}

pub fn prefetch(ctx: &PrefetchCtx<NoData>, _: &mut PrefetchDb) -> Prefetched {
    Prefetched { same: ctx.prefetched.same }
}
