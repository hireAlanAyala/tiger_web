// expect: 6: error[E0451]: fields `status`, `keep` and `session` of struct `kissly::Outcome` are
// An outcome is made through its methods.
use kissly::prelude::*;

pub fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> Outcome<()> {
    Outcome { status: (), keep: true, session: kissly::answer::Session::None }
}
