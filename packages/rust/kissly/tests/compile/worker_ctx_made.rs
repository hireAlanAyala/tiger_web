// expect: 6: error[E0639]: cannot create non-exhaustive struct using struct expression
// Nor a worker's.
use kissly::prelude::*;

pub fn made(signal: Signal) -> WorkerCtx<NoData> {
    WorkerCtx { id: Id::new(1).unwrap(), data: NoData, signal, timeout_ms: 1 }
}
