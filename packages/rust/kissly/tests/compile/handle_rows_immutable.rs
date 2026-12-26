// expect: 10: error[E0594]: cannot assign to `ctx.prefetched.same`, which is behind a `&` reference
// The rows a handle is given cannot be changed.
use kissly::prelude::*;

pub struct Prefetched {
    pub same: Option<i64>,
}

pub fn handle(ctx: &HandleCtx<NoData, Prefetched>, _: &mut WriteDb) {
    ctx.prefetched.same = None;
}
