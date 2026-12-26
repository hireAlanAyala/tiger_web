// expect: 7: error[E0609]: no field `random` on type `&kissly::WorkerCtx<kissly::NoData>`
// expect: 8: error[E0609]: no field `now` on type `&kissly::WorkerCtx<kissly::NoData>`
// A worker runs outside any action: no now, no random of the action's.
use kissly::prelude::*;

pub fn refund(ctx: &WorkerCtx<NoData>, _: &mut WorkerDb) -> Named {
    let _ = ctx.random.id("x");
    let _ = ctx.now;
    Named::none()
}
