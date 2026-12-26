// expect: 12: error[E0599]: no method named `sign_out` found
// expect: 14: error[E0599]: no method named `sign_in` found
// Nor can a cron's own outcome sign anyone in or out.
use kissly::prelude::*;

pub enum Status {
    Ok,
}

pub fn handle(ctx: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> Submitted<Status> {
    let user = ctx.random.id("user");
    let out = Submitted::new(Status::Ok).sign_out();
    drop(out);
    Submitted::new(Status::Ok).sign_in(user)
}
