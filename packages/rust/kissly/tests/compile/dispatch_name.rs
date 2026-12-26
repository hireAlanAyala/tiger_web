// expect: 9: error[E0425]: cannot find value `refund_paymnet` in module `worker`
// A worker's name is one the build wrote.
use kissly::prelude::*;

#[allow(non_upper_case_globals)]
pub mod worker {}

pub fn handle(ctx: &HandleCtx<NoData, ()>, db: &mut WriteDb) {
    db.dispatch(worker::refund_paymnet, ctx.id.unwrap(), &NoData);
}
