// expect: 7: error[E0609]: no field `random` on type `&kissly::Request<'_>`
// expect: 8: error[E0609]: no field `now` on type `&kissly::Request<'_>`
// A route is given the request alone: no clock, no randomness.
use kissly::prelude::*;

pub fn route(req: &Request) -> Option<i64> {
    let _ = req.random;
    Some(req.now)
}
