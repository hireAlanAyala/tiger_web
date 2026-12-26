// expect: 5: error[E0451]: fields `name` and `write` of struct `kissly::Worker` are private
// A worker's name is the build's: it cannot be made by hand.
use kissly::prelude::*;

pub const NAMED: Worker<NoData> = Worker { name: "refund", write: |_, _| {} };
