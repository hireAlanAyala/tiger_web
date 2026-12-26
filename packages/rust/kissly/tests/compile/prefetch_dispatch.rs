// expect: 7: error[E0599]: no method named `dispatch` found for mutable reference `&mut
// A prefetch dispatches no worker: its db has no dispatch.
use kissly::prelude::*;

pub fn prefetch(ctx: &PrefetchCtx<NoData>, db: &mut PrefetchDb) {
    let worker: Worker<NoData> = todo_worker();
    db.dispatch(worker, ctx.id.unwrap(), &NoData);
}

fn todo_worker() -> Worker<NoData> {
    loop {}
}
