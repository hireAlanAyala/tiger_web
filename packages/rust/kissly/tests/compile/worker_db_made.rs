// expect: 6: error[E0624]: associated function `new` is private
// A phase cannot read as a worker does: a WorkerDb is the SDK's.
use kissly::prelude::*;

pub fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) {
    let _: WorkerDb = WorkerDb::new(unreachable!());
}
