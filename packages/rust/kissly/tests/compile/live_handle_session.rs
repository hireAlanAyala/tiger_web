// expect: 18: error[E0308]: mismatched types: expected fn pointer, found fn item
// Nor does it change the session: it returns its status alone.
use kissly::__kissly_glue::{self as glue, Call, Glue};
use kissly::prelude::*;

pub fn route(_: &Request) -> Option<NoData> {
    None
}
pub fn prefetch(_: &LivePrefetchCtx<NoData>, _: &mut PrefetchDb) {}
pub fn handle(_: &LiveHandleCtx<NoData, ()>) -> Outcome<()> {
    Outcome::new(()).sign_out()
}
pub fn render(_: &LiveRenderCtx<NoData, (), ()>) -> Html {
    html!["<p>x</p>"]
}

pub fn run(call: &mut Call, glue: &Glue<NoData, (), ()>) {
    glue::live(call, glue, route, prefetch, handle, render)
}
