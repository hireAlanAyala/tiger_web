// expect: 6: error[E0624]: associated function `new` is private
// A worker's signal is the SDK's: the server stops a run, not the run.
use kissly::prelude::*;

pub fn made() -> Signal {
    Signal::new(Box::new(|| false))
}
