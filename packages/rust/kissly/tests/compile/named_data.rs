// expect: 19: error[E0308]: mismatched types: expected `Refunded`, found `i64`
// A named action's data is that action's type.
use kissly::__kissly_glue::{self as glue, Out};
use kissly::prelude::*;

pub struct Refunded {
    pub amount: i64,
}

fn refunded_write(_: &Refunded, _: &mut Out) {}

#[allow(non_upper_case_globals)]
pub mod action {
    pub const payment_refunded: kissly::Action<super::Refunded> =
        super::glue::action_name("payment_refunded", super::refunded_write);
}

pub fn refund(ctx: &WorkerCtx<i64>, _: &mut WorkerDb) -> Named {
    Named::action(action::payment_refunded, ctx.id, ctx.data)
}
