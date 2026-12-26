// expect: 22: error[E0277]: a handle returns its status `Status` or an Outcome<Status>, not `&str`
// A handle returns its status or an Outcome of it: rustc says which.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub enum Status {
    Ok,
}

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &PrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &HandleCtx<NoData, ()>, _: &mut WriteDb) -> &'static str {
    "ok"
}
pub fn render(_: &RenderCtx<NoData, (), Status>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), Status>) {
    glue::request(call, glue, route, prefetch, handle, render)
}
