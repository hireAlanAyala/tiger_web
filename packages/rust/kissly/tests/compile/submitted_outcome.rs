// expect: 17: error[E0277]: a cron's or a submitted action's handle returns its status `Status` or
// A cron's handle has no browser: an Outcome, which can sign one in or
// out, is not what it returns.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub enum Status {
    Ok,
}

pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> Outcome<Status> {
    Outcome::new(Status::Ok).sign_out()
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), Status>) {
    glue::submitted(call, glue, prefetch, handle)
}
