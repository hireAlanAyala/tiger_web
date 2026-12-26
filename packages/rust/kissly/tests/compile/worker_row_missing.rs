// expect: 10: error[E0277]: `Customer` is not a row the build read
// A worker's query reads rows of a struct the build read at the call.
use kissly::prelude::*;

pub struct Customer {
    pub email: String,
}

pub fn refund(_: &WorkerCtx<NoData>, db: &mut WorkerDb) -> Named {
    let found = db.query::<Customer>("SELECT email FROM customers", params![]);
    drop(found);
    Named::none()
}
