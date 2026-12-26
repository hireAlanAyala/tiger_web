// expect: 22: error[E0308]: mismatched types: expected `&Refund`, found `&Other`
// A dispatch's data is its worker's type.
use kissly::__kissly_glue::{self as glue, Out};
use kissly::prelude::*;

pub struct Refund {
    pub amount: i64,
}
pub struct Other {
    pub reason: String,
}

fn refund_write(_: &Refund, _: &mut Out) {}

#[allow(non_upper_case_globals)]
pub mod worker {
    pub const refund_payment: kissly::Worker<super::Refund> =
        super::glue::worker_name("refund_payment", super::refund_write);
}

pub fn handle(ctx: &HandleCtx<Other, ()>, db: &mut WriteDb) {
    db.dispatch(worker::refund_payment, ctx.id.unwrap(), &ctx.data);
}
